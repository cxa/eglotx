;;; eglotx-structure-test.el --- Structural invariant checks  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 CHEN Xian'an

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Executable structural invariants replacing prose rules for lexical binding,
;; symbol prefixes, autoload hygiene, shell/sync-wait avoidance, core/preset
;; separation, hot-path defaults, release metadata, and documentation links.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'subr-x)
(require 'eglotx)
(require 'eglotx-preset-engine)
(require 'eglotx-presets-python)
(require 'eglotx-presets)

(defconst eglotx-structure-test--root
  (file-name-directory
   (directory-file-name
    (file-name-directory (or load-file-name buffer-file-name))))
  "Absolute repository root used by the structural invariant tests.")

(defconst eglotx-structure--defining-forms
  '(defun defmacro defsubst cl-defun cl-defmacro cl-defsubst
     defvar defvar-local defcustom defconst
     defclass define-minor-mode define-globalized-minor-mode
     defgroup define-error cl-defstruct defalias)
  "Top-level Elisp defining forms checked for `eglotx-' symbol prefixes.")

(defconst eglotx-structure--forbidden-subprocess-symbols
  '(start-process-shell-command
    call-process-shell-command
    start-file-process-shell-command
    shell-command
    shell-command-to-string
    async-shell-command
    shell-command-on-region
    process-lines
    call-process
    call-process-region
    start-process
    start-file-process
    shell-quote-argument)
  "Subprocess/shell symbols forbidden in runtime package Lisp files.")

(defconst eglotx-structure--forbidden-shell-vars
  '(shell-file-name shell-command-switch)
  "Shell configuration variables forbidden in runtime package Lisp files.")

(defconst eglotx-structure--sync-wait-symbols
  '(accept-process-output
    sit-for
    sleep-for
    read-event
    recursive-edit
    jsonrpc-request)
  "Blocking/synchronous wait primitives disallowed outside explicit allowlists.")

(defconst eglotx-structure--core-forbidden-strings
  '("node_modules" "package.json" "pyproject.toml" "go.mod" "Gemfile"
    "biome.json" "eslint.config" "ruff" "gopls" "sorbet"
    "basedpyright" "pyright" "typescript-language-server"
    "vue-language-server" "svelteserver" "astro-ls" "ngserver"
    "tailwindcss-language-server" "tsserver/request" "tsserver/response")
  "Ecosystem manifests, bins, servers, and bridge strings forbidden in core.")

(defun eglotx-structure--read-forms (file)
  "Read and return all top-level Lisp forms from FILE."
  (with-temp-buffer
    (insert-file-contents file)
    (goto-char (point-min))
    (let (forms)
      (condition-case nil
          (while t
            (push (read (current-buffer)) forms))
        (end-of-file (nreverse forms))))))

(defun eglotx-structure--flatten-top-level (form)
  "Expand top-level grouping forms (`progn', `eval-*-compile') in FORM."
  (if (and (consp form)
           (memq (car form) '(progn eval-when-compile eval-and-compile))
           (proper-list-p form))
      (cl-mapcan #'eglotx-structure--flatten-top-level (cdr form))
    (list form)))

(defun eglotx-structure--defined-symbol (form)
  "Return the primary symbol defined by top-level FORM, or nil."
  (when (and (consp form) (memq (car form) eglotx-structure--defining-forms))
    (let ((head (car form))
          (target (cadr form)))
      (unless (and (eq head 'defvar) (= (length form) 2))
        (cond
         ((symbolp target) target)
         ((and (consp target) (eq (car target) 'quote) (symbolp (cadr target)))
          (cadr target))
         ((and (consp target) (symbolp (car target)))
          (car target)))))))

(defun eglotx-structure--makefile-lisp-files (root)
  "Parse `LISP_FILES' from ROOT/Makefile."
  (let ((makefile (expand-file-name "Makefile" root)))
    (with-temp-buffer
      (insert-file-contents makefile)
      (goto-char (point-min))
      (while (re-search-forward "\\\\\n[ \t]*" nil t)
        (replace-match " " t t))
      (goto-char (point-min))
      (unless (re-search-forward "^LISP_FILES[ \t]*=[ \t]*\\(.*\\)$" nil t)
        (error "Missing LISP_FILES definition in %s" makefile))
      (split-string (match-string 1) "[ \t]+" t))))

(defun eglotx-structure--elpaignore-entries (root)
  "Return normalized entries from ROOT/.elpaignore."
  (with-temp-buffer
    (insert-file-contents (expand-file-name ".elpaignore" root))
    (let (entries)
      (dolist (line (split-string (buffer-string) "\n" t))
        (let ((trimmed (string-trim line)))
          (unless (or (string-empty-p trimmed)
                      (string-prefix-p "#" trimmed))
            (setq trimmed (string-remove-prefix "/" trimmed))
            (setq trimmed (directory-file-name trimmed))
            (push trimmed entries))))
      (nreverse entries))))

(defun eglotx-structure--check-lexical-binding (file)
  "Return violations if FILE does not enable `lexical-binding' on line 1."
  (with-temp-buffer
    (insert-file-contents file nil 0 512)
    (goto-char (point-min))
    (let ((line (buffer-substring-no-properties
                 (line-beginning-position) (line-end-position))))
      (unless (string-match-p "-\\*-.*lexical-binding:[ \t]*t.*-\\*-" line)
        (list (format "%s: missing `-*- lexical-binding: t; -*-' header on line 1"
                      file))))))

(defun eglotx-structure--check-symbol-prefixes (file)
  "Return prefix and autoload violations for runtime Elisp FILE."
  (let (violations)
    (dolist (raw (eglotx-structure--read-forms file))
      (dolist (form (eglotx-structure--flatten-top-level raw))
        (when-let* ((sym (eglotx-structure--defined-symbol form)))
          (let ((name (symbol-name sym))
                (head (car form)))
            (unless (or (string-prefix-p "eglotx-" name)
                        (and (eq head 'defgroup) (string= name "eglotx")))
              (push (format "%s: `%s' (%s) must use `eglotx-' prefix"
                            file name head)
                    violations)))
          (when (and (eq (car form) 'cl-defstruct)
                     (consp (cadr form))
                     (proper-list-p (cadr form)))
            (dolist (opt (cdr (cadr form)))
              (when (and (consp opt)
                         (memq (car opt) '(:constructor :predicate :copier))
                         (cadr opt)
                         (symbolp (cadr opt))
                         (not (string-prefix-p "eglotx-" (symbol-name (cadr opt)))))
                (push (format "%s: struct option `%S' must use `eglotx-' prefix"
                              file opt)
                      violations)))))))
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (while (re-search-forward "^;;;###autoload[ \t]*$" nil t)
        (forward-line 1)
        (let* ((form (condition-case nil
                         (read (current-buffer))
                       (end-of-file nil)))
               (sym (eglotx-structure--defined-symbol form))
               (name (and sym (symbol-name sym))))
          (cond
           ((null sym)
            (push (format "%s: `;;;###autoload' does not precede a defining form"
                          file)
                  violations))
           ((or (not (string-prefix-p "eglotx-" name))
                (string-match-p "--" name))
            (push (format "%s: `;;;###autoload' on `%s' is forbidden; use public `eglotx-' name without `--'"
                          file name)
                  violations))))))
    (nreverse violations)))

(defun eglotx-structure--walk-code (form fn)
  "Walk runtime code subforms of FORM, skipping docstrings, calling FN on each."
  (let ((recurse (lambda (sub) (eglotx-structure--walk-code sub fn))))
    (cond
     ((atom form)
      (funcall fn form))
     ((eq (car form) 'quote)
      nil)
     ((eq (car form) 'require)
      (funcall fn form)
      (when (and (consp (cdr form))
                 (consp (cadr form))
                 (eq (car (cadr form)) 'quote)
                 (consp (cdr (cadr form)))
                 (symbolp (cadr (cadr form))))
        (funcall fn (cadr (cadr form)))))
     ((eq (car form) 'function)
      (funcall fn form)
      (when (and (consp (cdr form)) (consp (cadr form)))
        (funcall recurse (cadr form))))
     ((memq (car form) '(defun defmacro defsubst cl-defun cl-defmacro cl-defsubst))
      (when (proper-list-p form)
        (let ((body (cdddr form)))
          (when (and (stringp (car body)) (cdr body))
            (setq body (cdr body)))
          (dolist (sub body)
            (funcall recurse sub)))))
     ((eq (car form) 'cl-defmethod)
      (when (proper-list-p form)
        (let ((rest (cddr form)))
          (while (and rest (symbolp (car rest)))
            (setq rest (cdr rest)))
          ;; Skip argument list.
          (setq rest (cdr rest))
          (when (and (stringp (car rest)) (cdr rest))
            (setq rest (cdr rest)))
          (dolist (sub rest)
            (funcall recurse sub)))))
     ((memq (car form) '(defvar defvar-local defconst defcustom))
      (when (and (proper-list-p form) (>= (length form) 3))
        (funcall recurse (nth 2 form))
        (when (eq (car form) 'defcustom)
          (dolist (sub (nthcdr 4 form))
            (funcall recurse sub)))))
     ((memq (car form) '(define-minor-mode define-globalized-minor-mode))
      (when (proper-list-p form)
        (dolist (sub (nthcdr 3 form))
          (funcall recurse sub))))
     ((eq (car form) 'cl-defstruct)
      (when (proper-list-p form)
        (let ((slots (cddr form)))
          (when (stringp (car slots))
            (setq slots (cdr slots)))
          (dolist (sub slots)
            (funcall recurse sub)))))
     (t
      (funcall fn form)
      (funcall recurse (car form))
      (funcall recurse (cdr form))))))

(defun eglotx-structure--extract-called-symbol (form)
  "If FORM invokes or references a function symbol directly, return it."
  (when (consp form)
    (cond
     ((and (eq (car form) 'function)
           (consp (cdr form))
           (symbolp (cadr form)))
      (cadr form))
     ((and (memq (car form) '(funcall apply))
           (consp (cdr form))
           (consp (cadr form))
           (eq (car (cadr form)) 'quote)
           (consp (cdr (cadr form)))
           (symbolp (cadr (cadr form))))
      (cadr (cadr form)))
     ((symbolp (car form))
      (car form)))))

(defun eglotx-structure--check-subprocess-forms (file allow-make-process-p)
  "Return violations for shell or subprocess primitives in FILE.
When ALLOW-MAKE-PROCESS-P is nil, `make-process' calls are also rejected."
  (let (violations)
    (dolist (raw (eglotx-structure--read-forms file))
      (dolist (form (eglotx-structure--flatten-top-level raw))
        (let ((top-sym (eglotx-structure--defined-symbol form)))
          (eglotx-structure--walk-code
           form
           (lambda (node)
             (cond
              ((symbolp node)
               (when (memq node eglotx-structure--forbidden-shell-vars)
                 (push (format "%s (%S): uses `%s'; pass argv directly to `make-process' in eglotx.el"
                               file top-sym node)
                       violations)))
              ((consp node)
               (let ((sym (eglotx-structure--extract-called-symbol node)))
                 (cond
                  ((memq sym eglotx-structure--forbidden-subprocess-symbols)
                   (push (format "%s (%S): uses `%s'; spawn argv directly via `make-process' in eglotx.el"
                                 file top-sym sym)
                         violations))
                  ((and (not allow-make-process-p) (eq sym 'make-process))
                   (push (format "%s (%S): calls `make-process' outside core; construct contacts via `eglotx-contact'"
                                 file top-sym)
                         violations)))))))))))
    (nreverse violations)))

(defun eglotx-structure--check-sync-wait-forms (file &optional allowed-pairs)
  "Return violations for synchronous wait primitives in FILE.
ALLOWED-PAIRS is an alist of (TOP-SYMBOL . PRIMITIVE) exemptions."
  (let (violations)
    (dolist (raw (eglotx-structure--read-forms file))
      (dolist (form (eglotx-structure--flatten-top-level raw))
        (let ((top-sym (eglotx-structure--defined-symbol form)))
          (eglotx-structure--walk-code
           form
           (lambda (node)
             (when-let* ((sym (eglotx-structure--extract-called-symbol node)))
               (when (and (memq sym eglotx-structure--sync-wait-symbols)
                          (not (member (cons top-sym sym) allowed-pairs)))
                 (push (format "%s (%S): blocking wait `%s' forbidden; use `jsonrpc-async-request', `eglotx-backend-request', or `eglotx--enqueue-work'"
                               file top-sym sym)
                       violations))))))))
    (nreverse violations)))

(defun eglotx-structure--check-core-purity (file)
  "Return policy-leak violations for core FILE (`eglotx.el')."
  (let (violations)
    (dolist (raw (eglotx-structure--read-forms file))
      (dolist (form (eglotx-structure--flatten-top-level raw))
        (let ((top-sym (or (eglotx-structure--defined-symbol form)
                           (and (consp form) (car form)))))
          (eglotx-structure--walk-code
           form
           (lambda (node)
             (cond
              ((symbolp node)
               (let ((name (symbol-name node)))
                 (when (or (eq node 'eglot-server-programs)
                           (eq node 'eglotx-eglot)
                           (string-prefix-p "eglotx-preset" name))
                   (push (format "%s (%S): core references `%s'; move policy/registration to `eglotx-presets*.el' or `eglotx-eglot.el'"
                                 file top-sym node)
                         violations))))
              ((stringp node)
               (when (member node eglotx-structure--core-forbidden-strings)
                 (push (format "%s (%S): core contains ecosystem string %S; move policy to `eglotx-presets*.el'"
                               file top-sym node)
                       violations)))))))))
    (nreverse violations)))

(defun eglotx-structure--walk-all-symbols (form fn)
  "Visit every symbol in FORM, including quoted data, calling FN."
  (cond
   ((symbolp form) (funcall fn form))
   ((consp form)
    (eglotx-structure--walk-all-symbols (car form) fn)
    (eglotx-structure--walk-all-symbols (cdr form) fn))))

(defun eglotx-structure--check-private-core-refs (file &optional allowed-syms)
  "Return violations when non-core FILE references `eglotx--*' core symbols.
ALLOWED-SYMS lists explicitly exempted private core symbols."
  (let (violations)
    (dolist (raw (eglotx-structure--read-forms file))
      (let ((top-sym (or (eglotx-structure--defined-symbol raw)
                         (and (consp raw) (car raw)))))
        (eglotx-structure--walk-all-symbols
         raw
         (lambda (sym)
           (let ((name (symbol-name sym)))
             (when (and (string-prefix-p "eglotx--" name)
                        (not (memq sym allowed-syms)))
               (push (format "%s (%S): references private core `%s'; use public `eglotx-contact' or `eglotx-backend-request'"
                             file top-sym sym)
                     violations)))))))
    (nreverse violations)))

(defun eglotx-structure--check-release-invariants (root)
  "Return packaging, version, and `.elpaignore' violations for ROOT."
  (let* ((eglotx-file (expand-file-name "eglotx.el" root))
         (changelog-file (expand-file-name "CHANGELOG.md" root))
         (readme-file (expand-file-name "README.md" root))
         (packages-file (expand-file-name "ci/eglotx-packages.el" root))
         (elpaignore-entries (eglotx-structure--elpaignore-entries root))
         violations
         pkg-version pkg-requires changelog-version unreleased-pos dated-pos)
    (with-temp-buffer
      (insert-file-contents eglotx-file)
      (goto-char (point-min))
      (if (re-search-forward "^;; Version: \\([^\n]+\\)$" nil t)
          (setq pkg-version (string-trim (match-string 1)))
        (push "eglotx.el: missing `;; Version:` header" violations))
      (goto-char (point-min))
      (if (re-search-forward "^;; Package-Requires: \\([^\n]+\\)$" nil t)
          (setq pkg-requires (read (match-string 1)))
        (push "eglotx.el: missing `;; Package-Requires:` header" violations)))
    (with-temp-buffer
      (insert-file-contents changelog-file)
      (goto-char (point-min))
      (when (re-search-forward "^## \\[Unreleased\\][ \t]*$" nil t)
        (setq unreleased-pos (match-beginning 0)))
      (goto-char (point-min))
      (when (re-search-forward
             "^## \\[\\([0-9]+\\.[0-9]+\\.[0-9]+\\)\\] - [0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}[ \t]*$"
             nil t)
        (setq changelog-version (match-string 1)
              dated-pos (match-beginning 0)))
      (unless unreleased-pos
        (push "CHANGELOG.md: missing `## [Unreleased]' section" violations))
      (unless changelog-version
        (push "CHANGELOG.md: missing dated `## [X.Y.Z] - YYYY-MM-DD' heading"
              violations))
      (when (and unreleased-pos dated-pos (> unreleased-pos dated-pos))
        (push "CHANGELOG.md: `## [Unreleased]' must precede the latest dated release"
              violations)))
    (when (and pkg-version changelog-version
               (not (string= pkg-version changelog-version)))
      (push (format "eglotx.el Version (%s) != CHANGELOG.md latest release (%s); synchronize both"
                    pkg-version changelog-version)
            violations))
    (with-temp-buffer
      (insert-file-contents readme-file)
      (goto-char (point-min))
      (unless (search-forward ":rev :last-release" nil t)
        (push "README.md: use-package `:vc' recipe must pin `:rev :last-release'"
              violations))
      (goto-char (point-min))
      (if (re-search-forward "(package-vc-install[^z-a]*?))" nil t)
          (unless (string-match-p ":last-release" (match-string 0))
            (push "README.md: `package-vc-install' recipe must use `:last-release'"
                  violations))
        (push "README.md: missing `package-vc-install' recipe" violations)))
    (dolist (entry (directory-files root nil nil t))
      (let ((full (expand-file-name entry root)))
        (when (and (not (member entry '("." ".." ".git")))
                   (file-directory-p full)
                   (directory-files full nil "\\.el\\'" t)
                   (not (member entry elpaignore-entries)))
          (push (format ".elpaignore: add `/%s' so dev Elisp is excluded from package compilation"
                        entry)
                violations))))
    (unless (member ".github" elpaignore-entries)
      (push ".elpaignore: add `/.github'" violations))
    (let* ((pkg-forms (eglotx-structure--read-forms packages-file))
           (min-form (seq-find (lambda (f)
                                 (and (consp f)
                                      (eq (car f) 'defconst)
                                      (eq (cadr f) 'eglotx-ci--minimum-packages)))
                               pkg-forms))
           (ci-mins (and min-form
                         (consp (caddr min-form))
                         (eq (car (caddr min-form)) 'quote)
                         (cadr (caddr min-form)))))
      (unless ci-mins
        (push "ci/eglotx-packages.el: missing `eglotx-ci--minimum-packages'"
              violations))
      (when (and pkg-requires ci-mins)
        (dolist (dep '(eglot jsonrpc))
          (let ((hdr (cadr (assq dep pkg-requires)))
                (ci (cdr (assq dep ci-mins))))
            (unless (and hdr ci (equal (version-to-list hdr) ci))
              (push (format "Package-Requires `%s' (%S) != ci/eglotx-packages.el (%S); keep minimums aligned"
                            dep hdr ci)
                    violations))))))
    (nreverse violations)))

(defun eglotx-structure--check-doc-links (file)
  "Return broken relative Markdown link violations in FILE."
  (let ((dir (file-name-directory (expand-file-name file)))
        violations)
    (with-temp-buffer
      (insert-file-contents file)
      (goto-char (point-min))
      (let ((in-fence nil))
        (while (not (eobp))
          (let ((line (buffer-substring-no-properties
                       (line-beginning-position) (line-end-position))))
            (if (string-match-p "^[ \t]*```" line)
                (setq in-fence (not in-fence))
              (unless in-fence
                (let ((pos 0))
                  (while (string-match "\\[[^]\n]+\\](\\([^)\n]+\\))" line pos)
                    (setq pos (match-end 0))
                    (let ((raw-target (string-trim (match-string 1 line))))
                      ;; Drop optional Markdown link title: (path "title").
                      (when (string-match "\\`\\([^ \t]+\\)[ \t]+\".*\"\\'" raw-target)
                        (setq raw-target (match-string 1 raw-target)))
                      (unless (string-match-p "\\`\\(https?://\\|mailto:\\|#\\)" raw-target)
                        (let* ((path-part (car (split-string raw-target "#")))
                               (resolved (expand-file-name path-part dir)))
                          (unless (file-exists-p resolved)
                            (push (format "%s: broken relative link `%s' (missing `%s')"
                                          file raw-target resolved)
                                  violations))))))))))
          (forward-line 1))))
    (nreverse violations)))

(defun eglotx-structure--runtime-lisp-files (root)
  "Return absolute paths of `LISP_FILES' under ROOT."
  (mapcar (lambda (rel) (expand-file-name rel root))
          (eglotx-structure--makefile-lisp-files root)))

(defun eglotx-structure--all-elisp-files (root)
  "Return all non-fixture `.el' files checked for lexical binding under ROOT."
  (cl-loop for subdir in '("" "test" "benchmark" "ci")
           for dir = (if (string-empty-p subdir) root
                       (expand-file-name subdir root))
           when (file-directory-p dir)
           append (sort (directory-files dir t "\\.el\\'" t) #'string<)))

(ert-deftest eglotx-structure-lexical-binding ()
  "All source, test, benchmark, and CI files use lexical binding and compile in `Makefile'."
  (let* ((root eglotx-structure-test--root)
         (expected-lisp (sort (directory-files root nil "\\`eglotx.*\\.el\\'")
                              #'string<))
         (makefile-lisp (sort (copy-sequence
                               (eglotx-structure--makefile-lisp-files root))
                              #'string<))
         (violations (cl-mapcan #'eglotx-structure--check-lexical-binding
                                (eglotx-structure--all-elisp-files root))))
    (unless (equal expected-lisp makefile-lisp)
      (ert-fail (format "Makefile LISP_FILES (%S) does not match root eglotx*.el (%S); add missing files to LISP_FILES so `make compile' checks them"
                        makefile-lisp expected-lisp)))
    (should-not violations)))

(ert-deftest eglotx-structure-symbol-prefixes-and-autoloads ()
  "Package symbols use `eglotx-' prefixes and autoloads expose only public symbols."
  (let ((violations
         (cl-mapcan #'eglotx-structure--check-symbol-prefixes
                    (eglotx-structure--runtime-lisp-files
                     eglotx-structure-test--root))))
    (should-not violations)))

(ert-deftest eglotx-structure-no-shell-or-subprocess-shortcuts ()
  "Runtime Lisp never routes commands through a shell or spawns processes outside core."
  (let ((violations
         (cl-mapcan
          (lambda (file)
            (eglotx-structure--check-subprocess-forms
             file (string= (file-name-nondirectory file) "eglotx.el")))
          (eglotx-structure--runtime-lisp-files
           eglotx-structure-test--root))))
    (should-not violations)))

(ert-deftest eglotx-structure-no-sync-wait-outside-teardown ()
  "Runtime Lisp never blocks on synchronous process/JSON-RPC waits outside teardown."
  (let ((violations
         (cl-mapcan
          (lambda (file)
            (eglotx-structure--check-sync-wait-forms
             file
             (when (string= (file-name-nondirectory file) "eglotx.el")
               '((eglotx--close-backends . accept-process-output)))))
          (eglotx-structure--runtime-lisp-files
           eglotx-structure-test--root))))
    (should-not violations)))

(ert-deftest eglotx-structure-core-is-policy-free-and-one-way ()
  "`eglotx.el' has no ecosystem policy or contact mutation; presets avoid private core."
  (let* ((root eglotx-structure-test--root)
         (core (expand-file-name "eglotx.el" root))
         (non-core (cl-remove-if
                    (lambda (f) (string= (file-name-nondirectory f) "eglotx.el"))
                    (eglotx-structure--runtime-lisp-files root)))
         (violations
          (append
           (eglotx-structure--check-core-purity core)
           (cl-mapcan
            (lambda (file)
              (eglotx-structure--check-private-core-refs
               file
               (when (string= (file-name-nondirectory file) "eglotx-presets.el")
                 '(eglotx--notify-backend))))
            non-core))))
    (should-not violations)
    (with-temp-buffer
      (let* ((program (expand-file-name invocation-name invocation-directory))
             (packages (expand-file-name "ci/eglotx-packages.el" root))
             (form
              (concat
               "(progn (require 'eglot) "
               "(let ((before (copy-tree eglot-server-programs))) "
               "(require 'eglotx) "
               "(unless (equal before eglot-server-programs) "
               "  (error \"eglotx mutated eglot-server-programs\")) "
               "(dolist (feat features) "
               "  (when (or (eq feat 'eglotx-eglot) "
               "            (string-prefix-p \"eglotx-preset\" (symbol-name feat))) "
               "    (error \"eglotx eagerly loaded %s\" feat)))))"))
             (status (call-process
                      program nil t nil "-Q" "--batch"
                      "--eval" "(setq load-prefer-newer t)"
                      "-l" packages "-L" root
                      "--eval" form)))
        (unless (equal status 0)
          (ert-fail
           (format "Core load purity subprocess failed (%S): %s"
                   status (buffer-string))))))))

(ert-deftest eglotx-structure-default-hot-path-bounds ()
  "Hot-path logging, timeout, and discovery caps match documented safe defaults."
  (should (eql (default-value 'eglotx-backend-events-buffer-size) 0))
  (should (eql (default-value 'eglotx-backend-stderr-buffer-size) 65536))
  (should (eql (default-value 'eglotx-shutdown-timeout) 1.5))
  (should (eql eglotx-presets--ancestor-limit 32))
  (should (eql eglotx-presets--manifest-size-limit (* 1024 1024)))
  (should (eql eglotx-presets--discovery-byte-limit (* 4 1024 1024)))
  (should (eql eglotx-presets--marker-candidate-limit 64))
  (should (eql eglotx-presets-python--executable-ancestor-limit 8)))

(ert-deftest eglotx-structure-release-and-packaging-invariants ()
  "Version header, Changelog, README recipes, `.elpaignore', and CI minimums agree."
  (should-not (eglotx-structure--check-release-invariants
               eglotx-structure-test--root)))

(ert-deftest eglotx-structure-fixtures-and-doc-links ()
  "Every fixture under `test/projects/' is tested and in-scope doc links resolve."
  (let* ((root eglotx-structure-test--root)
         (projects-dir (expand-file-name "test/projects" root))
         (test-dir (expand-file-name "test" root))
         (test-files (sort (directory-files test-dir t "\\.el\\'" t) #'string<))
         (test-corpus
          (mapconcat (lambda (file)
                       (with-temp-buffer
                         (insert-file-contents file)
                         (buffer-string)))
                     test-files
                     "\n"))
         (doc-files '("CODING_STANDARDS.md" "docs/README.md" "docs/releasing.md"
                      "docs/validation.md" "test/projects/README.md"
                      "docs/spec.md" "docs/architecture.md"))
         violations)
    (dolist (entry (directory-files projects-dir nil nil t))
      (when (and (not (member entry '("." "..")))
                 (file-directory-p (expand-file-name entry projects-dir))
                 (not (string-match-p (regexp-quote entry) test-corpus)))
        (push (format "test/projects/%s: fixture is not referenced by any test/*.el file"
                      entry)
              violations)))
    (dolist (rel doc-files)
      (setq violations
            (nconc violations
                   (eglotx-structure--check-doc-links
                    (expand-file-name rel root)))))
    (should-not violations)))

(ert-deftest eglotx-structure-checks-reject-violations ()
  "Negative self-test proving every structural validator rejects real violations."
  (let ((tmp (file-name-as-directory
              (make-temp-file "eglotx-structure-neg-" t))))
    (unwind-protect
        (cl-labels ((write-tmp (rel contents)
                      (let ((path (expand-file-name rel tmp)))
                        (make-directory (file-name-directory path) t)
                        (write-region contents nil path nil 'silent)
                        path)))
          ;; 1. Missing lexical-binding cookie.
          (let ((f (write-tmp "no-lex.el" ";;; no-lex.el --- test\n(defun eglotx-ok () nil)\n")))
            (should (eglotx-structure--check-lexical-binding f)))
          ;; 2. Unprefixed symbol and autoload on private `--' symbol.
          (let ((f (write-tmp "bad-prefix.el"
                              (concat ";;; bad-prefix.el  -*- lexical-binding: t; -*-\n"
                                      "(defun bad-helper () nil)\n"
                                      ";;;###autoload\n"
                                      "(defun eglotx--secret () nil)\n"))))
            (let ((errs (eglotx-structure--check-symbol-prefixes f)))
              (should (= (length errs) 2))))
          ;; 3. Shell command, call-process function ref, and make-process outside core.
          (let ((f (write-tmp "bad-proc.el"
                              (concat ";;; bad-proc.el  -*- lexical-binding: t; -*-\n"
                                      "(defun eglotx-bad ()\n"
                                      "  (shell-command \"ls\")\n"
                                      "  (funcall #'call-process \"true\")\n"
                                      "  (make-process :name \"x\" :command '(\"x\")))\n"))))
            (should (= (length (eglotx-structure--check-subprocess-forms f nil)) 3)))
          ;; 4. Synchronous wait outside teardown, while allowing advice on `'jsonrpc-request'.
          (let ((f (write-tmp "bad-wait.el"
                              (concat ";;; bad-wait.el  -*- lexical-binding: t; -*-\n"
                                      "(defun eglotx-adv () (advice-add 'jsonrpc-request :around #'ignore))\n"
                                      "(defun eglotx-bad-wait (s)\n"
                                      "  (accept-process-output nil 0.1)\n"
                                      "  (jsonrpc-request s :textDocument/hover nil))\n"))))
            (should (= (length (eglotx-structure--check-sync-wait-forms
                                f '((eglotx--close-backends . accept-process-output))))
                       2)))
          ;; 5. Policy leak in core (while ignoring string inside docstring).
          (let ((f (write-tmp "bad-core.el"
                              (concat ";;; bad-core.el  -*- lexical-binding: t; -*-\n"
                                      "(require 'eglotx-presets)\n"
                                      "(defun eglotx-doc-ok ()\n"
                                      "  \"Mentions node_modules only in docstring.\"\n"
                                      "  t)\n"
                                      "(defun eglotx-bad-core ()\n"
                                      "  (list eglot-server-programs \"node_modules\"))\n"))))
            (should (= (length (eglotx-structure--check-core-purity f)) 3)))
          ;; 6. Preset referencing private core symbol.
          (let ((f (write-tmp "bad-priv.el"
                              (concat ";;; bad-priv.el  -*- lexical-binding: t; -*-\n"
                                      "(defun eglotx-presets-bad (s) (eglotx--secret s))\n"))))
            (should (= (length (eglotx-structure--check-private-core-refs f)) 1)))
          ;; 7. Release/packaging drift (Version, Unreleased, .elpaignore, Package-Requires).
          (let ((rel-root (file-name-as-directory (expand-file-name "rel" tmp))))
            (write-tmp "rel/eglotx.el"
                       ";; Version: 0.9.9\n;; Package-Requires: ((emacs \"29.1\") (eglot \"1.20\") (jsonrpc \"1.0.29\"))\n")
            (write-tmp "rel/CHANGELOG.md" "# Changelog\n\n## [0.1.6] - 2026-10-31\n")
            (write-tmp "rel/README.md" "Install via `:vc (:rev :newest)`.\n")
            (write-tmp "rel/.elpaignore" "/.github\n")
            (write-tmp "rel/test/sample.el" ";;; sample.el  -*- lexical-binding: t; -*-\n")
            (write-tmp "rel/ci/eglotx-packages.el"
                       "(defconst eglotx-ci--minimum-packages '((jsonrpc . (1 0 29)) (eglot . (1 24))))\n")
            (let ((errs (eglotx-structure--check-release-invariants rel-root)))
              (should (>= (length errs) 5))))
          ;; 8. Broken relative Markdown link (ignoring fenced code block links).
          (let ((f (write-tmp "bad-doc.md"
                              (concat "# Doc\n\n"
                                      "```markdown\n[ignored](missing-in-fence.md)\n```\n\n"
                                      "See [broken](does-not-exist.md).\n"))))
            (should (= (length (eglotx-structure--check-doc-links f)) 1))))
      (delete-directory tmp t))))

(provide 'eglotx-structure-test)
;;; eglotx-structure-test.el ends here
