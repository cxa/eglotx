;;; eglotx-presets-python.el --- Python contacts for Eglotx  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 CHEN Xian'an

;; Author: CHEN Xian'an <xianan.chen@gmail.com>
;; Assisted-by: Codex:GPT-5

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Select exactly one full Python language server, then add native Ruff only
;; when the project declares Ruff intent.  Merely finding Ruff on PATH never
;; opts every Python project into a second server.

;;; Code:

(require 'cl-lib)
(require 'eglotx-preset-engine)
(require 'subr-x)

(defconst eglotx-presets--python-entry
  '(((python-mode :language-id "python")
     (python-ts-mode :language-id "python"))
    . eglotx-presets-python-contact)
  "Entry installed for Python source buffers.")

(defconst eglotx-presets-python--primary-candidates
  '((:id basedpyright :name "basedpyright"
     :program "basedpyright-langserver" :arguments ("--stdio"))
    (:id pyright :name "pyright"
     :program "pyright-langserver" :arguments ("--stdio"))
    (:id pyrefly :name "pyrefly"
     :program "pyrefly" :arguments ("lsp"))
    (:id ty :name "ty"
     :program "ty" :arguments ("server"))
    (:id pylsp :name "pylsp"
     :program "pylsp" :arguments nil)
    (:id jedi :name "jedi-language-server"
     :program "jedi-language-server" :arguments nil))
  "Ordered full Python language-server alternatives.")

(defconst eglotx-presets-python--executable-ancestor-limit 8
  "Maximum nearest ancestors probed for Python environments.

The project root remains a final probe when it is outside this prefix.")

(defconst eglotx-presets-python--ruff-only
  (append
   eglotx-presets--sync-methods
   '(:textDocument/codeAction
     :codeAction/resolve
     :workspace/executeCommand
     :textDocument/formatting
     :textDocument/rangeFormatting
     :textDocument/diagnostic))
  "Methods Ruff may own in the bundled Python recipe.")

(defconst eglotx-presets-python--config-file-ids
  '(("ty.toml" ty)
    ("pyrefly.toml" pyrefly)
    ("pyrightconfig.json" basedpyright pyright))
  "Mapping from server-specific config files to Python primary IDs.")

(defconst eglotx-presets-python--pyproject-section-ids
  '(("tool.ty" ty)
    ("tool.pyrefly" pyrefly)
    ("tool.basedpyright" basedpyright)
    ("tool.pyright" basedpyright pyright)
    ("tool.pylsp" pylsp))
  "Mapping from `pyproject.toml' sections to Python primary IDs.")

(defun eglotx-presets-python--bin-directories (context)
  "Return fixed virtual-environment executable directories for CONTEXT."
  (eglotx-presets--bin-directories
   context
   '(".venv/bin/" "venv/bin/" ".venv/Scripts/" "venv/Scripts/")
   eglotx-presets-python--executable-ancestor-limit))

(defun eglotx-presets-python--scan-toml-line (line multiline)
  "Scan TOML LINE given active MULTILINE string delimiter.
MULTILINE is `basic', `literal', or nil.  Strip `#...' comments outside
strings, track triple-quoted multiline strings, and count `[' / `]' nesting
outside strings and comments.  Return (CODE NEXT-MULTILINE BRACKET-DELTA)."
  (let ((len (length line))
        (index 0)
        (bracket-delta 0)
        (keep-start (unless multiline 0))
        quote escaped chunks)
    (while (< index len)
      (let ((ch (aref line index)))
        (cond
         ((eq multiline 'basic)
          (cond
           (escaped (setq escaped nil index (1+ index)))
           ((eq ch ?\\) (setq escaped t index (1+ index)))
           ((and (eq ch ?\")
                 (<= (+ index 3) len)
                 (eq (aref line (+ index 1)) ?\")
                 (eq (aref line (+ index 2)) ?\"))
            (let ((run 3))
              (while (and (< (+ index run) len)
                          (< run 5)
                          (eq (aref line (+ index run)) ?\"))
                (cl-incf run))
              (setq index (+ index run)
                    multiline nil
                    keep-start index)))
           (t (cl-incf index))))
         ((eq multiline 'literal)
          (if (and (eq ch ?')
                   (<= (+ index 3) len)
                   (eq (aref line (+ index 1)) ?')
                   (eq (aref line (+ index 2)) ?'))
              (let ((run 3))
                (while (and (< (+ index run) len)
                            (< run 5)
                            (eq (aref line (+ index run)) ?'))
                  (cl-incf run))
                (setq index (+ index run)
                      multiline nil
                      keep-start index))
            (cl-incf index)))
         (quote
          (cond
           (escaped (setq escaped nil))
           ((and (eq quote ?\") (eq ch ?\\)) (setq escaped t))
           ((eq ch quote) (setq quote nil)))
          (cl-incf index))
         ((eq ch ?#)
          (when keep-start
            (push (substring line keep-start index) chunks)
            (setq keep-start nil))
          (setq index len))
         ((eq ch ?\")
          (if (and (<= (+ index 3) len)
                   (eq (aref line (+ index 1)) ?\")
                   (eq (aref line (+ index 2)) ?\"))
              (progn
                (when keep-start
                  (push (substring line keep-start index) chunks)
                  (setq keep-start nil))
                (setq multiline 'basic
                      index (+ index 3)))
            (setq quote ?\" index (1+ index))))
         ((eq ch ?')
          (if (and (<= (+ index 3) len)
                   (eq (aref line (+ index 1)) ?')
                   (eq (aref line (+ index 2)) ?'))
              (progn
                (when keep-start
                  (push (substring line keep-start index) chunks)
                  (setq keep-start nil))
                (setq multiline 'literal
                      index (+ index 3)))
            (setq quote ?' index (1+ index))))
         ((eq ch ?\[) (cl-incf bracket-delta) (cl-incf index))
         ((eq ch ?\]) (cl-decf bracket-delta) (cl-incf index))
         (t (cl-incf index)))))
    (list (cond
           ((and keep-start (null chunks)) line)
           (keep-start
            (push (substring line keep-start len) chunks)
            (apply #'concat (nreverse chunks)))
           (chunks (apply #'concat (nreverse chunks)))
           (t ""))
          multiline
          bracket-delta)))

(defun eglotx-presets-python--pyproject-section-p (text section)
  "Return non-nil when bounded TOML TEXT declares SECTION or a child."
  (let ((case-fold-search nil)
        (quoted-section (regexp-quote section)))
    (if (not (string-match-p "\"\"\"\\|'''" text))
        (string-match-p
         (concat "^[ \t]*\\[" quoted-section
                 "\\(?:\\.[^]]+\\)?\\][ \t]*\\(?:#.*\\)?\r?$")
         text)
      (let ((header-regexp
             (concat "^[ \t]*\\[" quoted-section
                     "\\(?:\\.[^]]+\\)?\\][ \t\r]*\\'"))
            multiline
            found)
        (with-temp-buffer
          (insert text)
          (goto-char (point-min))
          (while (and (not found) (not (eobp)))
            (let* ((line (buffer-substring-no-properties
                          (line-beginning-position) (line-end-position)))
                   (scanned
                    (eglotx-presets-python--scan-toml-line line multiline)))
              (setq multiline (nth 1 scanned))
              (when (string-match-p header-regexp (nth 0 scanned))
                (setq found t)))
            (forward-line 1)))
        found))))

(defun eglotx-presets-python--dependency-section-p (section)
  "Return non-nil when TOML SECTION contains dependency declarations."
  (or (string= section "dependency-groups")
      (string-prefix-p "project.optional-dependencies" section)
      (string-match-p "\\.dependencies\\'" section)
      (string-match-p "dev-dependencies\\'" section)))

(defun eglotx-presets-python--toml-dependency-p (text package)
  "Return non-nil when bounded TOML TEXT declares exact PACKAGE dependency."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (let* ((case-fold-search nil)
           (quoted-package (regexp-quote package))
           (req-regexp
            (concat "[\"']" quoted-package
                    "\\(?:\\[[^]\"']*\\]\\)?"
                    "\\(?:[<>=!~; @][^\"']*\\)?[\"']"))
           (key-regexp (concat "^[ \t]*" quoted-package "[ \t]*="))
           (section "")
           (array-depth 0)
           multiline
           found)
      (while (and (not found) (not (eobp)))
        (let* ((line (buffer-substring-no-properties
                      (line-beginning-position) (line-end-position)))
               (scanned
                (eglotx-presets-python--scan-toml-line line multiline))
               (code (nth 0 scanned))
               (next-multiline (nth 1 scanned))
               (bracket-delta (nth 2 scanned)))
          (cond
           ((and (= array-depth 0)
                 (string-match "^[ \t]*\\[\\([^]]+\\)\\][ \t\r]*\\'" code))
            (setq section (match-string 1 code)))
           ((string-match-p "\\`[ \t\r]*\\'" code))
           ((and (= array-depth 0)
                 (string-match-p "\\.dependencies\\'" section)
                 (string-match-p key-regexp code))
            (setq found t))
           ((and (eglotx-presets-python--dependency-section-p section)
                 (string-match-p req-regexp code))
            (setq found t))
           ((and (= array-depth 0)
                 (member section '("project" "tool.uv"))
                 (string-match-p
                  "^[ \t]*\\(?:dev-\\)?dependencies[ \t]*=" code))
            (setq array-depth (max 0 bracket-delta)
                  found (string-match-p req-regexp code)))
           ((> array-depth 0)
            (setq found (string-match-p req-regexp code)
                  array-depth (max 0 (+ array-depth bracket-delta)))))
          (setq multiline next-multiline))
        (forward-line 1))
      found)))

(defun eglotx-presets-python--configured-ids (context directory)
  "Return Python primary IDs configured by DIRECTORY in CONTEXT."
  (let ((pyproject
         (eglotx-presets--read-file
          context (expand-file-name "pyproject.toml" directory)))
        ids)
    (pcase-dolist (`(,file . ,file-ids) eglotx-presets-python--config-file-ids)
      (when (eglotx-presets--regular-file-p
             context (expand-file-name file directory))
        (dolist (id file-ids)
          (cl-pushnew id ids))))
    (when pyproject
      (pcase-dolist (`(,section . ,section-ids)
                     eglotx-presets-python--pyproject-section-ids)
        (when (eglotx-presets-python--pyproject-section-p pyproject section)
          (dolist (id section-ids)
            (cl-pushnew id ids)))))
    ids))

(defun eglotx-presets-python--config-primary (context bin-directories)
  "Select an available config-backed Python primary in CONTEXT.

Nearest configuration wins.  Candidate declaration order is the stable
tie-breaker when one directory configures compatible alternatives."
  (catch 'selected
    (dolist (directory (eglotx-presets--context-directories context))
      (when-let* ((ids (eglotx-presets-python--configured-ids context directory))
                  (candidates
                   (cl-remove-if-not
                    (lambda (candidate)
                      (memq (plist-get candidate :id) ids))
                    eglotx-presets-python--primary-candidates))
                  (resolution
                   (eglotx-presets--select-primary
                    context candidates bin-directories)))
        ;; A configured project-local compatible server still outranks every
        ;; PATH alternative across the candidate set for this nearest config.
        (throw 'selected resolution)))))

(defun eglotx-presets-python--select-primary (context bin-directories)
  "Resolve exactly one full Python server for CONTEXT."
  (or (eglotx-presets-python--config-primary context bin-directories)
      (eglotx-presets--select-primary
       context eglotx-presets-python--primary-candidates bin-directories)))

(defun eglotx-presets-python--ruff-marker-p (context directory)
  "Return non-nil when DIRECTORY has a structural Ruff config in CONTEXT."
  (cl-some
   (lambda (name)
     (and (equal (eglotx-presets--config-name-segments name) '("ruff"))
          (string= (or (file-name-extension name) "") "toml")
          (eglotx-presets--regular-file-p
           context (expand-file-name name directory))))
   (eglotx-presets--directory-candidates
    context directory "\\(?:\\`\\|[._-]\\)ruff")))

(defun eglotx-presets-python--ruff-intent-p (context)
  "Return non-nil when CONTEXT explicitly adopts Ruff."
  (catch 'intent
    (dolist (directory (eglotx-presets--context-directories context))
      (when-let* ((pyproject
                   (eglotx-presets--read-file
                    context (expand-file-name "pyproject.toml" directory))))
        (when (or (eglotx-presets-python--pyproject-section-p
                   pyproject "tool.ruff")
                  (eglotx-presets-python--toml-dependency-p
                   pyproject "ruff"))
          (throw 'intent t)))
      (when (eglotx-presets-python--ruff-marker-p context directory)
        (throw 'intent t)))
    nil))

;;;###autoload
(defun eglotx-presets-python-contact (&optional interactive project)
  "Return a zero-configuration Python primary plus optional Ruff contact.

Choose one full server from basedpyright, Pyright, Pyrefly, ty,
python-lsp-server and Jedi.  The nearest project virtual environment wins
unless a nearer server-specific configuration selects an available
alternative.  Add `ruff server' only for a Ruff config, `[tool.ruff]' section,
an exact Ruff dependency, or a project-local executable.

INTERACTIVE and PROJECT have the common preset-contact semantics documented by
`eglotx-presets-mode'."
  (let* ((context (eglotx-presets--make-context project))
         (bin-directories
          (eglotx-presets-python--bin-directories context))
         (primary
          (eglotx-presets-python--select-primary context bin-directories))
         (ruff-enabled
          (and primary
               (not (eglotx-presets--add-on-disabled-p 'ruff))))
         (ruff-local
          (when ruff-enabled
            (eglotx-presets--context-local-executable
             context "ruff" bin-directories)))
         (ruff
          (and ruff-enabled
               (or ruff-local
                   (eglotx-presets-python--ruff-intent-p context))
               (eglotx-presets--context-resolve-executable
                context "ruff" ruff-local)))
         backends)
    (when primary
      (push (eglotx-presets--primary-backend primary) backends))
    (when ruff
      (push (list :name "ruff"
                  :command (list ruff "server")
                  ;; Ruff is the project's explicit lint/format owner.  Its
                  ;; narrow method filter keeps structural requests on the
                  ;; full Python primary while allowing formatting to win over
                  ;; primaries such as pylsp that also advertise it.
                  :priority 120
                  :required nil
                  :only eglotx-presets-python--ruff-only)
            backends))
    (eglotx-presets--materialize-contact
     (nreverse backends) interactive
     "No supported Python language server is executable"
     (eglotx-presets--context-project context))))

(provide 'eglotx-presets-python)
;;; eglotx-presets-python.el ends here
