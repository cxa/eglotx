;;; eglotx-preset-engine.el --- Bounded discovery for Eglotx presets  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 CHEN Xian'an

;; Author: CHEN Xian'an <xianan.chen@gmail.com>
;; Assisted-by: Codex:GPT-5

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Internal, policy-free machinery shared by the optional Eglotx presets.
;; A context owns every filesystem and executable lookup performed while one
;; Eglot contact is resolved.  Its caches deliberately do not outlive that
;; resolution: installing dependencies or editing configuration must take
;; effect on the next Eglot session without an invalidation protocol.

;;; Code:

(require 'cl-lib)
(require 'json)
(require 'project)
(require 'subr-x)
(require 'eglotx)
(require 'eglotx-eglot)

(defvar eglot-lsp-context)

(defgroup eglotx-presets nil
  "Project-aware contacts supplied separately from Eglotx core."
  :group 'eglotx
  :prefix "eglotx-presets-")

(defcustom eglotx-presets-prefer-project-local-servers t
  "Whether bundled contacts prefer project-local language servers.

When non-nil, each recipe probes only its ecosystem's fixed executable
directories between the current buffer and the Eglot project root before
consulting PATH.  Enabling this executes code installed in the project, so
enable the presets only for projects whose dependencies you trust."
  :type 'boolean
  :group 'eglotx-presets)

(defcustom eglotx-presets-disabled-add-ons nil
  "Optional add-ons that bundled recipes must not start.

Primary language servers and required companions are unaffected; selecting an
alternative primary belongs to the corresponding language recipe.  Supported
symbols are `angular', `biome', `eslint', `graphql', `golangci-lint', `ruff',
`sorbet', and `tailwindcss'."
  :type '(set
          (const :tag "Angular Language Service" angular)
          (const :tag "Biome" biome)
          (const :tag "ESLint" eslint)
          (const :tag "Embedded GraphQL Language Service" graphql)
          (const :tag "GolangCI-Lint Language Server" golangci-lint)
          (const :tag "Ruff" ruff)
          (const :tag "Sorbet" sorbet)
          (const :tag "Tailwind CSS Language Server" tailwindcss))
  :group 'eglotx-presets)

(defconst eglotx-presets--manifest-size-limit (* 1024 1024)
  "Maximum number of bytes read from one project metadata file.")

(defconst eglotx-presets--discovery-byte-limit (* 4 1024 1024)
  "Maximum aggregate bytes read during one contact resolution.")

(defconst eglotx-presets--ancestor-limit 32
  "Maximum nearest ancestors retained in one discovery context.")

(defconst eglotx-presets--marker-candidate-limit 64
  "Maximum marker candidates retained from one local directory.")

(defconst eglotx-presets--cache-miss
  (make-symbol "eglotx-presets-cache-miss")
  "Private sentinel used to cache negative discovery results.")

(defconst eglotx-presets--sync-methods
  '(:textDocument/didOpen
    :textDocument/didChange
    :textDocument/didClose
    :textDocument/didSave
    :workspace/didChangeConfiguration
    :workspace/didChangeWatchedFiles
    :workspace/configuration)
  "Lifecycle synchronization and configuration methods shared by add-ons.")

(defvar eglotx-presets--fallback-resolver nil
  "Optional function used to preserve a pre-preset Eglot contact.
The function receives INTERACTIVE and PROJECT arguments.")

(cl-defstruct (eglotx-presets--context
               (:constructor eglotx-presets--context--make))
  "Bounded state for one project contact resolution."
  project
  root
  directories
  remote-p
  (bytes-read 0)
  (attribute-cache (make-hash-table :test #'equal))
  (text-cache (make-hash-table :test #'equal))
  (json-cache (make-hash-table :test #'equal))
  (listing-cache (make-hash-table :test #'equal))
  (local-executable-cache (make-hash-table :test #'equal))
  (path-executable-cache (make-hash-table :test #'equal)))

(cl-defun eglotx-presets--context-create
    (&key project root ((:start _start)) directories remote-p
          (bytes-read 0)
          (attribute-cache (make-hash-table :test #'equal))
          (text-cache (make-hash-table :test #'equal))
          (json-cache (make-hash-table :test #'equal))
          (listing-cache (make-hash-table :test #'equal))
          (local-executable-cache (make-hash-table :test #'equal))
          (path-executable-cache (make-hash-table :test #'equal)))
  "Create a bounded discovery context.
Accepts and ignores `:start' for compatibility with callers."
  (eglotx-presets--context--make
   :project project
   :root root
   :directories directories
   :remote-p remote-p
   :bytes-read bytes-read
   :attribute-cache attribute-cache
   :text-cache text-cache
   :json-cache json-cache
   :listing-cache listing-cache
   :local-executable-cache local-executable-cache
   :path-executable-cache path-executable-cache))

(defun eglotx-presets--project-root (project)
  "Return PROJECT's normalized root, or the current directory."
  (file-name-as-directory
   (expand-file-name (if project (project-root project) default-directory))))

(defun eglotx-presets--start-directory (root)
  "Return the current buffer directory when it is below ROOT."
  (let ((candidate
         (file-name-as-directory
          (expand-file-name
           (if buffer-file-name
               (file-name-directory buffer-file-name)
             default-directory)))))
    (condition-case nil
        (if (or (equal candidate root)
                (file-in-directory-p candidate root))
            candidate
          root)
      (file-error root))))

(defun eglotx-presets--canonical-local-directory (directory)
  "Canonicalize local DIRECTORY while leaving remote names untouched."
  (if (file-remote-p directory)
      directory
    (condition-case nil
        (file-name-as-directory (file-truename directory))
      (file-error directory))))

(defun eglotx-presets--discovery-directories (start root)
  "Return bounded discovery directories between START and ROOT.

Preserve ordinary path spelling.  Canonicalize local paths only when a symlink
or case difference keeps START from sharing ROOT's lexical prefix."
  (unless (or (equal start root) (string-prefix-p root start))
    (setq start (eglotx-presets--canonical-local-directory start)
          root (eglotx-presets--canonical-local-directory root)))
  (cond
   ((or (equal start root) (string-prefix-p root start))
    (eglotx-presets--ancestor-directories start root))
   ((and (not (file-remote-p root))
         (string-prefix-p (downcase root) (downcase start)))
    (let ((directory start)
          directories
          matched)
      (while (and directory (not matched)
                  (< (length directories) eglotx-presets--ancestor-limit))
        (push directory directories)
        (if (file-equal-p directory root)
            (setq matched t)
          (let ((parent (file-name-directory (directory-file-name directory))))
            (setq directory (unless (or (null parent) (equal parent directory))
                              parent)))))
      (if matched
          (nreverse directories)
        (list root))))
   (t (list root))))

(defun eglotx-presets--ancestor-directories (start root)
  "Return bounded directories from START upward through ROOT, nearest first."
  (let ((directory start)
        directories
        done)
    (while (and (not done)
                (< (length directories) eglotx-presets--ancestor-limit))
      (push directory directories)
      (if (equal directory root)
          (setq done t)
        (let ((parent (file-name-directory (directory-file-name directory))))
          (if (or (null parent) (equal parent directory))
              (setq done t)
            (setq directory parent)))))
    (let ((nearest-first (nreverse directories)))
      (cond
       ((member root nearest-first)
        (let ((tail (member root nearest-first)))
          (nbutlast nearest-first (1- (length tail)))))
       ((equal start root) (list root))
       ;; The root is a reserved final probe even for unusually deep trees.
       (t (append nearest-first (list root)))))))

(defun eglotx-presets--make-context (&optional project)
  "Create a bounded discovery context for PROJECT."
  (let* ((project (or project
                      (let ((eglot-lsp-context t))
                        (project-current))))
         (root (eglotx-presets--project-root project))
         (start (eglotx-presets--start-directory root)))
    (eglotx-presets--context-create
     :project project
     :root root
     :directories (eglotx-presets--discovery-directories start root)
     :remote-p (file-remote-p root))))

(defun eglotx-presets--cache-get (cache key loader)
  "Return cached value for KEY in CACHE, calling LOADER on a miss.
Nil results are negative-cached."
  (let ((cached (gethash key cache eglotx-presets--cache-miss)))
    (if (not (eq cached eglotx-presets--cache-miss))
        (unless (eq cached 'missing) cached)
      (let ((value (funcall loader)))
        (puthash key (or value 'missing) cache)
        value))))

(defun eglotx-presets--cached-attributes (context path)
  "Return cached file attributes for PATH in CONTEXT, or nil."
  (eglotx-presets--cache-get
   (eglotx-presets--context-attribute-cache context) path
   (lambda ()
     (condition-case nil
         (let ((value (file-attributes path)))
           ;; `file-regular-p' follows symlinks.  Match that behavior while
           ;; retaining the target size used by bounded reads.
           (if (stringp (car-safe value))
               (file-attributes (file-truename path))
             value))
       (file-error nil)))))

(defun eglotx-presets--regular-file-p (context path)
  "Return non-nil when PATH is a regular file according to CONTEXT."
  (when-let* ((attributes (eglotx-presets--cached-attributes context path)))
    (null (car attributes))))

(defun eglotx-presets--directory-p (context path)
  "Return non-nil when PATH is a directory according to CONTEXT."
  (when-let* ((attributes (eglotx-presets--cached-attributes context path)))
    (eq (car attributes) t)))

(defun eglotx-presets--existing-directories (context directories)
  "Return existing DIRECTORIES in stable order using CONTEXT's cache."
  (and eglotx-presets-prefer-project-local-servers
       (cl-remove-if-not
        (lambda (directory)
          (eglotx-presets--directory-p context directory))
        directories)))

(defun eglotx-presets--read-file (context path)
  "Return bounded contents of PATH using CONTEXT, or nil.

Malformed, unreadable, oversized, and over-budget files are negative-cached."
  (eglotx-presets--cache-get
   (eglotx-presets--context-text-cache context) path
   (lambda ()
     (let* ((attributes (eglotx-presets--cached-attributes context path))
            (size (and attributes (file-attribute-size attributes)))
            (remaining (- eglotx-presets--discovery-byte-limit
                          (eglotx-presets--context-bytes-read context)))
            value)
       (when (and attributes
                  (null (car attributes))
                  (integerp size)
                  (<= size eglotx-presets--manifest-size-limit)
                  (<= size remaining))
         ;; Reserve the observed size before I/O.  A failing decoder or a file
         ;; that changes after `file-attributes' must not bypass the aggregate
         ;; budget repeatedly.  The read itself is capped by both limits.
         (cl-incf (eglotx-presets--context-bytes-read context) size)
         (let ((unreserved (- remaining size)))
           (condition-case nil
               (with-temp-buffer
                 (insert-file-contents
                  path nil 0
                  (1+ (min eglotx-presets--manifest-size-limit remaining)))
                 (let* ((text (buffer-string))
                        (bytes (string-bytes text))
                        (extra (max 0 (- bytes size))))
                   (cl-incf (eglotx-presets--context-bytes-read context)
                            (min extra unreserved))
                   ;; Recheck actual bytes after the read.  The file may have
                   ;; grown since `file-attributes', and decoded character
                   ;; count is not a byte budget for non-ASCII metadata.
                   (when (and (<= bytes eglotx-presets--manifest-size-limit)
                              (<= bytes remaining))
                     (setq value text))))
             ;; The amount consumed by a failed decoder is unknowable.  Spend
             ;; the remaining reservation so repeated failures stay bounded.
             (error
              (cl-incf (eglotx-presets--context-bytes-read context)
                       unreserved)))))
       value))))

(defun eglotx-presets--parse-json-object (text)
  "Return JSON object parsed from TEXT, or nil."
  (when (and (stringp text)
             (<= (string-bytes text) eglotx-presets--manifest-size-limit))
    (condition-case nil
        (let ((parsed
               (json-parse-string
                text
                :object-type 'hash-table
                :array-type 'list
                :null-object nil
                :false-object :json-false)))
          (and (hash-table-p parsed) parsed))
      (error nil))))

(defun eglotx-presets--jsonc-normalize (text)
  "Return TEXT with JSONC comments and trailing commas replaced by spaces.

The scanner recognizes JSON strings and escapes, so comment-looking text in a
string is preserved.  It does not evaluate the configuration."
  (with-temp-buffer
    (insert text)
    (goto-char (point-min))
    (let (last-comma)
      (while (not (eobp))
        (skip-chars-forward " \t\r\n")
        (unless (eobp)
          (let ((character (char-after)))
            (cond
             ((eq character ?\")
              (setq last-comma nil)
              (forward-char 1)
              (while (progn
                       (skip-chars-forward "^\"\\\\")
                       (cond
                        ((eobp) nil)
                        ((eq (char-after) ?\\)
                         (if (< (1+ (point)) (point-max))
                             (forward-char 2)
                           (goto-char (point-max)))
                         t)
                        (t (forward-char 1) nil)))))
             ((eq character ?/)
              (let ((next (char-after (1+ (point)))))
                (cond
                 ((eq next ?/)
                  (let ((start (point))
                        (end (if (search-forward "\n" nil t)
                                 (1- (point))
                               (point-max))))
                    (delete-region start end)
                    (insert " ")))
                 ((eq next ?*)
                  (let ((start (point)))
                    (forward-char 2)
                    (let ((end (if (search-forward "*/" nil t)
                                   (point)
                                 (point-max))))
                      (delete-region start end)
                      (insert " "))))
                 (t
                  (setq last-comma nil)
                  (forward-char 1)))))
             ((eq character ?,)
              (setq last-comma (point))
              (forward-char 1))
             ((memq character '(?} ?\]))
              (when last-comma
                (save-excursion
                  (goto-char last-comma)
                  (delete-char 1)
                  (insert " "))
                (setq last-comma nil))
              (forward-char 1))
             (t
              (setq last-comma nil)
              (skip-chars-forward "^] \t\r\n\"/,}")))))))
    (buffer-string)))

(defun eglotx-presets--read-json (context path)
  "Return a bounded JSON object from PATH using CONTEXT, or nil."
  (eglotx-presets--cache-get
   (eglotx-presets--context-json-cache context) path
   (lambda ()
     (when-let* ((text (eglotx-presets--read-file context path)))
       (eglotx-presets--parse-json-object text)))))

(defun eglotx-presets--read-jsonc (context path)
  "Return a bounded JSON-or-JSONC object from PATH using CONTEXT, or nil."
  (eglotx-presets--cache-get
   (eglotx-presets--context-json-cache context) (cons 'jsonc path)
   (lambda ()
     (when-let* ((text (eglotx-presets--read-file context path)))
       (or (eglotx-presets--parse-json-object text)
           (eglotx-presets--parse-json-object
            (eglotx-presets--jsonc-normalize text)))))))

(defun eglotx-presets--read-manifest (path)
  "Read a bounded JSON object from project manifest PATH.

This compatibility helper owns a one-file context.  Recipes should share the
contact's context via `eglotx-presets--read-json' instead."
  (let* ((directory (file-name-directory (expand-file-name path)))
         (context (eglotx-presets--context-create
                   :root directory
                   :directories (list directory)
                   :remote-p (file-remote-p directory))))
    (eglotx-presets--read-json context path)))

(defun eglotx-presets--directory-candidates (context directory regexp)
  "Return bounded local entries in DIRECTORY matching REGEXP.

Results, including failures, are cached in CONTEXT.  Remote directories are
never enumerated because TRAMP must fetch a complete listing before filtering."
  (eglotx-presets--cache-get
   (eglotx-presets--context-listing-cache context) (cons directory regexp)
   (lambda ()
     (unless (or (eglotx-presets--context-remote-p context)
                 (file-remote-p directory))
       (let ((case-fold-search nil))
         (condition-case nil
             (directory-files directory nil regexp t
                              eglotx-presets--marker-candidate-limit)
           (file-error nil)))))))

(defun eglotx-presets--config-name-segments (name)
  "Return punctuation-delimited stem segments in config NAME."
  (split-string (file-name-sans-extension name) "[._-]+" t))

(defun eglotx-presets--find-ancestor-file (context relative)
  "Return the nearest regular file at RELATIVE in CONTEXT's directories."
  (cl-some
   (lambda (directory)
     (let ((path (expand-file-name relative directory)))
       (and (eglotx-presets--regular-file-p context path) path)))
   (eglotx-presets--context-directories context)))

(defun eglotx-presets--bin-directories (context relatives &optional ancestor-limit)
  "Return existing RELATIVES executable directories for CONTEXT.
When ANCESTOR-LIMIT is non-nil, probe at most that many nearest directories
plus the project root."
  (when eglotx-presets-prefer-project-local-servers
    (let* ((directories (eglotx-presets--context-directories context))
           (root (eglotx-presets--context-root context))
           (bases
            (if ancestor-limit
                (let ((nearest
                       (cl-loop for directory in directories
                                repeat ancestor-limit
                                collect directory)))
                  (if (member root nearest)
                      nearest
                    (append nearest (list root))))
              directories)))
      (eglotx-presets--existing-directories
       context
       (cl-mapcan
        (lambda (directory)
          (mapcar (lambda (relative) (expand-file-name relative directory))
                  relatives))
        bases)))))

(defun eglotx-presets--exec-suffixes ()
  "Return executable suffixes on Emacs 29 and newer."
  (if (fboundp 'exec-suffixes)
      (funcall (intern "exec-suffixes"))
    (symbol-value 'exec-suffixes)))

(defun eglotx-presets--local-executable (program bin-directories)
  "Find PROGRAM in project BIN-DIRECTORIES, nearest directory first."
  (locate-file program bin-directories
               (eglotx-presets--exec-suffixes) #'file-executable-p))

(defun eglotx-presets--context-local-executable
    (context program bin-directories)
  "Resolve PROGRAM in BIN-DIRECTORIES once per CONTEXT."
  (when eglotx-presets-prefer-project-local-servers
    (eglotx-presets--cache-get
     (eglotx-presets--context-local-executable-cache context)
     (cons program bin-directories)
     (lambda ()
       (eglotx-presets--local-executable program bin-directories)))))

(defun eglotx-presets--path-executable (program root)
  "Find PROGRAM on the correct local or remote PATH for ROOT."
  (let ((default-directory root))
    (executable-find program (file-remote-p root))))

(defun eglotx-presets--context-path-executable (context program)
  "Resolve PROGRAM on CONTEXT's PATH once."
  (eglotx-presets--cache-get
   (eglotx-presets--context-path-executable-cache context) program
   (lambda ()
     (eglotx-presets--path-executable
      program (eglotx-presets--context-root context)))))

(defun eglotx-presets--process-path (path)
  "Convert executable PATH into a name suitable for `make-process'."
  (when path
    (if (file-remote-p path) (file-local-name path) path)))

(defun eglotx-presets--context-resolve-executable (context program local)
  "Resolve PROGRAM from LOCAL or CONTEXT's PATH according to user policy."
  (eglotx-presets--process-path
   (or (and eglotx-presets-prefer-project-local-servers local)
       (eglotx-presets--context-path-executable context program))))

(defun eglotx-presets--select-primary (context candidates bin-directories)
  "Select one primary from ordered CANDIDATES in CONTEXT.
Each candidate is a plist with `:program'.  Probe BIN-DIRECTORIES nearest-first
before falling back to PATH.  Return (CANDIDATE . PATH), or nil."
  (or
   (when eglotx-presets-prefer-project-local-servers
     (catch 'selected
       (dolist (directory bin-directories)
         (dolist (candidate candidates)
           (when-let* ((local
                        (eglotx-presets--context-local-executable
                         context (plist-get candidate :program)
                         (list directory))))
             (throw 'selected
                    (cons candidate (eglotx-presets--process-path local))))))))
   (catch 'selected
     (dolist (candidate candidates)
       (when-let* ((path
                    (eglotx-presets--context-resolve-executable
                     context (plist-get candidate :program) nil)))
         (throw 'selected (cons candidate path)))))))

(defun eglotx-presets--primary-backend (resolution &optional priority)
  "Build a required primary backend from RESOLUTION with optional PRIORITY."
  (let ((candidate (car resolution)))
    (list :name (plist-get candidate :name)
          :command (cons (cdr resolution)
                         (copy-sequence (plist-get candidate :arguments)))
          :priority (or priority 100)
          :required t)))

(defun eglotx-presets--path-to-uri (path)
  "Return the LSP URI corresponding to PATH on supported Eglot versions."
  (if (fboundp 'eglot-path-to-uri)
      (eglot-path-to-uri path)
    (funcall (intern "eglot--path-to-uri") path)))

(defun eglotx-presets--add-on-disabled-p (name)
  "Return non-nil when optional add-on NAME is disabled."
  (memq name eglotx-presets-disabled-add-ons))

(defun eglotx-presets--missing-contact
    (interactive missing-message &optional project)
  "Return a preserved contact or report MISSING-MESSAGE.
INTERACTIVE and PROJECT are forwarded to the optional fallback resolver."
  (or (and (functionp eglotx-presets--fallback-resolver)
           (funcall eglotx-presets--fallback-resolver interactive project))
      (if interactive
          nil
        (signal 'eglotx-configuration-error (list missing-message)))))

(defun eglotx-presets--materialize-contact
    (backends interactive missing-message &optional project)
  "Turn BACKENDS into a native or multiplexed Eglot contact.

When BACKENDS is empty, first resolve any Eglot mapping preserved for PROJECT.
Without one, return nil for INTERACTIVE lookup and otherwise signal
`eglotx-configuration-error' with MISSING-MESSAGE.  A single backend retains
its static initialization options in Eglot's native contact form."
  (pcase backends
    ('nil
     (eglotx-presets--missing-contact interactive missing-message project))
    (`(,backend)
     (append
      (copy-sequence (plist-get backend :command))
      (when (plist-member backend :initialization-options)
        (let ((options (plist-get backend :initialization-options)))
          ;; An Eglot contact function receives the server, whereas an Eglotx
          ;; descriptor function transforms the client's JSON value.  Preset
          ;; fast paths use static JSON; reject incompatible function
          ;; semantics instead of silently changing their argument contract.
          (when (functionp options)
            (signal 'eglotx-configuration-error
                    (list
                     "single-backend presets require static initialization options")))
          (list :initializationOptions (copy-tree options))))))
    (_ (apply #'eglotx-contact backends))))

(provide 'eglotx-preset-engine)
;;; eglotx-preset-engine.el ends here
