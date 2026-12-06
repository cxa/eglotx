;;; -*- lexical-binding: t; -*-

;; Copyright (C) 2026 CHEN Xian-an

;; This file is not part of GNU Emacs.

(require 'ert)
(require 'cl-lib)
(require 'seq)
(require 'json)
(require 'eglotx)
(require 'eglotx-presets)
(require 'eglotx-test)

(cl-defstruct (eglotx-prop--rng (:constructor eglotx-prop--make-rng))
  state)

(defun eglotx-prop--rng-create (seed)
  (eglotx-prop--make-rng :state (logand (abs seed) #x7fffffff)))

(defun eglotx-prop--next-raw (rng)
  (let ((next (logand (+ (* (eglotx-prop--rng-state rng) 1664525) 1013904223)
                      #x7fffffff)))
    (setf (eglotx-prop--rng-state rng) next)
    next))

(defun eglotx-prop--next-int (rng bound)
  (if (<= bound 1)
      0
    (mod (ash (eglotx-prop--next-raw rng) -8) bound)))

(defun eglotx-prop--range (rng lo hi)
  (+ lo (eglotx-prop--next-int rng (1+ (- hi lo)))))

(defun eglotx-prop--bool (rng)
  (= (eglotx-prop--next-int rng 2) 1))

(defun eglotx-prop--pick (rng items)
  (nth (eglotx-prop--next-int rng (length items)) items))

(defun eglotx-prop--shuffle (rng items)
  (let* ((vec (vconcat items))
         (len (length vec)))
    (cl-loop for idx from (1- len) downto 1
             do (let ((swap (eglotx-prop--next-int rng (1+ idx)))
                      (tmp (aref vec idx)))
                  (aset vec idx (aref vec swap))
                  (aset vec swap tmp)))
    (append vec nil)))

(defun eglotx-prop--shrink-int (value &optional target)
  (let ((goal (or target 0)))
    (unless (= value goal)
      (let* ((diff (- value goal))
             (mid (+ goal (/ diff 2)))
             (step (if (> diff 0) (1- value) (1+ value))))
        (delete-dups (list goal mid step))))))

(defun eglotx-prop--shrink-list (items &optional elem-shrink min-len)
  (let ((len (length items))
        (floor (or min-len 0))
        candidates)
    (when (> len floor)
      (when (and (= floor 0) (> len 1))
        (push nil candidates))
      (when (> len (max 2 floor))
        (let ((half (max floor (/ len 2))))
          (push (seq-take items half) candidates)))
      (dotimes (idx len)
        (let ((without (append (seq-take items idx)
                               (nthcdr (1+ idx) items))))
          (when (>= (length without) floor)
            (push without candidates)))))
    (when elem-shrink
      (dotimes (idx len)
        (dolist (smaller (funcall elem-shrink (nth idx items)))
          (let ((copy (copy-sequence items)))
            (setf (nth idx copy) smaller)
            (push copy candidates)))))
    (nreverse candidates)))

(defun eglotx-prop--eval-pred (pred value)
  (condition-case err
      (if (funcall pred value)
          nil
        "predicate returned nil")
    (ert-test-failed (format "%S" (cdr err)))
    (error (error-message-string err))))

(defun eglotx-prop--forall (seed trials gen shrink pred &optional label)
  (let ((rng (eglotx-prop--rng-create seed)))
    (cl-loop
     for trial from 1 to trials
     for original = (funcall gen rng)
     for reason = (eglotx-prop--eval-pred pred original)
     when reason
     do (let ((current original)
              (current-reason reason)
              (steps 0)
              (keep-shrinking t))
          (while (and keep-shrinking shrink (< steps 64))
            (setq keep-shrinking nil)
            (cl-incf steps)
            (cl-loop for candidate in (funcall shrink current)
                     for cand-reason = (eglotx-prop--eval-pred pred candidate)
                     when cand-reason
                     do (setq current candidate
                              current-reason cand-reason
                              keep-shrinking t)
                     and return nil))
          (ert-fail
           (format "%sseed=%S trial=%d original=%S minimized=%S reason=%s"
                   (if label (format "[%s] " label) "")
                   seed trial original current current-reason))))))

(cl-defmacro eglotx-prop--with-directory ((directory) &body body)
  (declare (indent 1) (debug (sexp body)))
  `(let ((,directory (file-name-as-directory
                      (make-temp-file "eglotx-prop-" t))))
     (unwind-protect
         (progn ,@body)
       (delete-directory ,directory t))))

(defun eglotx-prop--write-file (root relative contents)
  (let ((path (expand-file-name relative root)))
    (make-directory (file-name-directory path) t)
    (write-region contents nil path nil 'silent)
    path))

(defun eglotx-prop--make-executable (root relative)
  (let ((path (eglotx-prop--write-file root relative "#!/bin/sh\nexit 0\n")))
    (set-file-modes path #o755)
    path))

(defun eglotx-prop--local-server (root name)
  (eglotx-prop--make-executable root (concat "node_modules/.bin/" name)))

(defun eglotx-prop--project (root)
  (cons 'transient (file-name-as-directory root)))

(defun eglotx-prop--backend (contact name)
  (seq-find (lambda (backend) (equal (plist-get backend :name) name))
            (plist-get (cdr contact) :backend-specs)))

(defun eglotx-prop--install-vue-server (root)
  (let* ((pkg (expand-file-name "node_modules/@vue/language-server/" root))
         (bin (eglotx-prop--make-executable pkg "bin/vue-language-server.js"))
         (link (expand-file-name "node_modules/.bin/vue-language-server" root)))
    (eglotx-prop--write-file
     pkg "package.json"
     "{\"name\":\"@vue/language-server\",\"version\":\"3.3.7\"}")
    (eglotx-prop--write-file
     root "node_modules/@vue/typescript-plugin/package.json"
     "{\"name\":\"@vue/typescript-plugin\",\"version\":\"3.3.7\"}")
    (make-directory (file-name-directory link) t)
    (make-symbolic-link bin link t)
    link))

(defun eglotx-prop--install-biome-server (root version)
  (let* ((pkg (expand-file-name "node_modules/@biomejs/biome/" root))
         (bin (eglotx-prop--make-executable pkg "bin/biome"))
         (link (expand-file-name "node_modules/.bin/biome" root)))
    (eglotx-prop--write-file
     pkg "package.json"
     (format "{\"name\":\"@biomejs/biome\",\"version\":\"%s\"}" version))
    (make-directory (file-name-directory link) t)
    (make-symbolic-link bin link t)
    link))

(defun eglotx-prop--clear-all-watches (server)
  (dolist (backend (eglotx--backends server))
    (let ((ids (hash-table-keys (eglotx--backend-registration-methods backend))))
      (when ids
        (eglotx--handle-registration-request
         server backend
         (list :unregistrations
               (vconcat
                (mapcar (lambda (id)
                          (list :id id
                                :method "workspace/didChangeWatchedFiles"))
                        ids)))
         nil))))
  (eglotx-test--wait-until
   (lambda () (not (eglotx--watch-rebuild-queued-p server)))
   1.0)
  (eglotx--remove-file-watches server))

(defun eglotx-prop--register-watch (server name id pattern)
  (eglotx-test--request-client
   server name "client/registerCapability"
   (list :registrations
         (vector (list :id id
                       :method "workspace/didChangeWatchedFiles"
                       :registerOptions
                       (list :watchers (vector (list :globPattern pattern))))))))

(defun eglotx-prop--unregister-watch (server name id &optional method)
  (eglotx-test--request-client
   server name "client/unregisterCapability"
   (list :unregistrations
         (vector (list :id id
                       :method (or method "workspace/didChangeWatchedFiles"))))))

(defun eglotx-prop--symbol-command (name)
  (list
   (eglotx-test--emacs-program) "-Q" "--batch"
   "--eval" "(setq noninteractive nil)"
   "-l" eglotx-test--fake-server
   "--eval"
   (concat
    "(progn (setq noninteractive t) "
    "(advice-add 'eglotx-test--capabilities :filter-return "
    "(lambda (caps) (append caps '(:documentSymbolProvider t)))) "
    "(advice-add 'eglotx-test--handle-request-now :around "
    "(lambda (old id method params) "
    "(if (string= method \"textDocument/documentSymbol\") "
    "(eglotx-test--send-result id (plist-get params :payload)) "
    "(funcall old id method params)))) "
    "(kill-emacs (eglotx-test--main)))")
   "--" name))

(defun eglotx-prop--exit-spec (name delay)
  (list
   :name name
   :command
   (list
    (eglotx-test--emacs-program) "-Q" "--batch"
    "--eval" "(setq noninteractive nil)"
    "-l" eglotx-test--fake-server
    "--eval"
    (format
     (concat
      "(progn (setq noninteractive t) "
      "(advice-add 'eglotx-test--handle-notification :around "
      "(lambda (original method params) "
      "(if (string= method \"exit\") "
      "%s (funcall original method params)))) "
      "(kill-emacs (eglotx-test--main)))")
     (if delay
         (format "(progn (sleep-for %S) (funcall original method params))" delay)
       "nil"))
    "--" name)))

(defun eglotx-prop--gen-json-value (rng depth)
  (if (<= depth 0)
      (pcase (eglotx-prop--next-int rng 5)
        (0 t)
        (1 :json-false)
        (2 (eglotx-prop--range rng -100 100))
        (3 (format "val-%d" (eglotx-prop--next-int rng 50)))
        (_ nil))
    (pcase (eglotx-prop--next-int rng 3)
      (0 (let ((keys '(:a :b :tsserver :path :enabled :nested))
               (n (eglotx-prop--range rng 1 3))
               plist)
           (dotimes (_ n)
             (let ((k (eglotx-prop--pick rng keys)))
               (unless (plist-member plist k)
                 (setq plist (plist-put plist k
                                        (eglotx-prop--gen-json-value
                                         rng (1- depth)))))))
           (or plist (list :k 1))))
      (1 (let ((n (eglotx-prop--range rng 0 3))
               items)
           (dotimes (_ n)
             (push (eglotx-prop--gen-json-value rng (1- depth)) items))
           (vconcat items)))
      (_ (eglotx-prop--gen-json-value rng 0)))))

(ert-deftest eglotx-prop-b1-materialize-contact-initialization-options ()
  (eglotx-prop--forall
   101 40
   (lambda (rng)
     (let* ((argc (eglotx-prop--range rng 0 3))
            (cmd (cons (format "srv-%d" (eglotx-prop--next-int rng 10))
                       (cl-loop for i from 1 to argc
                                collect (format "--arg%d" i))))
            (kind (eglotx-prop--pick rng '(static absent function)))
            (opts (pcase kind
                    ('static (eglotx-prop--gen-json-value rng 2))
                    ('function (let ((tag (eglotx-prop--next-int rng 100)))
                                 (lambda (x) (list tag x))))
                    (_ nil))))
       (list cmd kind opts)))
   (lambda (case)
     (pcase-let ((`(,cmd ,kind ,opts) case))
       (append
        (when (> (length cmd) 1)
          (list (list (list (car cmd)) kind opts)))
        (when (and (eq kind 'static) (consp opts) (> (length opts) 2))
          (list (list cmd kind (list :a (plist-get opts (car opts)))))))))
   (lambda (case)
     (pcase-let* ((`(,cmd ,kind ,opts) case)
                  (backend (append (list :name "srv" :command cmd)
                                   (unless (eq kind 'absent)
                                     (list :initialization-options opts)))))
       (pcase kind
         ('absent
          (let ((res (eglotx-presets--materialize-contact
                      (list backend) nil "missing")))
            (and (equal res cmd)
                 (not (plist-member res :initializationOptions)))))
         ('static
          (let ((res (eglotx-presets--materialize-contact
                      (list backend) nil "missing")))
            (and (equal res (append cmd (list :initializationOptions opts)))
                 (or (atom opts)
                     (not (eq (plist-get res :initializationOptions) opts))))))
         ('function
          (let (errored-non-interactive errored-interactive)
            (condition-case nil
                (eglotx-presets--materialize-contact
                 (list backend) nil "missing")
              (eglotx-configuration-error (setq errored-non-interactive t)))
            (condition-case nil
                (eglotx-presets--materialize-contact
                 (list backend) t "missing")
              (eglotx-configuration-error (setq errored-interactive t)))
            (and errored-non-interactive errored-interactive))))))
   "B1-materialize-contact"))

(ert-deftest eglotx-prop-b2-typescript-sdk-detector ()
  (eglotx-prop--forall
   102 25
   (lambda (rng)
     (let* ((depth (eglotx-prop--range rng 1 4))
            (levels
             (cl-loop
              repeat depth
              collect (list (eglotx-prop--bool rng)
                            (eglotx-prop--bool rng)
                            (eglotx-prop--bool rng))))
            (cur-depth (eglotx-prop--range rng 0 (1- depth))))
       (list levels cur-depth)))
   (lambda (case)
     (pcase-let ((`(,levels ,cur-depth) case))
       (when (> (length levels) 1)
         (let* ((new-levels (seq-take levels (1- (length levels))))
                (new-cur (min cur-depth (1- (length new-levels)))))
           (list (list new-levels new-cur))))))
   (lambda (case)
     (pcase-let ((`(,levels ,cur-depth) case))
       (eglotx-prop--with-directory (root)
         (let ((dir root)
               dirs expected)
           (dotimes (idx (length levels))
             (when (> idx 0)
               (setq dir (file-name-as-directory
                          (expand-file-name (format "pkg%d" idx) dir)))
               (make-directory dir t))
             (push dir dirs)
             (pcase-let ((`(,has-ts ,has-lib ,has-decoy) (nth idx levels)))
               (let ((lib-dir (expand-file-name "node_modules/typescript/lib/" dir)))
                 (when (or has-ts has-lib has-decoy)
                   (make-directory lib-dir t))
                 (when has-ts
                   (eglotx-prop--write-file dir "node_modules/typescript/lib/typescript.js" ""))
                 (when has-lib
                   (eglotx-prop--write-file dir "node_modules/typescript/lib/tsserverlibrary.js" ""))
                 (when has-decoy
                   (eglotx-prop--write-file dir "node_modules/typescript/lib/tsserver.js" "")))))
           (setq dirs (nreverse dirs))
           (cl-loop for idx from cur-depth downto 0
                    for flags = (nth idx levels)
                    when (or (nth 0 flags) (nth 1 flags))
                    do (setq expected
                             (file-name-as-directory
                              (expand-file-name
                               "node_modules/typescript/lib"
                               (nth idx dirs))))
                    and return nil)
           (let* ((default-directory (nth cur-depth dirs))
                  (context (eglotx-presets--make-context
                            (eglotx-prop--project root)))
                  (actual (eglotx-presets--typescript-sdk-directory context)))
             (equal actual expected))))))
   "B2-typescript-sdk-detector"))

(ert-deftest eglotx-prop-b3-vue-embedded-addons-and-only ()
  (eglotx-prop--forall
   103 20
   (lambda (rng)
     (list (eglotx-prop--pick rng '(none global local))
           (eglotx-prop--bool rng)
           (eglotx-prop--pick rng '(none flat rc))
           (eglotx-prop--bool rng)
           (eglotx-prop--pick rng '(none partial full))
           (eglotx-prop--bool rng)))
   (lambda (case)
     (pcase-let ((`(,eb ,ei ,ec ,tw ,bm ,gq) case))
       (delq nil
             (list (when tw (list eb ei ec nil bm gq))
                   (when gq (list eb ei ec tw bm nil))
                   (when (not (eq bm 'none)) (list eb ei ec tw 'none gq))
                   (when (not (eq ec 'none)) (list eb ei 'none tw bm gq))))))
   (lambda (case)
     (pcase-let ((`(,eslint-bin ,eslint-ignore ,eslint-cfg ,tailwind ,biome ,graphql) case))
       (eglotx-prop--with-directory (root)
         (eglotx-prop--with-directory (global-bin)
           (eglotx-prop--install-vue-server root)
           (eglotx-prop--local-server root "typescript-language-server")
           (pcase eslint-bin
             ('local (eglotx-prop--local-server root "vscode-eslint-language-server"))
             ('global (eglotx-prop--make-executable global-bin "vscode-eslint-language-server")))
           (when eslint-ignore
             (eglotx-prop--write-file root ".eslintignore" "dist\n"))
           (pcase eslint-cfg
             ('flat (eglotx-prop--write-file root "eslint.config.js" ""))
             ('rc (eglotx-prop--write-file root ".eslintrc.json" "{}")))
           (when tailwind
             (eglotx-prop--local-server root "tailwindcss-language-server")
             (eglotx-prop--write-file root "tailwind.config.js" ""))
           (unless (eq biome 'none)
             (eglotx-prop--install-biome-server root "2.5.4")
             (eglotx-prop--write-file
              root "biome.json"
              (if (eq biome 'full)
                  "{\"html\":{\"experimentalFullSupportEnabled\":true}}\n"
                "{}\n")))
           (when graphql
             (eglotx-prop--local-server root "graphql-lsp")
             (eglotx-prop--write-file root ".graphqlrc.json" "{}"))
           (let* ((default-directory root)
                  (exec-path (list global-bin))
                  (eglotx-presets-disabled-add-ons nil)
                  (eglotx-presets-prefer-project-local-servers t)
                  (contact (eglotx-presets-vue-contact
                            nil (eglotx-prop--project root)))
                  (specs (plist-get (cdr contact) :backend-specs))
                  (expect-eslint (and (not (eq eslint-bin 'none))
                                      (not (eq eslint-cfg 'none))))
                  (eslint-backend (eglotx-prop--backend contact "eslint")))
             (and (eq (car contact) 'eglotx-server)
                  (eq (not (null eslint-backend)) expect-eslint)
                  (cl-every
                   (lambda (spec)
                     (let ((name (plist-get spec :name)))
                       (or (member name '("vue" "typescript"))
                           (and (consp (plist-get spec :only))
                                (equal (plist-get spec :languages) '("vue"))))))
                   specs)))))))
   "B3-vue-embedded-addons"))

(ert-deftest eglotx-prop-b4-absolute-fallback-tls-preserves-addons ()
  (eglotx-prop--forall
   104 20
   (lambda (rng)
     (let ((mode (eglotx-prop--pick
                  rng '(typescript-mode typescript-ts-mode tsx-ts-mode js-mode js-ts-mode)))
           (extra-args (eglotx-prop--pick
                        rng '(("--stdio")
                              ("--stdio" "--log-level" "4")
                              ("--stdio" "--tsserver-log-verbosity" "verbose"))))
           (addons (delq nil
                         (list (and (eglotx-prop--bool rng) 'eslint)
                               (and (eglotx-prop--bool rng) 'tailwind)
                               (and (eglotx-prop--bool rng) 'biome)))))
       (list mode extra-args (or addons '(eslint)))))
   (lambda (case)
     (pcase-let ((`(,mode ,args ,addons) case))
       (when (> (length addons) 1)
         (list (list mode args (cdr addons))))))
   (lambda (case)
     (pcase-let ((`(,mode ,args ,addons) case))
       (eglotx-prop--with-directory (root)
         (eglotx-prop--with-directory (nvm-bin)
           (let* ((tls (eglotx-prop--make-executable
                        nvm-bin "typescript-language-server"))
                  (command (cons tls args))
                  (major-mode mode)
                  (default-directory root)
                  (exec-path nil)
                  (eglotx-presets-disabled-add-ons nil)
                  (eglotx-presets-prefer-project-local-servers t)
                  (eglotx-presets--fallback-programs `((,mode . ,command)))
                  (eglotx-presets--fallback-resolver
                   #'eglotx-presets--fallback-contact))
             (when (memq 'eslint addons)
               (eglotx-prop--local-server root "vscode-eslint-language-server")
               (eglotx-prop--write-file root "eslint.config.js" ""))
             (when (memq 'tailwind addons)
               (eglotx-prop--local-server root "tailwindcss-language-server")
               (eglotx-prop--write-file root "tailwind.config.js" ""))
             (when (memq 'biome addons)
               (eglotx-prop--local-server root "biome")
               (eglotx-prop--write-file root "biome.json" "{}"))
             (let* ((contact (eglotx-presets-javascript-typescript-contact
                              nil (eglotx-prop--project root)))
                    (ts-backend (eglotx-prop--backend contact "typescript"))
                    (names (mapcar (lambda (b) (plist-get b :name))
                                   (plist-get (cdr contact) :backend-specs))))
               (and (eq (car contact) 'eglotx-server)
                    (equal (plist-get ts-backend :command) command)
                    (cl-every
                     (lambda (addon)
                       (member (pcase addon
                                 ('eslint "eslint")
                                 ('tailwind "tailwindcss")
                                 ('biome "biome"))
                               names))
                     addons))))))))
   "B4-absolute-fallback-tls"))

(ert-deftest eglotx-prop-b5-eslint-settings-omit-rules ()
  (eglotx-prop--forall
   105 30
   (lambda (rng)
     (let ((depth (eglotx-prop--range rng 1 4)))
       (cl-loop for i from 1 to depth
                collect (format "dir-%d" (eglotx-prop--next-int rng 20)))))
   (lambda (parts)
     (when (> (length parts) 1)
       (list (cdr parts))))
   (lambda (parts)
     (eglotx-prop--with-directory (root)
       (let* ((pkg (file-name-as-directory
                    (expand-file-name (mapconcat #'identity parts "/") root)))
              (direct (progn (make-directory pkg t)
                             (eglotx-presets--eslint-settings pkg)))
              (direct-save (plist-get direct :codeActionOnSave)))
         (eglotx-prop--local-server pkg "typescript-language-server")
         (eglotx-prop--local-server pkg "vscode-eslint-language-server")
         (eglotx-prop--write-file pkg "eslint.config.js" "")
         (let* ((default-directory pkg)
                (exec-path nil)
                (eglotx-presets-disabled-add-ons nil)
                (contact (eglotx-presets-javascript-typescript-contact
                          nil (eglotx-prop--project pkg)))
                (eslint-backend (eglotx-prop--backend contact "eslint"))
                (wire-settings (plist-get eslint-backend :settings))
                (wire-save (plist-get wire-settings :codeActionOnSave)))
           (and (eq (plist-get direct-save :enable) t)
                (equal (plist-get direct-save :mode) "all")
                (not (plist-member direct-save :rules))
                (eq (plist-get wire-save :enable) t)
                (equal (plist-get wire-save :mode) "all")
                (not (plist-member wire-save :rules)))))))
   "B5-eslint-omit-rules"))

(ert-deftest eglotx-prop-b6-js-ts-passes-nearest-monorepo-tsdk ()
  (eglotx-prop--forall
   106 25
   (lambda (rng)
     (let* ((depth (eglotx-prop--range rng 1 4))
            (sdks (cl-loop repeat depth
                           collect (eglotx-prop--bool rng)))
            (cur-depth (eglotx-prop--range rng 0 (1- depth)))
            (with-addon (eglotx-prop--bool rng))
            (use-fallback (eglotx-prop--bool rng)))
       (list sdks cur-depth with-addon use-fallback)))
   (lambda (case)
     (pcase-let ((`(,sdks ,cur-depth ,with-addon ,use-fallback) case))
       (when (> (length sdks) 1)
         (let* ((trimmed (seq-take sdks (1- (length sdks))))
                (new-cur (min cur-depth (1- (length trimmed)))))
           (list (list trimmed new-cur with-addon use-fallback))))))
   (lambda (case)
     (pcase-let ((`(,sdks ,cur-depth ,with-addon ,use-fallback) case))
       (eglotx-prop--with-directory (root)
         (eglotx-prop--with-directory (nvm-bin)
           (let ((dir root)
                 dirs expected-tsdk)
             (dotimes (idx (length sdks))
               (when (> idx 0)
                 (setq dir (file-name-as-directory
                            (expand-file-name (format "pkg-%d" idx) dir)))
                 (make-directory dir t))
               (push dir dirs)
               (when (nth idx sdks)
                 (eglotx-prop--write-file
                  dir "node_modules/typescript/lib/typescript.js" "")))
             (setq dirs (nreverse dirs))
             (cl-loop for idx from cur-depth downto 0
                      when (nth idx sdks)
                      do (setq expected-tsdk
                               (file-name-as-directory
                                (expand-file-name
                                 "node_modules/typescript/lib"
                                 (nth idx dirs))))
                      and return nil)
             (let* ((tls (if use-fallback
                             (eglotx-prop--make-executable
                              nvm-bin "typescript-language-server")
                           (eglotx-prop--local-server
                            root "typescript-language-server")))
                    (major-mode 'typescript-ts-mode)
                    (default-directory (nth cur-depth dirs))
                    (exec-path nil)
                    (eglotx-presets-disabled-add-ons nil)
                    (eglotx-presets-prefer-project-local-servers t)
                    (eglotx-presets--fallback-programs
                     (when use-fallback
                       `((typescript-ts-mode . (,tls "--stdio")))))
                    (eglotx-presets--fallback-resolver
                     (when use-fallback #'eglotx-presets--fallback-contact)))
               (when with-addon
                 (eglotx-prop--local-server root "vscode-eslint-language-server")
                 (eglotx-prop--write-file root "eslint.config.js" ""))
               (let* ((contact (eglotx-presets-javascript-typescript-contact
                                nil (eglotx-prop--project root)))
                      (expected-opts (when expected-tsdk
                                       (list :tsserver (list :path expected-tsdk)))))
                 (if with-addon
                     (let ((ts (eglotx-prop--backend contact "typescript")))
                       (and (eq (car contact) 'eglotx-server)
                            (equal (plist-get ts :initialization-options)
                                   expected-opts)))
                   (if expected-opts
                       (equal contact
                              (list tls "--stdio"
                                    :initializationOptions expected-opts))
                     (equal contact (list tls "--stdio")))))))))))
   "B6-monorepo-tsdk"))

(ert-deftest eglotx-prop-b7-file-watch-outage-and-reinstall ()
  (eglotx-test--with-server
      (server (list (eglotx-test--spec "alpha")
                    (eglotx-test--spec "beta-full")))
    (eglotx-test--initialize server)
    (eglotx-prop--forall
     107 8
     (lambda (rng)
       (let* ((n-init (eglotx-prop--range rng 1 3))
              (init-pats (cl-loop for i from 1 to n-init
                                  collect (format "**/*.init%d" i)))
              (revert-p (eglotx-prop--bool rng))
              (n-extra (eglotx-prop--range rng 1 3))
              (extra-pats (cl-loop for i from 1 to n-extra
                                   collect (format "**/*.ext%d" i))))
         (list init-pats revert-p extra-pats)))
     (lambda (case)
       (pcase-let ((`(,init-pats ,revert-p ,extra-pats) case))
         (append
          (when (> (length init-pats) 1)
            (list (list (cdr init-pats) revert-p extra-pats)))
          (when (> (length extra-pats) 1)
            (list (list init-pats revert-p (cdr extra-pats)))))))
     (lambda (case)
       (pcase-let ((`(,init-pats ,revert-p ,extra-pats) case)
                   (root (make-temp-file "eglotx-prop-b7-" t))
                   (calls 0)
                   (removals 0))
         (unwind-protect
             (progn
               (setf (eglot--project server) (cons 'transient root)
                     (eglotx--project-directory server) root)
               (cl-letf (((symbol-function 'eglot-register-capability)
                          (lambda (&rest _) (cl-incf calls)))
                         ((symbol-function 'eglot-unregister-capability)
                          (lambda (&rest _) (cl-incf removals)))
                         ((symbol-function 'display-warning) #'ignore))
                 (dotimes (i (length init-pats))
                   (eglotx-prop--register-watch
                    server "alpha" (format "init-%d" i) (nth i init-pats)))
                 (unless (eglotx-test--wait-until
                          (lambda ()
                            (and (>= calls 1)
                                 (eglotx--watch-registration-active-p server)
                                 (not (eglotx--watch-rebuild-queued-p server))))
                          1.0)
                   (ert-fail "initial watch registration did not settle"))
                 (let ((calls-before-outage calls)
                       (removals-before-outage removals))
                   (delete-directory root)
                   (dotimes (i (length extra-pats))
                     (eglotx-prop--register-watch
                      server "alpha" (format "ext-%d" i) (nth i extra-pats)))
                   (unless (eglotx-test--wait-until
                            (lambda () (timerp (eglotx--watch-rebuild-retry-timer server)))
                            1.0)
                     (ert-fail "outage did not arm retry timer"))
                   (when revert-p
                     (dotimes (i (length extra-pats))
                       (eglotx-prop--unregister-watch
                        server "alpha" (format "ext-%d" i)))
                     (eglotx-test--wait-until
                      (lambda () (not (eglotx--watch-rebuild-queued-p server)))
                      1.0))
                   (let ((preserved-ok
                          (and (= calls calls-before-outage)
                               (= removals removals-before-outage)
                               (eglotx--watch-registration-active-p server)
                               (timerp (eglotx--watch-rebuild-retry-timer server))
                               (null (eglotx--watch-registration-watchers server))))
                         (expected-count (+ (length init-pats)
                                            (if revert-p 0 (length extra-pats)))))
                     (make-directory root)
                     (eglotx-retry-file-watches server)
                     (unless (eglotx-test--wait-until
                              (lambda () (= calls (1+ calls-before-outage)))
                              1.0)
                       (ert-fail "restored project did not reinstall watchers"))
                     (prog1
                         (and preserved-ok
                              (= removals (1+ removals-before-outage))
                              (= (length (eglotx--watch-registration-watchers server))
                                 expected-count)
                              (null (eglotx--watch-rebuild-retry-timer server)))
                       (eglotx-prop--clear-all-watches server))))))
           (cl-letf (((symbol-function 'eglot-unregister-capability) #'ignore))
             (eglotx-prop--clear-all-watches server))
           (when (file-directory-p root) (delete-directory root t)))))
     "B7-file-watch-outage")))

(ert-deftest eglotx-prop-b8-file-watch-backoff-and-throttling ()
  (eglotx-test--with-server
      (server (list (eglotx-test--spec "alpha")
                    (eglotx-test--spec "beta-full")))
    (eglotx-test--initialize server)
    (eglotx-prop--forall
     108 8
     (lambda (rng)
       (let* ((base (eglotx-prop--pick rng '(0.5 1.0 2.0 15.0)))
              (n-retries (eglotx-prop--range rng 2 6))
              (switch-at (when (eglotx-prop--bool rng)
                           (eglotx-prop--range rng 2 n-retries)))
              (owner-at (eglotx-prop--range rng 1 n-retries)))
         (list base n-retries switch-at owner-at)))
     (lambda (case)
       (pcase-let ((`(,base ,n-retries ,switch-at ,owner-at) case))
         (when (> n-retries 2)
           (list (list base (1- n-retries)
                       (and switch-at (<= switch-at (1- n-retries)) switch-at)
                       (min owner-at (1- n-retries)))))))
     (lambda (case)
       (pcase-let* ((`(,base ,n-retries ,switch-at ,owner-at) case)
                    (eglotx--file-watch-retry-base-delay base)
                    (eglotx--file-watch-retry-max-delay 60.0)
                    (calls 0)
                    (compiles 0)
                    (compile-fn (symbol-function 'eglotx--compile-file-watcher))
                    (succeed nil)
                    (warnings nil)
                    (ok t))
         (unwind-protect
             (cl-letf (((symbol-function 'eglot-register-capability)
                        (lambda (&rest _)
                          (cl-incf calls)
                          (unless succeed
                            (if (and switch-at (>= calls switch-at))
                                (error "Failure B")
                              (error "Failure A")))))
                       ((symbol-function 'eglot-unregister-capability) #'ignore)
                       ((symbol-function 'display-warning)
                        (lambda (_type msg &rest _) (push msg warnings)))
                       ((symbol-function 'eglotx--compile-file-watcher)
                        (lambda (facade watcher)
                          (cl-incf compiles)
                          (funcall compile-fn facade watcher))))
               (eglotx-prop--register-watch server "alpha" "w1" "**/*.el")
               (unless (eglotx-test--wait-until (lambda () (= calls 1)) 1.0)
                 (ert-fail "initial failed attempt did not run"))
               (let ((expected-delay (min 60.0 (* 2.0 base)))
                     (expected-warns 1)
                     (last-msg "Failure A")
                     (last-warn-delay base))
                 (setq ok (and ok
                               (= compiles 1)
                               (= (eglotx--watch-rebuild-retry-delay server)
                                  expected-delay)
                               (= (length warnings) expected-warns)))
                 (cl-loop
                  for step from 2 to n-retries
                  do (progn
                       (when (= step owner-at)
                         (let ((timer-before (eglotx--watch-rebuild-retry-timer server))
                               (delay-before (eglotx--watch-rebuild-retry-delay server)))
                           (eglotx-prop--register-watch server "beta-full" "w2" "**/*.el")
                           (setq ok (and ok
                                         (= calls (1- step))
                                         (eq timer-before
                                             (eglotx--watch-rebuild-retry-timer server))
                                         (= delay-before
                                            (eglotx--watch-rebuild-retry-delay server))))))
                       (let ((cur-delay (eglotx--watch-rebuild-retry-delay server))
                             (cur-msg (if (and switch-at (>= step switch-at))
                                          "Failure B"
                                        "Failure A"))
                             (compiles-before compiles)
                             (timer (eglotx--watch-rebuild-retry-timer server)))
                         (cancel-timer timer)
                         (eglotx--retry-file-watch-rebuild server)
                         (unless (eglotx-test--wait-until
                                  (lambda () (= calls step)) 1.0)
                           (ert-fail "retry step did not run"))
                         (when (or (not (equal cur-msg last-msg))
                                   (and (= cur-delay 60.0)
                                        (< last-warn-delay 60.0)))
                           (cl-incf expected-warns)
                           (setq last-msg cur-msg
                                 last-warn-delay cur-delay))
                         (setq expected-delay (min 60.0 (* 2.0 cur-delay)))
                         (setq ok (and ok
                                       (= compiles compiles-before)
                                       (= (eglotx--watch-rebuild-retry-delay server)
                                          expected-delay)
                                       (= (length warnings) expected-warns))))))
                 (let ((prev-timer (eglotx--watch-rebuild-retry-timer server))
                       (compiles-before-manual compiles))
                   (eglotx-retry-file-watches server)
                   (setq ok (and ok
                                 (not (memq prev-timer timer-list))
                                 (<= (eglotx--watch-rebuild-retry-delay server)
                                     (min 60.0 (* 2.0 base)))))
                   (unless (eglotx-test--wait-until
                            (lambda () (= calls (1+ n-retries))) 1.0)
                     (ert-fail "manual retry did not fire"))
                   (setq ok (and ok (= compiles compiles-before-manual))))
                 (let ((compiles-before-recover compiles))
                   (setq succeed t)
                   (eglotx-retry-file-watches server)
                   (unless (eglotx-test--wait-until
                            (lambda () (eglotx--watch-registration-active-p server)) 1.0)
                     (ert-fail "recovery retry did not succeed"))
                   (and ok
                        (= compiles compiles-before-recover)
                        (null (eglotx--watch-rebuild-retry-timer server))
                        (null (eglotx--watch-rebuild-warning server))
                        (= (eglotx--watch-rebuild-retry-delay server) base)))))
           (cl-letf (((symbol-function 'eglot-unregister-capability) #'ignore))
             (eglotx-prop--clear-all-watches server)))))
     "B8-file-watch-backoff")))

(ert-deftest eglotx-prop-b9-relative-pattern-and-watcher-sort ()
  (eglotx-prop--forall
   109 30
   (lambda (rng)
     (let ((items
            (cl-loop
             repeat (eglotx-prop--range rng 2 7)
             for kind = (eglotx-prop--pick rng '(1 2 4 7))
             for pat = (eglotx-prop--pick rng '("*.el" "*.py" "**/*.ts" "a/**" "z/**"))
             collect
             (if (eglotx-prop--bool rng)
                 (let ((uri (eglotx-prop--pick
                             rng '("file:///eglotx-test/"
                                   "file:///external/stdlib/"
                                   "file:///opt/toolchain/")))
                       (ws-p (eglotx-prop--bool rng)))
                   (list :globPattern
                         (list :baseUri (if ws-p (list :uri uri :name "ext") uri)
                               :pattern pat)
                         :kind kind))
               (list :globPattern pat :kind kind)))))
       (list (eglotx-prop--shuffle rng items)
             (eglotx-prop--shuffle rng items))))
   (lambda (pair)
     (when (> (length (car pair)) 2)
       (list (list (cdr (car pair)) (cdr (car pair))))))
   (lambda (pair)
     (let* ((a (mapcar #'eglotx--normalize-file-watcher (car pair)))
            (b (mapcar #'eglotx--normalize-file-watcher (cadr pair)))
            (sorted-a (sort (copy-sequence a) #'eglotx--file-watcher-less-p))
            (sorted-b (sort (copy-sequence b) #'eglotx--file-watcher-less-p))
            (orig-a (copy-tree (car pair)))
            (base-preserved
             (cl-every
              (lambda (raw norm)
                (let ((rglob (plist-get raw :globPattern))
                      (nglob (plist-get norm :globPattern)))
                  (if (listp rglob)
                      (let* ((rb (plist-get rglob :baseUri))
                             (ruri (if (listp rb) (plist-get rb :uri) rb)))
                        (and (equal (plist-get nglob :baseUri) ruri)
                             (equal (plist-get nglob :pattern)
                                    (plist-get rglob :pattern))))
                    (equal nglob rglob))))
              (car pair) a))
            (irreflexive
             (cl-every (lambda (w) (not (eglotx--file-watcher-less-p w w)))
                       sorted-a))
            (ordered
             (cl-loop for x in sorted-a
                      for y in (cdr sorted-a)
                      always (or (equal x y)
                                 (and (eglotx--file-watcher-less-p x y)
                                      (not (eglotx--file-watcher-less-p y x)))))))
       (and (equal (car pair) orig-a)
            base-preserved
            irreflexive
            ordered
            (equal sorted-a sorted-b))))
   "B9-relative-pattern-sort"))

(ert-deftest eglotx-prop-b10-dynamic-registration-contract ()
  (eglotx-test--with-server
      (server (list (eglotx-test--spec "alpha")
                    (eglotx-test--spec "beta-full")))
    (eglotx-test--initialize server)
    (let ((backend (eglotx-test--backend server "alpha")))
      (eglotx-prop--forall
       110 12
       (lambda (rng)
         (cl-loop
          repeat (eglotx-prop--range rng 3 7)
          collect
          (pcase (eglotx-prop--next-int rng 5)
            (0 (list 'reg (format "id-%d" (eglotx-prop--next-int rng 3))
                     (eglotx-prop--pick rng '("**/*.el" "**/*.md"))))
            (1 (list 'unreg (format "id-%d" (eglotx-prop--next-int rng 3))
                     "workspace/didChangeWatchedFiles"))
            (2 (list 'unreg (format "id-%d" (eglotx-prop--next-int rng 3))
                     "textDocument/formatting"))
            (3 (list 'bad-method
                     (eglotx-prop--bool rng)
                     (eglotx-prop--pick rng '(nil t 123 "" ["bad"] (:k 1)))))
            (_ (list 'unreg "absent-id"
                     (eglotx-prop--pick
                      rng '("workspace/didChangeWatchedFiles"
                            "textDocument/formatting")))))))
       (lambda (ops) (eglotx-prop--shrink-list ops nil 1))
       (lambda (ops)
         (unwind-protect
             (cl-letf (((symbol-function 'eglot-register-capability) #'ignore)
                       ((symbol-function 'eglot-unregister-capability) #'ignore))
               (let ((model (make-hash-table :test #'equal))
                     (ok t))
                 (dolist (op ops)
                   (pcase op
                     (`(reg ,id ,pat)
                      (let ((existing (gethash id model)))
                        (if (or (null existing) (equal existing pat))
                            (progn
                              (eglotx-prop--register-watch server "alpha" id pat)
                              (puthash id pat model))
                          (let (errored)
                            (condition-case nil
                                (eglotx-prop--register-watch server "alpha" id pat)
                              (jsonrpc-error (setq errored t)))
                            (setq ok (and ok errored))))))
                     (`(unreg ,id ,method)
                      (let ((existing (gethash id model)))
                        (cond
                         ((null existing)
                          (eglotx-prop--unregister-watch server "alpha" id method))
                         ((equal method "workspace/didChangeWatchedFiles")
                          (eglotx-prop--unregister-watch server "alpha" id method)
                          (remhash id model))
                         (t
                          (let (errored)
                            (condition-case nil
                                (eglotx-prop--unregister-watch server "alpha" id method)
                              (jsonrpc-error (setq errored t)))
                            (setq ok (and ok errored)))))))
                     (`(bad-method ,reg-p ,bad-meth)
                      (let (errored)
                        (condition-case nil
                            (eglotx-test--request-client
                             server "alpha"
                             (if reg-p
                                 "client/registerCapability"
                               "client/unregisterCapability")
                             (if reg-p
                                 (list :registrations
                                       (vector (list :id "bad"
                                                     :method bad-meth
                                                     :registerOptions
                                                     '(:watchers [(:globPattern "*.el")]))))
                               (list :unregistrations
                                     (vector (list :id "bad" :method bad-meth)))))
                          (jsonrpc-error (setq errored t)))
                        (setq ok (and ok errored)))))
                   (setq ok (and ok
                                 (= (hash-table-count
                                     (eglotx--backend-registration-methods backend))
                                    (hash-table-count model)))))
                 ok))
           (cl-letf (((symbol-function 'eglot-unregister-capability) #'ignore))
             (eglotx-prop--clear-all-watches server))))
       "B10-dynamic-registration"))))

(ert-deftest eglotx-prop-b11-lowered-file-watcher-limit ()
  (eglotx-test--with-server
      (server (list (eglotx-test--spec "alpha")
                    (eglotx-test--spec "beta-full")))
    (eglotx-test--initialize server)
    (eglotx-prop--forall
     111 10
     (lambda (rng)
       (let* ((k (eglotx-prop--range rng 2 5))
              (new-limit (eglotx-prop--range rng 1 (1- k))))
         (list k new-limit)))
     (lambda (case)
       (pcase-let ((`(,k ,new-limit) case))
         (when (> k 2)
           (list (list (1- k) (min new-limit (- k 2)))))))
     (lambda (case)
       (pcase-let ((`(,k ,new-limit) case))
         (unwind-protect
             (cl-letf (((symbol-function 'eglot-register-capability) #'ignore)
                       ((symbol-function 'eglot-unregister-capability) #'ignore))
               (let ((eglotx-file-watcher-limit 64)
                     (ok t))
                 (dotimes (i k)
                   (eglotx-prop--register-watch
                    server (if (cl-evenp i) "alpha" "beta-full")
                    (format "w-%d" i) (format "**/*.p%d" i)))
                 (eglotx-test--wait-until
                  (lambda () (not (eglotx--watch-rebuild-queued-p server)))
                  1.0)
                 (let ((eglotx-file-watcher-limit new-limit))
                   (eglotx-prop--register-watch server "alpha" "w-0" "**/*.p0")
                   (eglotx-prop--unregister-watch server "alpha" "absent")
                   (let (over-errored)
                     (condition-case nil
                         (eglotx-prop--register-watch server "alpha" "extra" "**/*.extra")
                       (jsonrpc-error (setq over-errored t)))
                     (setq ok (and ok over-errored)))
                   (cl-loop for i from 0 below (1+ (- k new-limit))
                            do (eglotx-prop--unregister-watch
                                server (if (cl-evenp i) "alpha" "beta-full")
                                (format "w-%d" i)))
                   (eglotx-prop--register-watch server "alpha" "extra" "**/*.extra")
                   (let (cap-errored)
                     (condition-case nil
                         (eglotx-prop--register-watch server "alpha" "extra2" "**/*.extra2")
                       (jsonrpc-error (setq cap-errored t)))
                     (setq ok (and ok cap-errored))))
                 ok))
           (cl-letf (((symbol-function 'eglot-unregister-capability) #'ignore))
             (eglotx-prop--clear-all-watches server)))))
     "B11-lowered-watcher-limit")))

(defun eglotx-prop--make-range (sl sc el ec)
  (list :start (list :line sl :character sc)
        :end (list :line el :character ec)))

(defun eglotx-prop--gen-valid-symbol (rng depth)
  (let* ((sl (eglotx-prop--range rng 0 10))
         (sc (eglotx-prop--range rng 0 10))
         (el (+ sl (eglotx-prop--range rng 0 5)))
         (ec (if (= sl el)
                 (+ sc (eglotx-prop--range rng 0 5))
               (eglotx-prop--range rng 0 10)))
         (range (eglotx-prop--make-range sl sc el ec)))
    (if (and (= depth 0) (eglotx-prop--bool rng))
        (list :name "sym" :kind 12
              :location (list :uri "file:///eglotx-test/a.el" :range range))
      (let* ((sel-sl (if (= sl el) sl (eglotx-prop--range rng sl el)))
             (sel-sc (cond
                      ((and (= sel-sl sl) (= sel-sl el))
                       (eglotx-prop--range rng sc ec))
                      ((= sel-sl sl) (eglotx-prop--range rng sc 10))
                      ((= sel-sl el) (eglotx-prop--range rng 0 ec))
                      (t (eglotx-prop--range rng 0 10))))
             (sel-el (if (= sel-sl el) el (eglotx-prop--range rng sel-sl el)))
             (sel-ec (cond
                      ((and (= sel-sl sel-el) (= sel-el el))
                       (eglotx-prop--range rng sel-sc ec))
                      ((= sel-sl sel-el) sel-sc)
                      ((= sel-el el) (eglotx-prop--range rng 0 ec))
                      (t 0)))
             (sel (eglotx-prop--make-range sel-sl sel-sc sel-el sel-ec))
             (children (when (> depth 0)
                         (vconcat
                          (cl-loop repeat (eglotx-prop--range rng 0 2)
                                   collect (eglotx-prop--gen-valid-symbol
                                            rng (1- depth)))))))
        (append (list :name "sym" :kind 12 :range range :selectionRange sel)
                (when (and children (> (length children) 0))
                  (list :children children)))))))

(defun eglotx-prop--gen-symbol-defect (rng defect)
  (pcase defect
    ('reversed-range
     (let ((bad (if (eglotx-prop--bool rng)
                    (eglotx-prop--make-range 5 0 2 3)
                  (eglotx-prop--make-range 3 9 3 2))))
       (list :name "rev" :kind 12 :range bad :selectionRange bad)))
    ('negative-coord
     (let ((bad (if (eglotx-prop--bool rng)
                    (eglotx-prop--make-range -1 0 1 0)
                  (eglotx-prop--make-range 0 -2 1 0))))
       (list :name "neg" :kind 12 :range bad :selectionRange bad)))
    ('malformed-range
     (let ((bad (eglotx-prop--pick
                 rng '((:start (:line 0))
                       (:start (:line 0 :character 0))
                       (:start "bad" :end (:line 1 :character 0))
                       nil))))
       (list :name "mal" :kind 12 :range bad :selectionRange bad)))
    ('selection-outside
     (let* ((range (eglotx-prop--make-range 2 4 6 4))
            (sel (if (eglotx-prop--bool rng)
                     (eglotx-prop--make-range 2 0 3 0)
                   (eglotx-prop--make-range 5 0 6 8))))
       (list :name "out" :kind 12 :range range :selectionRange sel)))
    ('odd-location
     (let ((loc (eglotx-prop--pick
                 rng (list (list :uri "file:///a" :range)
                           (list :range)
                           (list :uri "file:///a" :range
                                 (eglotx-prop--make-range 0 0 1 0) :extra)))))
       (list :name "odd" :kind 12 :location loc)))
    (_ (eglotx-prop--gen-valid-symbol rng 1))))

(ert-deftest eglotx-prop-b12-document-symbol-validation ()
  (eglotx-prop--forall
   112 50
   (lambda (rng)
     (let* ((defect (eglotx-prop--pick
                     rng '(valid reversed-range negative-coord
                                 malformed-range selection-outside odd-location)))
            (prefix (cl-loop repeat (eglotx-prop--range rng 0 3)
                             collect (eglotx-prop--gen-valid-symbol rng 1)))
            (node (eglotx-prop--gen-symbol-defect rng defect))
            (nested-p (and (not (eq defect 'valid)) (eglotx-prop--bool rng)))
            (target (if nested-p
                        (list :name "parent" :kind 12
                              :range (eglotx-prop--make-range 0 0 10 0)
                              :selectionRange (eglotx-prop--make-range 0 0 10 0)
                              :children (vector node))
                      node)))
       (list defect (vconcat (append prefix (list target))))))
   (lambda (case)
     (pcase-let ((`(,defect ,payload) case))
       (when (> (length payload) 1)
         (list (list defect (vector (aref payload (1- (length payload)))))))))
   (lambda (case)
     (pcase-let* ((`(,defect ,payload) case)
                  (snapshot (copy-tree payload t)))
       (if (eq defect 'valid)
           (and (eq (eglotx--validate-document-symbols payload) payload)
                (equal payload snapshot))
         (let (errored)
           (condition-case nil
               (eglotx--validate-document-symbols payload)
             (eglotx-error (setq errored t)))
           (and errored (equal payload snapshot))))))
   "B12-document-symbol-validation"))

(ert-deftest eglotx-prop-b13-chunked-symbol-equivalence-and-stale-tokens ()
  (eglotx-test--with-server
      (server (list (list :name "s1" :command (eglotx-prop--symbol-command "s1"))
                    (list :name "s2" :command (eglotx-prop--symbol-command "s2"))))
    (let ((backend (car (eglotx--backends server))))
      (eglotx-prop--forall
       113 30
       (lambda (rng)
         (let* ((chunk-size (eglotx-prop--range rng 1 12))
                (defect (eglotx-prop--pick
                         rng '(valid valid reversed-range selection-outside odd-location)))
                (count (eglotx-prop--range rng 1 12))
                (items (cl-loop repeat count
                                collect (eglotx-prop--gen-valid-symbol rng 2)))
                (payload (if (eq defect 'valid)
                             (vconcat items)
                           (vconcat
                            (append items
                                    (list (eglotx-prop--gen-symbol-defect
                                           rng defect))))))
                (req-id (eglotx-prop--range rng 10 9999)))
           (list chunk-size payload req-id)))
       (lambda (case)
         (pcase-let ((`(,chunk-size ,payload ,req-id) case))
           (when (> (length payload) 1)
             (list (list chunk-size
                         (vector (aref payload (1- (length payload))))
                         req-id)))))
       (lambda (case)
         (pcase-let* ((`(,chunk-size ,payload ,req-id) case)
                      (eglotx-symbol-chunk-size chunk-size)
                      (sync-ok t)
                      (chunk-ok t))
           (condition-case nil
               (eglotx--validate-document-symbols payload)
             (eglotx-error (setq sync-ok nil)))
           (condition-case nil
               (let ((walker (eglotx--make-symbol-walker payload))
                     (steps 0))
                 (while (and (< steps 10000)
                             (not (eglotx--validate-symbol-chunk walker)))
                   (cl-incf steps))
                 (setq chunk-ok (< steps 10000)))
             (eglotx-error (setq chunk-ok nil)))
           (let* ((old-token (make-symbol "old"))
                  (cur-token (make-symbol "cur"))
                  (validations (make-hash-table :test #'eq))
                  (request (eglotx--request-create
                            :id req-id :method :textDocument/documentSymbol
                            :pending (make-hash-table :test #'eq)
                            :symbol-validations validations
                            :symbol-validation-token cur-token)))
             (puthash backend 'pending validations)
             (puthash req-id request (eglotx--requests server))
             (eglotx--validate-symbol-response server req-id backend old-token)
             (eglotx--finish-request-by-id server req-id old-token)
             (let ((stale-ignored
                    (and (eq request (gethash req-id (eglotx--requests server)))
                         (eq (gethash backend validations) 'pending)
                         (not (eglotx--request-completed request))
                         (null (eglotx--work-head server)))))
               (eglotx--cancel-request server req-id)
               (and (eq sync-ok chunk-ok) stale-ignored)))))
       "B13-chunked-symbol-and-stale-token"))))

(ert-deftest eglotx-prop-b14-work-queue-reentry-throw-and-terminal ()
  (eglotx-test--with-server
      (server (list (eglotx-test--spec "alpha")
                    (eglotx-test--spec "beta-full")))
    (eglotx-test--initialize server)
    (eglotx-prop--forall
     114 15
     (lambda (rng)
       (list (eglotx-prop--range rng 0 3)
             (eglotx-prop--range rng 1 3)
             (eglotx-prop--pick rng '(throw error normal))
             (eglotx-prop--bool rng)
             (eglotx-prop--pick rng '(stopping dead))))
     (lambda (case)
       (pcase-let ((`(,nb ,na ,esc ,reenter ,term) case))
         (when (> (+ nb na) 1)
           (list (list 0 1 esc reenter term)))))
     (lambda (case)
       (pcase-let ((`(,nb ,na ,esc ,reenter ,term) case)
                   (saved-state (eglotx--state server))
                   (log nil)
                   (reentered-ran nil))
         (unwind-protect
             (progn
               (setf (eglotx--work-timer server) 'paused)
               (dotimes (i nb)
                 (let ((idx i))
                   (eglotx--enqueue-work server (lambda () (push (list 'b idx) log)))))
               (eglotx--enqueue-work
                server
                (lambda ()
                  (when reenter
                    (eglotx--drain-work server)
                    (setq reentered-ran (not (eglotx--work-running-p server))))
                  (push 'mid log)
                  (pcase esc
                    ('throw (throw 'eglotx-prop-escape 'escaped))
                    ('error (error "Boom")))))
               (dotimes (i na)
                 (let ((idx i))
                   (eglotx--enqueue-work server (lambda () (push (list 'a idx) log)))))
               (setf (eglotx--work-timer server) nil)
               (cl-letf (((symbol-function 'display-warning) #'ignore))
                 (catch 'eglotx-prop-escape
                   (eglotx--drain-work server)))
               (let* ((running-cleared (not (eglotx--work-running-p server)))
                      (timer-after-throw
                       (if (eq esc 'throw)
                           (timerp (eglotx--work-timer server))
                         t)))
                 (unless (eglotx-test--wait-until
                          (lambda () (null (eglotx--work-head server))) 1.0)
                   (ert-fail "remaining work items did not drain"))
                 (let ((drained-order
                        (equal (nreverse log)
                               (append
                                (cl-loop for i from 0 below nb collect (list 'b i))
                                '(mid)
                                (cl-loop for i from 0 below na collect (list 'a i)))))
                       (timer-cleared (and (null (eglotx--work-timer server))
                                           (not (eglotx--work-running-p server)))))
                   (setf (eglotx--state server) term)
                   (eglotx--enqueue-work server (lambda () (push 'never log)))
                   (eglotx--enqueue-urgent-work server (lambda () (push 'never log)))
                   (eglotx--ensure-work-timer server)
                   (let ((terminal-ok (and (null (eglotx--work-head server))
                                           (null (eglotx--work-timer server)))))
                     (and running-cleared
                          (not reentered-ran)
                          timer-after-throw
                          drained-order
                          timer-cleared
                          terminal-ok)))))
           (when-let* ((timer (eglotx--work-timer server))
                       ((timerp timer)))
             (cancel-timer timer))
           (setf (eglotx--work-timer server) nil
                 (eglotx--work-head server) nil
                 (eglotx--work-tail server) nil
                 (eglotx--work-running-p server) nil
                 (eglotx--state server) saved-state))))
     "B14-work-queue")))

(ert-deftest eglotx-prop-b15-owned-processes-disable-adaptive-read-buffering ()
  (eglotx-prop--forall
   115 2
   (lambda (rng)
     (list (eglotx-prop--pick rng '(t nil 10))
           (eglotx-prop--range rng 2 3)))
   (lambda (case)
     (pcase-let ((`(,outer ,count) case))
       (when (> count 2)
         (list (list outer 2)))))
   (lambda (case)
     (pcase-let ((`(,outer ,count) case)
                 (orig-make-process (symbol-function 'make-process))
                 (observed nil)
                 (inside-ok nil))
       (let ((process-adaptive-read-buffering outer)
             (specs (cl-loop for i from 1 to count
                             collect (eglotx-test--spec (format "b15-%d" i)))))
         (cl-letf (((symbol-function 'make-process)
                    (lambda (&rest args)
                      (push process-adaptive-read-buffering observed)
                      (apply orig-make-process args))))
           (eglotx-test--with-server (server specs)
             (setq inside-ok
                   (and (equal process-adaptive-read-buffering outer)
                        (= (length observed) count)
                        (cl-every #'null observed)))))
         (and inside-ok (equal process-adaptive-read-buffering outer)))))
   "B15-adaptive-read-buffering"))

(ert-deftest eglotx-prop-b16-concurrent-shutdown-and-forced-exit ()
  (eglotx-prop--forall
   116 2
   (lambda (rng)
     (let* ((n (eglotx-prop--range rng 2 3))
            (modes (cl-loop repeat n
                            collect (eglotx-prop--pick rng '(hung fast)))))
       (unless (memq 'hung modes)
         (setf (car modes) 'hung))
       modes))
   (lambda (modes)
     (when (> (length modes) 2)
       (let ((trimmed (cdr modes)))
         (when (memq 'hung trimmed) (list trimmed)))))
   (lambda (modes)
     (let ((eglotx-shutdown-timeout 0.15)
           (specs (cl-loop for mode in modes
                           for i from 1
                           collect (eglotx-prop--exit-spec
                                    (format "b16-%d" i)
                                    (if (eq mode 'hung) nil 0.0))))
           warnings)
       (eglotx-test--with-server (server specs)
         (eglotx-test--initialize server)
         (jsonrpc-request server :shutdown nil :timeout 2)
         (jsonrpc-notify server :exit nil)
         (let ((started (float-time))
               (processes (eglotx-test--child-processes server)))
           (cl-letf (((symbol-function 'display-warning)
                      (lambda (_type message &rest _) (push message warnings))))
             (jsonrpc-shutdown server nil))
           (let ((elapsed (- (float-time) started))
                 (n-hung (cl-count 'hung modes))
                 (backends (eglotx--backends server)))
             (and (< elapsed 0.6)
                  (= (length warnings) n-hung)
                  (cl-every (lambda (proc) (not (process-live-p proc))) processes)
                  (cl-loop for mode in modes
                           for backend in backends
                           always (if (eq mode 'hung)
                                      (string-match-p
                                       "force terminating"
                                       (or (eglotx--backend-last-error backend) ""))
                                    (null (eglotx--backend-last-error backend))))))))))
   "B16-concurrent-shutdown"))

(ert-deftest eglotx-prop-b17-shutdown-clears-registration-methods ()
  (eglotx-prop--forall
   117 3
   (lambda (rng)
     (let* ((n (eglotx-prop--range rng 2 4))
            (counts (cl-loop repeat n
                             collect (eglotx-prop--range rng 1 3)))
            (cleanup (eglotx-prop--bool rng)))
       (list counts cleanup)))
   (lambda (case)
     (pcase-let ((`(,counts ,cleanup) case))
       (when (> (length counts) 2)
         (list (list (cdr counts) cleanup)))))
   (lambda (case)
     (pcase-let* ((`(,counts ,cleanup) case)
                  (specs (cl-loop for i from 1 to (length counts)
                                  collect (eglotx-test--spec (format "b17-%d" i)))))
       (eglotx-test--with-server (server specs)
         (eglotx-test--initialize server)
         (cl-letf (((symbol-function 'eglot-register-capability) #'ignore)
                   ((symbol-function 'eglot-unregister-capability) #'ignore))
           (dotimes (b (length counts))
             (let ((bname (format "b17-%d" (1+ b))))
               (dotimes (r (nth b counts))
                 (eglotx-prop--register-watch
                  server bname (format "id-%d-%d" b r) (format "**/*.t%d%d" b r)))))
           (let ((backends (eglotx--backends server)))
             (and (cl-loop for b in backends
                           for c in counts
                           always (= (hash-table-count
                                      (eglotx--backend-registration-methods b))
                                     c))
                  (progn
                    (jsonrpc-request server :shutdown nil :timeout 2)
                    (jsonrpc-notify server :exit nil)
                    (jsonrpc-shutdown server cleanup)
                    (and (cl-every
                          (lambda (b)
                            (= (hash-table-count
                                (eglotx--backend-registration-methods b))
                               0))
                          backends)
                         (not (eglotx--watch-registration-active-p server))
                         (null (eglotx--work-head server))
                         (null (eglotx--watch-rebuild-retry-timer server))))))))))
   "B17-shutdown-clears-registrations"))

(ert-deftest eglotx-prop-t1-makefile-test-load-order ()
  (let ((makefile (expand-file-name "Makefile" eglotx-test--root)))
    (with-temp-buffer
      (insert-file-contents makefile)
      (should (re-search-forward
               "^TEST_LOAD_FILES = \\$(filter test/eglotx-test\\.el,\\$(TEST_FILES))"
               nil t)))
    (eglotx-prop--forall
     118 15
     (lambda (rng)
       (let ((others (cl-loop for i from 1 to (eglotx-prop--range rng 1 6)
                              collect (format "test/extra-%d-test.el" i))))
         (eglotx-prop--shuffle rng (cons "test/eglotx-test.el" others))))
     (lambda (files)
       (when (> (length files) 2)
         (let ((without-first (delq (car files) (copy-sequence files))))
           (when (member "test/eglotx-test.el" without-first)
             (list without-first)))))
     (lambda (files)
       (let* ((default-directory eglotx-test--root)
              (cmd-out
               (with-output-to-string
                 (with-current-buffer standard-output
                   (call-process "make" nil t nil "-n"
                                 (concat "TEST_FILES="
                                         (mapconcat #'identity files " "))
                                 "test"))))
              (loads nil)
              (pos 0))
         (while (string-match "-l \\(test/[^ \n\t]+\\)" cmd-out pos)
           (push (match-string 1 cmd-out) loads)
           (setq pos (match-end 0)))
         (setq loads (nreverse loads))
         (and (equal (car loads) "test/eglotx-test.el")
              (= (length loads) (length files))
              (cl-every (lambda (f) (member f loads)) files))))
     "T1-makefile-test-load-order")))

(ert-deftest eglotx-prop-t2-biome-embedded-fixtures-enable-html-formatter ()
  (let ((fixtures '("astro_ts_tailwind_biome"
                    "svelte_ts_tailwind_biome"
                    "vue_ts_tailwind_biome")))
    (eglotx-prop--forall
     119 10
     (lambda (rng) (eglotx-prop--shuffle rng fixtures))
     (lambda (list) (when (> (length list) 1) (list (cdr list))))
     (lambda (subset)
       (cl-every
        (lambda (fixture)
          (let* ((path (expand-file-name
                        (format "test/projects/%s/biome.json" fixture)
                        eglotx-test--root))
                 (json-object-type 'hash-table)
                 (json-false :json-false)
                 (data (with-temp-buffer
                         (insert-file-contents path)
                         (json-read)))
                 (html (gethash "html" data))
                 (formatter (and (hash-table-p html)
                                 (gethash "formatter" html))))
            (and (hash-table-p html)
                 (eq (gethash "experimentalFullSupportEnabled" html) t)
                 (hash-table-p formatter)
                 (eq (gethash "enabled" formatter) t))))
        subset))
     "T2-biome-embedded-fixtures")))

(ert-deftest eglotx-prop-t3-nested-e2e-accepts-any-nonzero-exit ()
  (let ((e2e-file (expand-file-name "test/eglotx-nested-preset-e2e.el"
                                    eglotx-test--root)))
    (with-temp-buffer
      (insert-file-contents e2e-file)
      (should-not (re-search-forward
                   "(= 1 (call-process \"/bin/sh\".*command -v" nil t))
      (goto-char (point-min))
      (should (re-search-forward
               "(should-not[\n\t ]*(zerop (call-process \"/bin/sh\"" nil t)))
    (eglotx-prop--forall
     120 15
     (lambda (rng) (eglotx-prop--range rng 1 255))
     (lambda (code)
       (delq nil (list (when (> code 127) 127)
                       (when (> code 2) 2)
                       (when (> code 1) 1))))
     (lambda (code)
       (let ((actual (call-process "/bin/sh" nil nil nil "-c"
                                   (format "exit %d" code))))
         (and (= actual code)
              (not (zerop actual))
              (zerop (call-process "/bin/sh" nil nil nil "-c" "exit 0")))))
     "T3-nonzero-exit-code")))

(ert-deftest eglotx-prop-t4-deterministic-symbol-cancellation ()
  (cl-labels
      ((run-case (server action chunk-size payload-len)
         (let ((eglotx-symbol-chunk-size chunk-size)
               (worker (symbol-function 'eglotx--validate-symbol-response))
               (drain (symbol-function 'eglotx--drain-work))
               (finish (symbol-function 'eglotx--finish-ready-request))
               (turns 0)
               (chunks 0)
               request)
           (cl-letf (((symbol-function 'eglotx--drain-work)
                      (lambda (srv)
                        (unless (eglotx--work-running-p srv) (cl-incf turns))
                        (funcall drain srv)))
                     ((symbol-function 'eglotx--finish-ready-request)
                      (lambda (srv ready &optional urgent)
                        (when (and (eq action 'after-validation)
                                   (eq (eglotx--request-method ready)
                                       :textDocument/documentSymbol))
                          (setq request ready)
                          (should (eglotx--request-ready-p request))
                          (jsonrpc-notify srv :$/cancelRequest
                                          (list :id (eglotx--request-id request))))
                        (funcall finish srv ready urgent)))
                     ((symbol-function 'eglotx--validate-symbol-response)
                      (lambda (srv id backend token)
                        (let ((live (gethash id (eglotx--requests srv))))
                          (when live (cl-incf chunks))
                          (funcall worker srv id backend token)
                          (when (and (not (eq action 'after-validation))
                                     live (= chunks 1))
                            (setq request (gethash id (eglotx--requests srv)))
                            (let ((chunk-turn turns))
                              (eglotx--enqueue-urgent-work
                               srv
                               (lambda ()
                                 (should (> turns chunk-turn))
                                 (should (eq request (gethash id (eglotx--requests srv))))
                                 (should (gethash backend
                                                  (eglotx--request-symbol-validations request)))
                                 (pcase action
                                   ('cancel
                                    (jsonrpc-notify srv :$/cancelRequest (list :id id)))
                                   ('deadline
                                    (eglotx--request-deadline srv id))
                                   ('shutdown
                                    (let ((eglotx-shutdown-timeout 0.05))
                                      (cl-letf (((symbol-function 'display-warning) #'ignore))
                                        (jsonrpc-shutdown srv t)))))))))))))
             (let* ((sym (list :name "v" :kind 12
                               :range (eglotx-prop--make-range 0 0 1 0)
                               :selectionRange (eglotx-prop--make-range 0 0 1 0)))
                    (payload (make-vector payload-len sym))
                    (err
                     (condition-case e
                         (progn
                           (jsonrpc-request
                            server :textDocument/documentSymbol
                            (list :textDocument '(:uri "file:///eglotx-test/t4.el")
                                  :payload payload)
                            :timeout 3)
                           nil)
                       (jsonrpc-error e)))
                    (code (and err (alist-get 'jsonrpc-error-code (cddr err)))))
               (and err
                    (equal code (pcase action
                                  ((or 'cancel 'after-validation) -32800)
                                  ('deadline -32002)
                                  (_ -1)))
                    (eglotx-test--wait-until
                     (lambda () (null (eglotx--work-head server))) 1.0)
                    (if (eq action 'after-validation)
                        (and (>= chunks 2)
                             (eglotx--request-cancelled request)
                             (eglotx--request-completed request))
                      (= chunks 1))
                    (zerop (hash-table-count (eglotx--requests server)))
                    (null (eglotx--request-symbol-validations request))
                    (not (memq (eglotx--request-timer request) timer-list))))))))
    (eglotx-test--with-server
        (shared-server
         (list (list :name "good" :command (eglotx-prop--symbol-command "good"))
               (list :name "unused" :command (eglotx-prop--symbol-command "unused"))))
      (eglotx-test--initialize shared-server)
      (eglotx-prop--forall
       121 6
       (lambda (rng)
         (let* ((chunk-size (eglotx-prop--range rng 1 4))
                (payload-len (+ chunk-size (eglotx-prop--range rng 2 12)))
                (action (eglotx-prop--pick
                         rng '(cancel deadline after-validation
                                      cancel after-validation shutdown))))
           (list action chunk-size payload-len)))
       (lambda (case)
         (pcase-let ((`(,action ,chunk-size ,payload-len) case))
           (when (> payload-len (+ chunk-size 2))
             (list (list action chunk-size (+ chunk-size 2))))))
       (lambda (case)
         (pcase-let ((`(,action ,chunk-size ,payload-len) case))
           (if (eq action 'shutdown)
               (eglotx-test--with-server
                   (srv (list (list :name "good"
                                    :command (eglotx-prop--symbol-command "good"))
                              (list :name "unused"
                                    :command (eglotx-prop--symbol-command "unused"))))
                 (eglotx-test--initialize srv)
                 (run-case srv action chunk-size payload-len))
             (run-case shared-server action chunk-size payload-len))))
       "T4-deterministic-symbol-cancellation"))))

(provide 'eglotx-property-test)
