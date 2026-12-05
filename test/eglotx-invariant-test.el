;;; eglotx-invariant-test.el --- Algebraic invariant and regression tests  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 CHEN Xian-an

;; This file is not part of GNU Emacs.

;;; Commentary:

;; Deterministic property-based algebraic invariant tests (`eglotx-inv-prop-*')
;; and targeted regression tests (`eglotx-inv-reg-*') covering fixed
;; implicit-invariant violations across Eglotx core and presets.

;;; Code:

(require 'cl-lib)
(require 'ert)
(require 'seq)
(require 'eglotx)
(require 'eglotx-presets)
(require 'eglotx-test)

;;; Deterministic PRNG (seeds 201..210)

(defconst eglotx-inv--seeds '(201 202 203 204 205 206 207 208 209 210)
  "Deterministic PRNG seed sequence for invariant property tests.")

(defun eglotx-inv--make-rng (seed)
  "Return a deterministic Lehmer PRNG state initialized with SEED."
  (let ((norm (mod (abs seed) 2147483647)))
    (cons (if (zerop norm) 1 norm) nil)))

(defun eglotx-inv--rand-u31 (rng)
  "Advance RNG and return an integer in [1, 2147483646]."
  (let ((next (mod (* (car rng) 48271) 2147483647)))
    (setcar rng next)
    next))

(defun eglotx-inv--rand-nat (rng bound)
  "Return a deterministic integer in [0, BOUND) from RNG."
  (if (<= bound 1) 0
    (mod (eglotx-inv--rand-u31 rng) bound)))

(defun eglotx-inv--rand-choice (rng seq)
  "Return a deterministic element of vector or list SEQ from RNG."
  (let ((idx (eglotx-inv--rand-nat rng (length seq))))
    (if (vectorp seq) (aref seq idx) (nth idx seq))))

(defun eglotx-inv--shuffle (rng items)
  "Return a deterministic shuffled copy of list ITEMS using RNG."
  (let ((vec (vconcat items)))
    (cl-loop for i from (1- (length vec)) downto 1 do
             (let* ((j (eglotx-inv--rand-nat rng (1+ i)))
                    (tmp (aref vec i)))
               (aset vec i (aref vec j))
               (aset vec j tmp)))
    (append vec nil)))

;;; Mock server and directory helpers

(defun eglotx-inv--mock-specs (&rest names)
  "Return at least two in-process pipe-anchor backend specs for NAMES."
  (let ((resolved (if (>= (length names) 2)
                      names
                    (append names '("sibling")))))
    (mapcar (lambda (entry)
              (if (listp entry)
                  (append (list :process #'eglotx--make-anchor-process) entry)
                (list :name entry :process #'eglotx--make-anchor-process)))
            resolved)))

(defun eglotx-inv--make-mock-server (specs &optional dispatcher request-dispatcher)
  "Construct an in-process `eglotx-server' with pipe-anchor SPECS.
DISPATCHER and REQUEST-DISPATCHER handle facade notifications and child
requests."
  (make-instance 'eglotx-server
                 :name (eglotx-test--unique-name)
                 :notification-dispatcher (or dispatcher #'ignore)
                 :request-dispatcher (or request-dispatcher #'ignore)
                 :on-shutdown #'ignore
                 :backend-specs specs
                 :events-buffer-config '(:size 0 :format short)))

(defun eglotx-inv--stop-mock-server (server)
  "Stop mock SERVER immediately without suppressing jsonrpc's shutdown sentinel."
  (when (and server (object-of-class-p server 'eglotx-server))
    (let ((eglotx-shutdown-timeout 0)
          (procs (cons (ignore-errors (jsonrpc--process server))
                       (cl-loop for b in (eglotx--backends server)
                                for c = (eglotx--backend-connection b)
                                when c collect (ignore-errors (jsonrpc--process c))))))
      (unless (eq (eglotx--state server) 'dead)
        (ignore-errors (jsonrpc-shutdown server t)))
      (dolist (proc procs)
        (when (and (processp proc) (process-live-p proc))
          (set-process-sentinel proc #'ignore)
          (delete-process proc))))))

(cl-defmacro eglotx-inv--with-mock-server
    ((var specs &optional dispatcher request-dispatcher) &body body)
  "Bind VAR to an in-process mock server for SPECS while evaluating BODY."
  (declare (indent 1) (debug (sexp body)))
  `(let ((,var nil))
     (unwind-protect
         (progn
           (setq ,var (eglotx-inv--make-mock-server
                       ,specs ,dispatcher ,request-dispatcher))
           ,@body)
       (eglotx-inv--stop-mock-server ,var))))

(cl-defmacro eglotx-inv--with-temp-dir ((var) &body body)
  "Create a temporary directory bound to VAR and delete it after BODY."
  (declare (indent 1) (debug (sexp body)))
  `(let ((,var (file-name-as-directory
                (make-temp-file "eglotx-inv-test-" t))))
     (unwind-protect
         (progn ,@body)
       (delete-directory ,var t))))

(defun eglotx-inv--write-file (root relative contents)
  "Write CONTENTS to RELATIVE under ROOT and return its path."
  (let ((path (expand-file-name relative root)))
    (make-directory (file-name-directory path) t)
    (write-region contents nil path nil 'silent)
    path))

(defun eglotx-inv--project (root)
  "Return a transient project rooted at ROOT."
  (cons 'transient (file-name-as-directory root)))

;;; Reference UTF-16 content-change oracle for INV-S1

(defun eglotx-inv--ref-utf16-line-offset (line-str target-units)
  "Return character offset inside LINE-STR for UTF-16 TARGET-UNITS.
Signals `eglotx-error' when out of bounds or splitting a surrogate pair."
  (let ((len (length line-str))
        (idx 0)
        (units 0))
    (while (and (< idx len) (< units target-units))
      (let ((ch (aref line-str idx)))
        (setq units (+ units (if (> ch #xffff) 2 1)))
        (cl-incf idx)))
    (cond
     ((> units target-units)
      (signal 'eglotx-error '("Reference: splits UTF-16 surrogate pair")))
     ((< units target-units)
      (signal 'eglotx-error '("Reference: column beyond line end")))
     (t idx))))

(defun eglotx-inv--ref-pos-to-index (text pos)
  "Convert LSP UTF-16 position POS to absolute character index in TEXT."
  (let* ((line (plist-get pos :line))
         (col (plist-get pos :character))
         (lines (split-string text "\n"))
         (num-lines (length lines)))
    (unless (and (integerp line) (>= line 0)
                 (integerp col) (>= col 0))
      (signal 'eglotx-error '("Reference: invalid position")))
    (when (>= line num-lines)
      (signal 'eglotx-error '("Reference: line beyond document end")))
    (let ((offset 0))
      (dotimes (i line)
        (setq offset (+ offset (length (nth i lines)) 1)))
      (+ offset (eglotx-inv--ref-utf16-line-offset (nth line lines) col)))))

(defun eglotx-inv--ref-apply-changes (text changes)
  "Simple reference implementation applying LSP CHANGES to TEXT."
  (let ((doc text))
    (dolist (change (if (vectorp changes) (append changes nil) changes))
      (if-let* ((range (plist-get change :range)))
          (let* ((start (plist-get range :start))
                 (end (plist-get range :end))
                 (sl (plist-get start :line))
                 (sc (plist-get start :character))
                 (el (plist-get end :line))
                 (ec (plist-get end :character)))
            (when (or (not (integerp sl)) (< sl 0)
                      (not (integerp sc)) (< sc 0)
                      (not (integerp el)) (< el 0)
                      (not (integerp ec)) (< ec 0)
                      (< el sl)
                      (and (= el sl) (< ec sc)))
              (signal 'eglotx-error '("Reference: invalid or reversed range")))
            (let ((s-idx (eglotx-inv--ref-pos-to-index doc start))
                  (e-idx (eglotx-inv--ref-pos-to-index doc end))
                  (ins (or (plist-get change :text) "")))
              (setq doc (concat (substring doc 0 s-idx)
                                ins
                                (substring doc e-idx)))))
        (setq doc (or (plist-get change :text) ""))))
    doc))

(defun eglotx-inv--utf16-len (str)
  "Return number of UTF-16 code units in STR."
  (let ((units 0))
    (dotimes (i (length str))
      (setq units (+ units (if (> (aref str i) #xffff) 2 1))))
    units))

(defun eglotx-inv--valid-utf16-columns (line-str)
  "Return list of valid UTF-16 column boundaries along LINE-STR."
  (let ((cols (list 0))
        (units 0))
    (dotimes (i (length line-str))
      (setq units (+ units (if (> (aref line-str i) #xffff) 2 1)))
      (push units cols))
    (nreverse cols)))

;;; 8 Algebraic / Structural Property Tests (`eglotx-inv-prop-*`)

(ert-deftest eglotx-inv-prop-dg1-canonical-file-uri ()
  "INV-DG1: `eglotx--canonical-file-uri' is idempotent and normalizes percent/dot forms."
  (let ((schemes '("file:" "FILE:" "File:"))
        (hosts '("" "localhost" "LOCALHOST" "devbox" "DEVBOX"))
        (segments '("alpha" "beta%20two" "hello world" "café" "日本語" "😀"
                    "." ".." "%61%62" "%7e" "%7E" "x%2fy" "x%2Fy"
                    "a&b=c" "d@e" "sub%2Ets" "sub.ts"))
        (drive-prefixes '("" "/c:/" "/C:/" "/c%3a/" "/C%3A/")))
    (eglotx-inv--with-mock-server (server (eglotx-inv--mock-specs "a" "b"))
      (dolist (seed eglotx-inv--seeds)
        (let ((rng (eglotx-inv--make-rng seed)))
          (dotimes (_ 30)
            (let* ((scheme (eglotx-inv--rand-choice rng schemes))
                   (host (eglotx-inv--rand-choice rng hosts))
                   (drive (eglotx-inv--rand-choice rng drive-prefixes))
                   (count (1+ (eglotx-inv--rand-nat rng 5)))
                   (parts (cl-loop repeat count
                                   collect (eglotx-inv--rand-choice rng segments)))
                   (trailing (if (zerop (eglotx-inv--rand-nat rng 2)) "/" ""))
                   (path (if (string-empty-p drive)
                             (concat "/" (string-join parts "/") trailing)
                           (concat drive (string-join parts "/") trailing)))
                   (uri (concat scheme "//" host path))
                   (canon1 (eglotx--canonical-file-uri uri))
                   (canon2 (eglotx--canonical-file-uri canon1)))
              ;; Idempotence: f(f(u)) == f(u).
              (should (equal canon1 canon2))
              ;; Never emit lowercase hex digits in percent escapes.
              (should-not
               (let ((case-fold-search nil))
                 (string-match-p "%\\(?:[0-9a-f][a-f]\\|[a-f][0-9a-f]\\)"
                                 canon1)))
              ;; No residual dot segments in normalized non-UNC paths.
              (unless (string-prefix-p "file:////" canon1)
                (should-not (string-match-p "/\\.\\.?/" canon1)))
              ;; `eglotx--canonical-document-uri' agrees and caches identically.
              (should (equal (eglotx--canonical-document-uri server uri) canon1))
              (should (equal (eglotx--canonical-document-uri server canon1)
                             canon1)))))))))

(ert-deftest eglotx-inv-prop-s1-utf16-content-changes ()
  "INV-S1: `eglotx--apply-content-changes' matches UTF-16 oracle and rejects bad ranges."
  (let ((atoms '("a" "xy" " " "\n" "é" "中文" "日本語" "😀" "𝄞" "a😀b\nc𝄞")))
    (dolist (seed eglotx-inv--seeds)
      (let* ((rng (eglotx-inv--make-rng seed))
             (initial (apply #'concat
                             (cl-loop repeat (+ 3 (eglotx-inv--rand-nat rng 5))
                                      collect (eglotx-inv--rand-choice rng atoms))))
             (doc initial)
             (batch nil))
        (dotimes (step 8)
          (let* ((lines (split-string doc "\n"))
                 (num-lines (length lines))
                 (l1 (eglotx-inv--rand-nat rng num-lines))
                 (l2 (eglotx-inv--rand-nat rng num-lines))
                 (sl (min l1 l2))
                 (el (max l1 l2))
                 (sc-choices (eglotx-inv--valid-utf16-columns (nth sl lines)))
                 (ec-choices (eglotx-inv--valid-utf16-columns (nth el lines)))
                 (c1 (eglotx-inv--rand-choice rng sc-choices))
                 (c2 (eglotx-inv--rand-choice rng ec-choices))
                 (sc (if (= sl el) (min c1 c2) c1))
                 (ec (if (= sl el) (max c1 c2) c2))
                 (ins (pcase (eglotx-inv--rand-nat rng 4)
                        (0 "") ; pure delete
                        (1 (eglotx-inv--rand-choice rng atoms))
                        (2 (concat (eglotx-inv--rand-choice rng atoms)
                                   "\n"
                                   (eglotx-inv--rand-choice rng atoms)))
                        (_ "😀中x")))
                 (change (if (= (mod step 7) 6)
                             ;; Occasional full-document sync.
                             (list :text (concat "reset\n" ins))
                           (list :range (list :start (list :line sl :character sc)
                                              :end (list :line el :character ec))
                                 :text ins)))
                 (expected (eglotx-inv--ref-apply-changes doc (list change)))
                 (actual (eglotx--apply-content-changes doc (vector change))))
            (should (equal actual expected))
            (push change batch)
            (setq doc actual)))
        ;; Verify batched multi-step application matches sequential oracle.
        (let ((ordered (nreverse batch)))
          (should (equal (eglotx--apply-content-changes initial (vconcat ordered))
                         (eglotx-inv--ref-apply-changes initial ordered)))
          ;; Check negative & reversed range rejections on the final document.
          (let ((lines (split-string doc "\n")))
            (when (> (length lines) 1)
              (should-error
               (eglotx--apply-content-changes
                doc
                (vector (list :range '(:start (:line 1 :character 0)
                                       :end (:line 0 :character 0))
                              :text "x")))
               :type 'eglotx-error))
            (when (> (eglotx-inv--utf16-len (car lines)) 0)
              (should-error
               (eglotx--apply-content-changes
                doc
                (vector (list :range '(:start (:line 0 :character 1)
                                       :end (:line 0 :character 0))
                              :text "x")))
               :type 'eglotx-error))
            (should-error
             (eglotx--apply-content-changes
              doc
              (vector (list :range '(:start (:line -1 :character 0)
                                     :end (:line 0 :character 0))
                            :text "x")))
             :type 'eglotx-error)))))))

(ert-deftest eglotx-inv-prop-d1-backend-priority-order-strict-weak ()
  "INV-D1: backend priority/order comparator is a strict weak order."
  (let ((cmp (lambda (left right)
               (let ((lp (eglotx--backend-priority left))
                     (rp (eglotx--backend-priority right)))
                 (if (= lp rp)
                     (< (eglotx--backend-order left)
                        (eglotx--backend-order right))
                   (> lp rp)))))
        (priorities '(-100 -1 0 0.5 10 100 100.0 120)))
    (dolist (seed eglotx-inv--seeds)
      (let* ((rng (eglotx-inv--make-rng seed))
             (specs
              (cl-loop for i from 0 below 10
                       collect (list :name (format "b-%d" i)
                                     :command (list (format "cmd-%d" i))
                                     :priority (eglotx-inv--rand-choice
                                                rng priorities))))
             (sorted (eglotx--normalize-backends specs default-directory)))
        ;; Check irreflexivity, asymmetry, and transitivity across all triples.
        (dolist (a sorted)
          (should-not (funcall cmp a a))
          (dolist (b sorted)
            (when (funcall cmp a b)
              (should-not (funcall cmp b a)))
            (dolist (c sorted)
              (when (and (funcall cmp a b) (funcall cmp b c))
                (should (funcall cmp a c))))))
        ;; Sorted output is already ordered strictly by cmp.
        (cl-loop for tail on sorted while (cdr tail) do
                 (should (funcall cmp (car tail) (cadr tail))))))))

(ert-deftest eglotx-inv-prop-w3-file-watcher-less-p-total-order ()
  "INV-W3: `eglotx--file-watcher-less-p' is a strict total order on distinct watchers."
  (let ((bases '(nil "file:///a" "file:///a/sub" "file:///b"))
        (patterns '("*.el" "*.ts" "**/*.json" "src/*.js"))
        (kinds '(1 2 4 7)))
    (dolist (seed eglotx-inv--seeds)
      (let* ((rng (eglotx-inv--make-rng seed))
             (items nil)
             (seen (make-hash-table :test #'equal)))
        (dotimes (_ 16)
          (let* ((base (eglotx-inv--rand-choice rng bases))
                 (pat (eglotx-inv--rand-choice rng patterns))
                 (kind (eglotx-inv--rand-choice rng kinds))
                 (key (list base pat kind)))
            (unless (gethash key seen)
              (puthash key t seen)
              (push (list :globPattern (if base
                                           (list :baseUri base :pattern pat)
                                         pat)
                          :kind kind)
                    items))))
        ;; Check irreflexivity, asymmetry, transitivity, and trichotomy.
        (dolist (a items)
          (should-not (eglotx--file-watcher-less-p a a))
          (dolist (b items)
            (let ((ab (eglotx--file-watcher-less-p a b))
                  (ba (eglotx--file-watcher-less-p b a)))
              (should-not (and ab ba))
              (unless (equal a b)
                (should (or ab ba))))
            (dolist (c items)
              (when (and (eglotx--file-watcher-less-p a b)
                         (eglotx--file-watcher-less-p b c))
                (should (eglotx--file-watcher-less-p a c))))))
        ;; Sorting two independent shuffles gives identical order.
        (let ((s1 (sort (eglotx-inv--shuffle rng items)
                        #'eglotx--file-watcher-less-p))
              (s2 (sort (eglotx-inv--shuffle rng items)
                        #'eglotx--file-watcher-less-p)))
          (should (equal s1 s2)))))))

(ert-deftest eglotx-inv-prop-p4-go-rank-and-biome-order ()
  "INV-P4 & INV-B21: Go config rank is a strict total order; Biome order is deterministic."
  (let ((go-names '(".golangci.yml" ".golangci.yaml" ".golangci.toml"
                    ".golangci.json" "golangci.yml" "golangci.yaml"
                    ".golangci.custom.yaml" "golangci.custom.toml"
                    "project.golangci.json"))
        (biome-names '("biome.json" "biome.jsonc" ".biome.json" ".biome.jsonc")))
    (dolist (seed eglotx-inv--seeds)
      (let* ((rng (eglotx-inv--make-rng seed))
             (shuffled-go (eglotx-inv--shuffle rng go-names)))
        ;; Strict total order on Go config names.
        (dolist (a shuffled-go)
          (should-not (eglotx-presets-go--config-name-less-p a a))
          (dolist (b shuffled-go)
            (let ((ab (eglotx-presets-go--config-name-less-p a b))
                  (ba (eglotx-presets-go--config-name-less-p b a)))
              (should-not (and ab ba))
              (unless (equal a b)
                (should (or ab ba))))
            (dolist (c shuffled-go)
              (when (and (eglotx-presets-go--config-name-less-p a b)
                         (eglotx-presets-go--config-name-less-p b c))
                (should (eglotx-presets-go--config-name-less-p a c))))))
        ;; Verify rank precedence: .golangci.* (0) < golangci.* (1) < custom (2).
        (should (eglotx-presets-go--config-name-less-p
                 ".golangci.yml" "golangci.yml"))
        (should (eglotx-presets-go--config-name-less-p
                 "golangci.yml" ".golangci.custom.yaml"))
        ;; Biome selection invariant to directory listing permutation.
        (eglotx-inv--with-temp-dir (root)
          (dolist (name biome-names)
            (eglotx-inv--write-file root name "{}"))
          (let* ((perm (eglotx-inv--shuffle rng '("biome.json" "biome.jsonc")))
                 (context (eglotx-presets--context-create
                           :root root :directories (list root))))
            (cl-letf (((symbol-function 'directory-files)
                       (lambda (&rest _args) (copy-sequence perm))))
              (should (equal (eglotx-presets--biome-config-path context)
                             (expand-file-name "biome.json" root))))))))))

(ert-deftest eglotx-inv-prop-p10-fenced-markdown ()
  "INV-P10: `eglotx--fenced-markdown' never closes its fence prematurely."
  (let ((chunks '("a" "`" "``" "```" "````" "``````" "\n" "code()" "x\ny"))
        (langs '(nil "" "python" "c++" "ts-x_1.0"
                     "bad lang" "evil`backtick" "bad\nline")))
    (dolist (seed eglotx-inv--seeds)
      (let ((rng (eglotx-inv--make-rng seed)))
        (dotimes (_ 25)
          (let* ((text (apply #'concat
                              (cl-loop repeat (+ 2 (eglotx-inv--rand-nat rng 8))
                                       collect (eglotx-inv--rand-choice rng chunks))))
                 (lang (eglotx-inv--rand-choice rng langs))
                 (out (eglotx--fenced-markdown text lang))
                 (lines (split-string out "\n"))
                 (open-line (car lines))
                 (close-line (car (last lines))))
            (should (string-match "\\`\\(`+\\)\\(.*\\)\\'" open-line))
            (let* ((fence (match-string 1 open-line))
                   (info (match-string 2 open-line))
                   (fence-len (length fence))
                   (expected-body (if (string-suffix-p "\n" text)
                                      text
                                    (concat text "\n")))
                   (body (substring out
                                    (1+ (length open-line))
                                    (- (length out) fence-len))))
              (should (>= fence-len 3))
              (should (equal close-line fence))
              ;; Safe info string: never spaces, backticks, or newlines.
              (should-not (string-match-p "[`\n\r \t]" info))
              (if (and (stringp lang)
                       (string-match-p "\\`[[:alnum:]_+.-]+\\'" lang))
                  (should (equal info lang))
                (should (equal info "")))
              ;; Body round-trips losslessly.
              (should (equal body expected-body))
              ;; No backtick run in body has length >= fence-len.
              (let ((max-run 0) (run 0))
                (dotimes (i (length body))
                  (if (= (aref body i) ?`)
                      (setq run (1+ run)
                            max-run (max max-run run))
                    (setq run 0)))
                (should (< max-run fence-len))))))))))

(ert-deftest eglotx-inv-prop-m3-owner-cache-and-ledger-bijection ()
  "INV-M3: owner-cache and ledger maintain exact bijection and capacity invariants."
  (cl-labels
      ((check-cache-bijection
        (cache)
        (let* ((nodes (eglotx--dll-nodes cache))
               (count (eglotx--owner-cache-count cache))
               (limit (eglotx--owner-cache-limit cache))
               (seen (make-hash-table :test #'equal))
               (head (eglotx--dll-head cache))
               (tail (eglotx--dll-tail cache))
               (walk 0)
               (prev nil)
               (cur head))
          (should (= count (hash-table-count nodes)))
          (when limit (should (<= count limit)))
          (while cur
            (let ((tok (eglotx--owner-cache-node-token cur)))
              (should (eq (eglotx--dll-node-previous cur) prev))
              (should-not (gethash tok seen))
              (should (eq (gethash tok nodes) cur))
              (puthash tok t seen)
              (cl-incf walk)
              (setq prev cur
                    cur (eglotx--dll-node-next cur))))
          (should (eq prev tail))
          (should (= walk count))))
       (check-ledger-bijection
        (ledger)
        (let* ((nodes (eglotx--dll-nodes ledger))
               (count (eglotx--ledger-count ledger))
               (seen (make-hash-table :test #'equal))
               (head (eglotx--dll-head ledger))
               (tail (eglotx--dll-tail ledger))
               (walk 0)
               (prev nil)
               (cur head))
          (should (= count (hash-table-count nodes)))
          (while cur
            (let ((k (eglotx--ledger-node-key cur)))
              (should (eq (eglotx--dll-node-previous cur) prev))
              (should-not (gethash k seen))
              (should (eq (gethash k nodes) cur))
              (puthash k t seen)
              (cl-incf walk)
              (setq prev cur
                    cur (eglotx--dll-node-next cur))))
          (should (eq prev tail))
          (should (= walk count)))))
    (eglotx-inv--with-mock-server (server (eglotx-inv--mock-specs "a" "b"))
      (let* ((backend (car (eglotx--backends server)))
             (cap 5)
             (cache (eglotx--owner-cache-create
                     :limit cap :nodes (make-hash-table :test #'equal)))
             (ledger (eglotx--make-ledger))
             (tokens '("t0" "t1" "t2" "t3" "t4" "t5" "t6" "t7")))
        (dolist (seed eglotx-inv--seeds)
          (let ((rng (eglotx-inv--make-rng seed)))
            (eglotx--owner-cache-clear cache)
            (eglotx--ledger-clear ledger)
            (clrhash (eglotx--owners server))
            (dotimes (_ 50)
              (let ((tok (eglotx-inv--rand-choice rng tokens))
                    (op (eglotx-inv--rand-nat rng 10)))
                (cond
                 ((< op 5) ; insert / update
                  (let ((owner (eglotx--owner-create
                                :backend backend :kind 'completion
                                :container cache)))
                    (puthash tok owner (eglotx--owners server))
                    (eglotx--owner-cache-insert server cache tok))
                  (eglotx--ledger-add ledger tok))
                 ((< op 8) ; remove
                  (eglotx--owner-cache-remove cache tok)
                  (remhash tok (eglotx--owners server))
                  (eglotx--ledger-remove ledger tok))
                 ((= op 8) ; peek/verify
                  (when (> (eglotx--ledger-count ledger) 0)
                    (should (gethash (eglotx--ledger-peek ledger)
                                     (eglotx--dll-nodes ledger)))))
                 (t ; clear
                  (eglotx--owner-cache-clear cache)
                  (clrhash (eglotx--owners server))
                  (eglotx--ledger-clear ledger)))
                (check-cache-bijection cache)
                (check-ledger-bijection ledger)))))))))

(ert-deftest eglotx-inv-prop-m1-cow-json-non-mutation ()
  "INV-M1: copy-on-write JSON transformers never mutate caller inputs."
  (eglotx-inv--with-mock-server (server (eglotx-inv--mock-specs
                                         '(:name "alpha"
                                           :only ("textDocument/hover"
                                                  "textDocument/completion"
                                                  "textDocument/diagnostic"
                                                  "workspace/executeCommand")
                                           :languages ("typescript"))
                                         "beta"))
    (let ((backend (car (eglotx--backends server))))
      (dolist (seed eglotx-inv--seeds)
        (let* ((rng (eglotx-inv--make-rng seed))
               (cap-val (list :id "static-1"
                              :resolveProvider t
                              :documentSelector [(:language "typescript" :scheme "file")
                                                 (:language "javascript")]
                              :workspaceFolders (list :supported t
                                                      :changeNotifications t)
                              :full (list :delta t)))
               (cap-snap (copy-tree cap-val))
               (diags (vector
                       (list :range '(:start (:line 0 :character 0)
                                      :end (:line 0 :character 2))
                             :message (format "err-%d" seed)
                             :source "tsc"
                             :data (list :id seed :nested '(:k "v")))
                       (list :range '(:start (:line 1 :character 0)
                                      :end (:line 1 :character 1))
                             :message "no-data")))
               (diags-snap (copy-tree diags))
               (comp-list (list :isIncomplete t
                                :itemDefaults (list :data (list :def seed)
                                                    :editRange '(:start (:line 0 :character 0)
                                                                 :end (:line 0 :character 1)))
                                :items (vector
                                        (list :label "item1")
                                        (list :label "item2"
                                              :data (list :raw seed)
                                              :command (list :title "run"
                                                             :command "do.it")))))
               (outcomes (list (cons backend comp-list)))
               (outcomes-snap (copy-tree outcomes))
               (req (eglotx--request-create
                     :id seed
                     :method :textDocument/completion
                     :params '(:textDocument (:uri "file:///app.ts"))
                     :document-uri "file:///app.ts"))
               (plist (list :a (list :nested seed)
                            :b (eglotx-inv--rand-nat rng 100)
                            :c "keep"))
               (plist-snap (copy-tree plist))
               (cmd-obj (list :title "Fix"
                              :command "fix.cmd"
                              :label (vector (list :command "inner.cmd")))))
          (let ((cmd-snap (copy-tree cmd-obj)))
            (ignore (eglotx--sanitize-capability-value
                     backend :completionProvider cap-val))
            (ignore (eglotx--sanitize-capability-value
                     backend :semanticTokensProvider cap-val))
            (should (equal cap-val cap-snap))

            (ignore (eglotx--tag-diagnostics server backend diags "file:///app.ts"))
            (should (equal diags diags-snap))

            (ignore (eglotx--merge-completions server req outcomes))
            (should (equal outcomes outcomes-snap))

            (ignore (eglotx--plist-delete plist :b))
            (ignore (eglotx--plist-delete plist :missing))
            (should (equal plist plist-snap))

            (let ((tagged (eglotx--transform-command-object
                           server backend cmd-obj "file:///app.ts" t)))
              (should (equal cmd-obj cmd-snap))
              (let ((tagged-snap (copy-tree tagged)))
                (ignore (eglotx--transform-command-object
                         server backend tagged "file:///app.ts" nil))
                (should (equal tagged tagged-snap))))))))))

;;; Targeted Regression Tests (`eglotx-inv-reg-*`)

(ert-deftest eglotx-inv-reg-b1-sync-request-capture-scoped ()
  "INV-B1: sync capture only records matching SERVER and clears immediately."
  (eglotx-inv--with-mock-server (server-a (eglotx-inv--mock-specs "a1" "a2"))
    (eglotx-inv--with-mock-server (server-b (eglotx-inv--mock-specs "b1" "b2"))
      (let ((eglotx--capturing-sync-request server-a)
            (eglotx--captured-sync-request-id nil))
        ;; Unrelated sibling server must not be captured or clear capture flag.
        (jsonrpc-connection-send server-b :id 11 :method 'shutdown :params nil)
        (should-not eglotx--captured-sync-request-id)
        (should (eq eglotx--capturing-sync-request server-a))
        ;; Matching server captures ID and immediately clears capture flag.
        (jsonrpc-connection-send server-a :id 22 :method 'shutdown :params nil)
        (should (eql eglotx--captured-sync-request-id 22))
        (should-not eglotx--capturing-sync-request)
        ;; Subsequent async request on matching server is never captured.
        (jsonrpc-connection-send server-a :id 33 :method 'shutdown :params nil)
        (should (eql eglotx--captured-sync-request-id 22))))))

(ert-deftest eglotx-inv-reg-b2-text-document-sync-not-gated-by-cohort ()
  "INV-B2: `:textDocumentSync' is not gated by document-language cohort coverage."
  (eglotx-inv--with-mock-server
      (server (eglotx-inv--mock-specs
               '(:name "ts-only" :languages ("typescript"))
               '(:name "other" :languages ("typescript"))))
    (cl-letf (((symbol-function 'eglot--languages)
               (lambda (_s)
                 '((typescript-mode . "typescript")
                   (tsx-ts-mode . "typescriptreact")))))
      (setf (eglotx--language-cohort server) nil)
      (dolist (backend (eglotx--backends server))
        (setf (eglotx--backend-state backend) 'running
              (eglotx--backend-text-sync backend) 2
              (eglotx--backend-capabilities backend)
              (list :textDocumentSync 2 :hoverProvider t)))
      ;; Partial cohort coverage suppresses `:hoverProvider' ...
      (should-not (eglotx--capability-pairs
                   server (eglotx--backends server) :hoverProvider))
      ;; ... but `:textDocumentSync' is never gated by cohort coverage.
      (should (eglotx--capability-pairs
               server (eglotx--backends server) :textDocumentSync))
      (let ((combined (eglotx--combine-capabilities
                       server (eglotx--backends server))))
        (should (plist-member combined :textDocumentSync))
        (should-not (plist-member combined :hoverProvider))))))

(ert-deftest eglotx-inv-reg-b3-did-close-uri-normalization ()
  "INV-B3: `didClose' cleans document state across equivalent URI spellings."
  (eglotx-inv--with-mock-server (server (eglotx-inv--mock-specs "a" "b"))
    (dolist (backend (eglotx--backends server))
      (setf (eglotx--backend-state backend) 'running
            (eglotx--backend-text-sync backend) 2))
    (let ((open-uri "FILE://LOCALHOST/project/./src/../main%2Ets")
          (close-uri "file:///project/main.ts"))
      (eglotx--did-open
       server :textDocument/didOpen
       (list :textDocument (list :uri open-uri
                                 :languageId "typescript"
                                 :version 1
                                 :text "const x = 1;\n")))
      (should (eglotx--document-for-uri server open-uri))
      (should (eglotx--document-for-uri server close-uri))
      (eglotx--did-close
       server :textDocument/didClose
       (list :textDocument (list :uri close-uri)))
      (should-not (eglotx--document-for-uri server open-uri))
      (should-not (eglotx--document-for-uri server close-uri))
      (should (zerop (hash-table-count (eglotx--documents server))))
      (should (zerop (hash-table-count (eglotx--document-identities server)))))))

(ert-deftest eglotx-inv-reg-b4-diagnostic-watermark-monotonicity ()
  "INV-B4: diagnostic version watermarks stay monotonic across updates and clears."
  (eglotx-inv--with-mock-server (server (eglotx-inv--mock-specs "a" "b"))
    (let* ((backend (car (eglotx--backends server)))
           (uri "file:///unopened.ts")
           (key (eglotx--diagnostic-token-key backend uri))
           (diag1 (vector '(:range (:start (:line 0 :character 0)
                                    :end (:line 0 :character 1))
                            :message "v5")))
           (diag-old (vector '(:range (:start (:line 0 :character 0)
                                       :end (:line 0 :character 1))
                               :message "v3-stale"))))
      (setf (eglotx--backend-state backend) 'running)
      ;; Publish version 5.
      (eglotx--publish-diagnostics
       server backend (list :uri uri :version 5 :diagnostics diag1))
      (should (= (hash-table-count (eglotx--diagnostic-snapshots server)) 1))
      (should (eql (gethash key (eglotx--diagnostic-version-watermarks server)) 5))
      ;; Stale version 3 is ignored and watermark remains 5.
      (eglotx--publish-diagnostics
       server backend (list :uri uri :version 3 :diagnostics diag-old))
      (should (eql (gethash key (eglotx--diagnostic-version-watermarks server)) 5))
      (should (equal (plist-get (aref (gethash key (eglotx--diagnostic-snapshots server)) 0)
                                :message)
                     "v5"))
      ;; Clear at version 6 removes snapshot while preserving watermark 6.
      (eglotx--publish-diagnostics
       server backend (list :uri uri :version 6 :diagnostics []))
      (should-not (gethash key (eglotx--diagnostic-snapshots server)))
      (should (eql (gethash key (eglotx--diagnostic-version-watermarks server)) 6))
      ;; Older publication at version 5 cannot resurrect cleared diagnostics.
      (eglotx--publish-diagnostics
       server backend (list :uri uri :version 5 :diagnostics diag1))
      (should-not (gethash key (eglotx--diagnostic-snapshots server)))
      (should (eql (gethash key (eglotx--diagnostic-version-watermarks server)) 6)))))

(ert-deftest eglotx-inv-reg-b5-backend-request-and-cancel-isolation ()
  "INV-B5: cross-backend requests and cancellations remain isolated per backend."
  (eglotx-inv--with-mock-server
      (server (eglotx-inv--mock-specs
               '(:name "alpha")
               '(:name "beta" :only ("textDocument/hover"))))
    (let ((alpha (nth 0 (eglotx--backends server)))
          (beta (nth 1 (eglotx--backends server)))
          (errors nil))
      (setf (eglotx--backend-state alpha) 'running
            (eglotx--backend-state beta) 'running)
      ;; Self-request rejected cleanly with -32097.
      (should-not
       (eglotx-backend-request
        server alpha "alpha" :textDocument/hover nil
        #'ignore (lambda (err) (push err errors))))
      ;; Disallowed method on target rejected cleanly with -32601.
      (should-not
       (eglotx-backend-request
        server alpha "beta" :workspace/executeCommand nil
        #'ignore (lambda (err) (push err errors))))
      ;; Unavailable/stopped target rejected with -32097.
      (setf (eglotx--backend-state beta) 'stopped)
      (should-not
       (eglotx-backend-request
        server alpha "beta" :textDocument/hover nil
        #'ignore (lambda (err) (push err errors))))
      (setf (eglotx--backend-state beta) 'running)
      ;; Exhausted in-flight limit rejected with -32098.
      (let ((eglotx-cross-backend-request-limit 0))
        (should-not
         (eglotx-backend-request
          server alpha "beta" :textDocument/hover nil
          #'ignore (lambda (err) (push err errors)))))
      (eglotx--drain-work server)
      (should (equal (mapcar (lambda (e) (plist-get e :code)) (nreverse errors))
                     '(-32097 -32601 -32097 -32098)))
      ;; Direct-request retirement only cancels requests owned by stopped backend.
      (let* ((gamma (eglotx--backend-create :id "gamma#99" :name "gamma" :state 'running))
             (r1 (eglotx--direct-request-create
                  :token 1001 :source alpha :target beta
                  :success-function #'ignore :error-function #'ignore))
             (r2 (eglotx--direct-request-create
                  :token 1002 :source gamma :target beta
                  :success-function #'ignore :error-function #'ignore)))
        (puthash 1001 r1 (eglotx--direct-requests server))
        (puthash 1002 r2 (eglotx--direct-requests server))
        (eglotx--backend-stopped-direct-requests server alpha)
        (should-not (gethash 1001 (eglotx--direct-requests server)))
        (should (eq (gethash 1002 (eglotx--direct-requests server)) r2))))))

(ert-deftest eglotx-inv-reg-b6-semantic-tokens-no-unsupported-delta-pin ()
  "INV-B6: semantic full owner without delta never pins delta on a sibling."
  (eglotx-inv--with-mock-server
      (server (eglotx-inv--mock-specs "alpha" "beta"))
    (let ((alpha (nth 0 (eglotx--backends server)))
          (beta (nth 1 (eglotx--backends server))))
      (setf (eglotx--backend-state alpha) 'running
            (eglotx--backend-state beta) 'running
            (eglotx--backend-capabilities alpha)
            (list :semanticTokensProvider
                  (list :legend '(:tokenTypes ["variable"] :tokenModifiers [])
                        :full t
                        :range t))
            (eglotx--backend-capabilities beta)
            (list :semanticTokensProvider
                  (list :legend '(:tokenTypes ["function"] :tokenModifiers [])
                        :full (list :delta t)
                        :range t)))
      (eglotx--combine-capabilities server (list alpha beta))
      (let ((table (eglotx--singleton-providers server)))
        (should (eq (gethash :textDocument/semanticTokens/full table) alpha))
        (should (eq (gethash :textDocument/semanticTokens/range table) alpha))
        (should-not (gethash :textDocument/semanticTokens/full/delta table)))
      (should
       (equal (eglotx--select-request-targets
               server :textDocument/semanticTokens/full
               '(:textDocument (:uri "file:///a.ts"))
               (eglotx--policy :textDocument/semanticTokens/full))
              (list alpha)))
      ;; Delta must NOT route to beta when alpha owns full without delta.
      (should-not
       (eglotx--select-request-targets
        server :textDocument/semanticTokens/full/delta
        '(:textDocument (:uri "file:///a.ts"))
        (eglotx--policy :textDocument/semanticTokens/full/delta))))))

(ert-deftest eglotx-inv-reg-b7-signature-help-retrigger-characters ()
  "INV-B7: `signatureHelpProvider' retrigger characters match only on retrigger."
  (eglotx-inv--with-mock-server (server (eglotx-inv--mock-specs "sig" "other"))
    (let ((sig (nth 0 (eglotx--backends server))))
      (setf (eglotx--backend-state sig) 'running
            (eglotx--backend-capabilities sig)
            (list :signatureHelpProvider
                  (list :triggerCharacters ["("]
                        :retriggerCharacters [","])
                  :completionProvider
                  (list :triggerCharacters ["."]
                        :retriggerCharacters [":"])))
      (let ((sig-policy (eglotx--policy :textDocument/signatureHelp))
            (comp-policy (eglotx--policy :textDocument/completion)))
        ;; Trigger character "(" matches without retrigger.
        (should
         (equal (eglotx--select-request-targets
                 server :textDocument/signatureHelp
                 '(:context (:triggerKind 2 :triggerCharacter "("))
                 sig-policy)
                (list sig)))
        ;; Retrigger character "," requires `:isRetrigger t'.
        (should-not
         (eglotx--select-request-targets
          server :textDocument/signatureHelp
          '(:context (:triggerKind 2 :triggerCharacter "," :isRetrigger :json-false))
          sig-policy))
        (should
         (equal (eglotx--select-request-targets
                 server :textDocument/signatureHelp
                 '(:context (:triggerKind 2 :triggerCharacter "," :isRetrigger t))
                 sig-policy)
                (list sig)))
        ;; Completion does not consult `:retriggerCharacters'.
        (should-not
         (eglotx--select-request-targets
          server :textDocument/completion
          '(:context (:triggerKind 2 :triggerCharacter ":" :isRetrigger t))
          comp-policy))))))

(ert-deftest eglotx-inv-reg-b9-capability-false-empty-and-only-edge-cases ()
  "INV-B9: `nil', `:json-false', empty providers, and `:only' restrictions behave accurately."
  (eglotx-inv--with-mock-server
      (server (eglotx-inv--mock-specs
               '(:name "restricted"
                 :only ("textDocument/hover"
                        "textDocument/rename"
                        "textDocument/prepareCallHierarchy"))
               '(:name "second" :only ("textDocument/hover"))))
    (let ((first (nth 0 (eglotx--backends server)))
          (second (nth 1 (eglotx--backends server))))
      (setf (eglotx--backend-state first) 'running
            (eglotx--backend-state second) 'running
            (eglotx--backend-capabilities first)
            (list :hoverProvider nil
                  :definitionProvider :json-false
                  :renameProvider (list :prepareProvider t)
                  :callHierarchyProvider t)
            (eglotx--backend-capabilities second)
            (list :hoverProvider :json-false))
      (let ((combined (eglotx--combine-capabilities server (list first second))))
        ;; Explicit JSON null (`nil' in Lisp) capability stays present with `nil'.
        (should (plist-member combined :hoverProvider))
        (should-not (plist-get combined :hoverProvider))
        ;; `:json-false' is not truthy and is omitted.
        (should-not (plist-member combined :definitionProvider))
        ;; `:only' without prepareRename clears `:prepareProvider' to `:json-false'.
        (should (eq (plist-get (plist-get combined :renameProvider)
                               :prepareProvider)
                    :json-false))
        ;; Composite capability missing incoming/outgoing calls becomes `:json-false'.
        (should-not (plist-member combined :callHierarchyProvider))))))

(ert-deftest eglotx-inv-reg-b11-jsonc-normalize-comments-and-commas ()
  "INV-B11: `eglotx-presets--jsonc-normalize' handles tricky comments and commas."
  (let* ((sample1 "{ /*/*/ \"a\": 1, }")
         (parsed1 (eglotx-presets--parse-json-object
                   (eglotx-presets--jsonc-normalize sample1))))
    (should (hash-table-p parsed1))
    (should (eql (gethash "a" parsed1) 1)))
  ;; Preserve `//' and `/*' inside strings (including escaped quotes).
  (let* ((sample2 (concat "{\n"
                          "  \"url\": \"https://example.com/*keep*/\",\n"
                          "  \"escaped\": \"a\\\"/*still-string*/\",\n"
                          "  \"arr\": [1, 2, ], // line comment\n"
                          "  /* block comment */ \"ok\": true,\n"
                          "}"))
         (parsed2 (eglotx-presets--parse-json-object
                   (eglotx-presets--jsonc-normalize sample2))))
    (should (hash-table-p parsed2))
    (should (equal (gethash "url" parsed2) "https://example.com/*keep*/"))
    (should (equal (gethash "escaped" parsed2) "a\"/*still-string*/"))
    (should (equal (gethash "arr" parsed2) '(1 2)))
    (should (eq (gethash "ok" parsed2) t)))
  ;; Unclosed `/*/' inside string is preserved; unclosed `/*/' comment terminates cleanly.
  (let* ((sample3 "{ \"s\": \"/*/\", \"b\": 2 } /*/")
         (parsed3 (eglotx-presets--parse-json-object
                   (eglotx-presets--jsonc-normalize sample3))))
    (should (hash-table-p parsed3))
    (should (equal (gethash "s" parsed3) "/*/"))
    (should (eql (gethash "b" parsed3) 2))))

(ert-deftest eglotx-inv-reg-b12-preset-path-suffix-case-and-root-escape ()
  "INV-B12: preset and core path checks reject prefix traps, root escapes, and wrong case."
  (eglotx-inv--with-temp-dir (base)
    (let* ((root (file-name-as-directory (expand-file-name "proj" base)))
           (sibling (file-name-as-directory (expand-file-name "proj-evil" base)))
           (sub (file-name-as-directory (expand-file-name "sub" root)))
           (escaped (file-name-as-directory
                     (expand-file-name "sub/../../proj-evil" root))))
      (make-directory sub t)
      (make-directory sibling t)
      ;; Sibling prefix trap (`/tmp/.../proj-evil' vs `/tmp/.../proj/')
      (let ((default-directory sibling)
            (buffer-file-name nil))
        (should (equal (eglotx-presets--start-directory root) root)))
      (should (equal (eglotx-presets--discovery-directories sibling root)
                     (list (file-truename root))))
      ;; Root escape via `..'.
      (let ((default-directory escaped)
            (buffer-file-name nil))
        (should (equal (eglotx-presets--start-directory root) root)))
      (should-not (eglotx--relative-candidate
                   (expand-file-name "evil.ts" sibling) root))
      (should-not (eglotx--relative-candidate
                   (expand-file-name "foo/../outside.ts" base) root))
      ;; Case-sensitive directory candidate matching even when `case-fold-search' is t.
      (eglotx-inv--write-file root "BIOME.JSON" "{}")
      (let ((case-fold-search t)
            (context (eglotx-presets--context-create
                      :root root :directories (list root))))
        (should-not (eglotx-presets--directory-candidates
                     context root "\\(?:\\`\\|[._-]\\)biome"))))))

(ert-deftest eglotx-inv-reg-b12-loc-symbol-location-validation ()
  "INV-B12-loc: malformed SymbolInformation `:location' / `:location.range' rejected."
  (dolist (bad
           (list
            '(:name "s" :location (:uri))
            '(:name "s" :location "not-an-object")
            '(:name "s" :location (:uri "file:///a"))
            '(:name "s" :location (:uri "file:///a" :range (:start)))
            '(:name "s" :location (:uri "file:///a"
                                   :range (:start (:line 2 :character 0)
                                           :end (:line 1 :character 0))))
            '(:name "s" :location (:uri "file:///a"
                                   :range (:start (:line -1 :character 0)
                                           :end (:line 0 :character 0))))))
    (should-error (eglotx--validate-document-symbol bad)
                  :type 'eglotx-error))
  (should-not
   (eglotx--validate-document-symbol
    '(:name "ok" :kind 12
      :location (:uri "file:///a"
                 :range (:start (:line 0 :character 0)
                         :end (:line 0 :character 5)))))))

(ert-deftest eglotx-inv-reg-b13-work-done-progress-create-rollback ()
  "INV-B13: `window/workDoneProgress/create' rolls back tokens on -32800 cancellation."
  (let (dispatcher-fn)
    (eglotx-inv--with-mock-server
        (server (eglotx-inv--mock-specs "a" "b")
                nil
                (lambda (srv method params)
                  (funcall dispatcher-fn srv method params)))
      (let* ((backend (car (eglotx--backends server)))
             (conn (eglotx--backend-connection backend))
             (forward (eglotx--backend-progress-forward backend))
             (reverse (eglotx--backend-progress-reverse backend)))
        (setf (eglotx--backend-state backend) 'running)
        ;; Seed an existing accepted token mapping that must NOT be disturbed.
        (puthash "existing" "facade:existing" forward)
        (puthash "facade:existing" "existing" reverse)
        ;; Case 1: outer inbound request gets cancelled mid-handler (-32800).
        (setq dispatcher-fn
              (lambda (_srv _method _params)
                (eglotx--cancel-active-backend-request conn '(:id 77))
                nil))
        (let ((eglotx--child-request-envelope
               (list conn 77 :window/workDoneProgress/create)))
          (let ((err (should-error
                      (eglotx--dispatch-backend-request
                       server backend conn
                       :window/workDoneProgress/create
                       '(:token "tok-cancel"))
                      :type 'jsonrpc-error)))
            (should (eql (alist-get 'jsonrpc-error-code (cdr err)) -32800))))
        (should-not (gethash "tok-cancel" forward))
        (should (= (hash-table-count forward) 1))
        (should (= (hash-table-count reverse) 1))
        ;; Case 2: failed create on already-existing token preserves earlier mapping.
        (setq dispatcher-fn
              (lambda (_srv _method _params)
                (eglotx--cancel-active-backend-request conn '(:id 78))
                nil))
        (let ((eglotx--child-request-envelope
               (list conn 78 :window/workDoneProgress/create)))
          (should-error
           (eglotx--dispatch-backend-request
            server backend conn
            :window/workDoneProgress/create
            '(:token "existing"))
           :type 'jsonrpc-error))
        (should (equal (gethash "existing" forward) "facade:existing"))
        (should (equal (gethash "facade:existing" reverse) "existing"))))))

(ert-deftest eglotx-inv-reg-b14-deferred-work-queue-and-timer-ownership ()
  "INV-B14: deferred work queue handles stopping/dead states and non-local throws."
  (eglotx-inv--with-mock-server (server (eglotx-inv--mock-specs "a" "b"))
    (let ((ran nil))
      ;; Non-local throw inside a job resets `work-running-p' and replaces timer
      ;; while remaining queued work is preserved.
      (eglotx--enqueue-work server (lambda () (throw 'abort-job 'boom)))
      (eglotx--enqueue-work server (lambda () (push 'second ran)))
      (let ((first-timer (eglotx--work-timer server)))
        (should (timerp first-timer))
        (should (eq (catch 'abort-job (eglotx--drain-work server)) 'boom))
        (should-not (eglotx--work-running-p server))
        (should (eglotx--work-head server))
        (should (timerp (eglotx--work-timer server)))
        (should-not (eq (eglotx--work-timer server) first-timer))
        (cancel-timer first-timer)
        ;; Drain remaining job cleanly.
        (eglotx--drain-work server)
        (should (equal ran '(second)))
        (should-not (eglotx--work-timer server)))
      ;; `stopping' and `dead' states ignore new work and release timer.
      (setf (eglotx--state server) 'stopping)
      (eglotx--enqueue-work server (lambda () (push 'never ran)))
      (should-not (eglotx--work-head server))
      (should-not (eglotx--work-timer server))
      (setf (eglotx--state server) 'dead)
      (eglotx--enqueue-work server (lambda () (push 'never2 ran)))
      (should-not (eglotx--work-head server)))))

(ert-deftest eglotx-inv-reg-b15-invalid-negative-timeouts-and-limits ()
  "INV-B15: negative/zero/invalid timeouts and bounds are rejected cleanly."
  (dolist (bad-timeout '(0 -1 -0.01 "5" 1.0e+INF -1.0e+INF 0.0e+NaN))
    (should-error
     (eglotx--normalize-backends
      `((:name "a" :command ("a") :request-timeout ,bad-timeout)
        (:name "b" :command ("b")))
      default-directory)
     :type 'eglotx-configuration-error))
  (should
   (= (length (eglotx--normalize-backends
               '((:name "a" :command ("a") :request-timeout nil)
                 (:name "b" :command ("b") :request-timeout 2.5))
               default-directory))
      2))
  ;; Custom safety predicates reject negative / invalid values.
  (let ((shutdown-safe (get 'eglotx-shutdown-timeout 'safe-local-variable))
        (request-safe (get 'eglotx-request-timeout 'safe-local-variable))
        (uri-safe (get 'eglotx-unopened-diagnostic-uri-limit 'safe-local-variable))
        (selector-safe (get 'eglotx-document-selector-limit 'safe-local-variable)))
    (should (funcall shutdown-safe 0))
    (should-not (funcall shutdown-safe -0.1))
    (should-not (funcall shutdown-safe 0.0e+NaN))
    (should (funcall request-safe nil))
    (should-not (funcall request-safe 0))
    (should-not (funcall request-safe -1))
    (should (funcall uri-safe 1))
    (should-not (funcall uri-safe 0))
    (should-not (funcall selector-safe -5)))
  ;; Document selector bound rejects oversized selectors.
  (let ((eglotx-document-selector-limit 2))
    (should-error
     (eglotx--compile-document-selector
      [(:language "a") (:language "b") (:language "c")])
     :type 'jsonrpc-error)))

(ert-deftest eglotx-inv-reg-b16-finite-number-validation ()
  "INV-B16: `eglotx--finite-number-p' rejects NaN/Inf and accepts finite numbers."
  (should (eglotx--finite-number-p 0))
  (should (eglotx--finite-number-p 100))
  (should (eglotx--finite-number-p -42))
  (should (eglotx--finite-number-p 0.0))
  (should (eglotx--finite-number-p 3.14))
  (should-not (eglotx--finite-number-p 0.0e+NaN))
  (should-not (eglotx--finite-number-p 1.0e+INF))
  (should-not (eglotx--finite-number-p -1.0e+INF))
  (should-not (eglotx--finite-number-p nil))
  (should-not (eglotx--finite-number-p "100"))
  (dolist (bad-prio '(0.0e+NaN 1.0e+INF -1.0e+INF "high"))
    (should-error
     (eglotx--normalize-backends
      `((:name "a" :command ("a") :priority ,bad-prio)
        (:name "b" :command ("b")))
      default-directory)
     :type 'eglotx-configuration-error))
  (let ((ok (eglotx--normalize-backends
             '((:name "a" :command ("a") :priority 0 :request-timeout 100)
               (:name "b" :command ("b") :priority 100 :request-timeout 1))
             default-directory)))
    (should (equal (mapcar #'eglotx--backend-name ok) '("b" "a")))))

(ert-deftest eglotx-inv-reg-b18-duplicate-and-malformed-plist-keys ()
  "INV-B18: duplicate plist keys use first value; malformed non-keyword keys fail."
  (eglotx-inv--with-mock-server (server (eglotx-inv--mock-specs "a" "b"))
    (let* ((backend (car (eglotx--backends server)))
           (diag (list :range '(:start (:line 0 :character 0)
                                :end (:line 0 :character 1))
                       :message "m"
                       :source "first-src"
                       :source "second-src"
                       :data '(:id 1)
                       :data '(:id 2)))
           (tagged (eglotx--tag-diagnostics
                    server backend (vector diag) "file:///a.ts"))
           (item (aref tagged 0))
           (restored (eglotx--restore-owned-object server backend item)))
      (should (equal (plist-get item :source) "a/first-src"))
      (should (equal (plist-get restored :source) "first-src"))
      (should (equal (plist-get restored :data) '(:id 1))))
    ;; Duplicate keys in DocumentSymbol keep first value.
    (should
     (equal
      (eglotx--validate-document-symbol
       '(:name "sym"
         :range (:start (:line 0 :character 0) :end (:line 2 :character 0))
         :range (:start (:line 9 :character 0) :end (:line 10 :character 0))
         :selectionRange (:start (:line 0 :character 0) :end (:line 1 :character 0))
         :children []))
      []))
    ;; Non-keyword keys in positions, ranges, and symbols are rejected.
    (should-not (eglotx--valid-position '(line 0 :character 0)))
    (should-not (eglotx--valid-position '(:line 0 character 0)))
    (should-error
     (eglotx--validate-document-symbol
      '(:name "bad"
        :range ("start" (:line 0 :character 0) :end (:line 0 :character 1))
        :selectionRange (:start (:line 0 :character 0) :end (:line 0 :character 1))))
     :type 'eglotx-error)
    (should-error
     (eglotx--validate-document-symbol
      '(name "bad"
        :range (:start (:line 0 :character 0) :end (:line 0 :character 1))
        :selectionRange (:start (:line 0 :character 0) :end (:line 0 :character 1))))
     :type 'eglotx-error)))

(ert-deftest eglotx-inv-reg-b19-null-items-safe-handling ()
  "INV-B19-null: null items in diagnostics, completions, and symbols never crash."
  (eglotx-inv--with-mock-server (server (eglotx-inv--mock-specs "a" "b"))
    (let* ((backend (car (eglotx--backends server)))
           (diags (vector nil
                          '(:range (:start (:line 0 :character 0)
                                    :end (:line 0 :character 1))
                            :message "ok")))
           (tagged-diags (eglotx--tag-diagnostics
                          server backend diags "file:///a.ts"))
           (req (eglotx--request-create
                 :id 1
                 :method :textDocument/completion
                 :params '(:textDocument (:uri "file:///a.ts"))
                 :document-uri "file:///a.ts"))
           (merged (eglotx--merge-completions
                    server req
                    (list (cons backend
                                (list :isIncomplete :json-false
                                      :items (vector nil '(:label "item"))))))))
      (should-not (aref tagged-diags 0))
      (should (equal (plist-get (aref tagged-diags 1) :message) "ok"))
      (should-not (aref (plist-get merged :items) 0))
      (should (equal (plist-get (aref (plist-get merged :items) 1) :label)
                     "item"))
      (should-not (eglotx--validate-document-symbols nil)))))

(ert-deftest eglotx-inv-reg-b20-reversed-and-negative-change-ranges ()
  "INV-B20: `eglotx--apply-content-changes' rejects reversed and negative ranges."
  (let ((doc "hello\nworld"))
    (dolist (bad-range
             (list
              '(:start (:line 1 :character 0) :end (:line 0 :character 0))
              '(:start (:line 0 :character 3) :end (:line 0 :character 1))
              '(:start (:line -1 :character 0) :end (:line 0 :character 0))
              '(:start (:line 0 :character -1) :end (:line 0 :character 1))
              '(:start (:line 0 :character 0) :end (:line -1 :character 0))
              '(:start (:line 0 :character 0) :end (:line 0 :character -2))
              '(:start (:line "0" :character 0) :end (:line 0 :character 1))))
      (should-error
       (eglotx--apply-content-changes
        doc (vector (list :range bad-range :text "x")))
       :type 'eglotx-error))))

(ert-deftest eglotx-inv-reg-b21-biome-config-deterministic-order ()
  "INV-B21: Biome config selection is deterministic across directory listing orders."
  (eglotx-inv--with-temp-dir (root)
    (eglotx-inv--write-file root "biome.json" "{}")
    (eglotx-inv--write-file root "biome.jsonc" "{}")
    (dolist (listing '(("biome.json" "biome.jsonc")
                       ("biome.jsonc" "biome.json")))
      (let ((context (eglotx-presets--context-create
                      :root root :directories (list root))))
        (cl-letf (((symbol-function 'directory-files)
                   (lambda (&rest _args) (copy-sequence listing))))
          (should (equal (eglotx-presets--biome-config-path context)
                         (expand-file-name "biome.json" root))))))))

(ert-deftest eglotx-inv-reg-b22-b23-preset-cache-budget-and-selection ()
  "INV-B22 & INV-B23: preset negative read cache, byte budget, and backend selection."
  (eglotx-inv--with-temp-dir (root)
    ;; INV-B22: negative read cache + aggregate byte budget across misses/oversized.
    (let* ((missing (expand-file-name "missing.json" root))
           (small (eglotx-inv--write-file root "small.toml" "ok"))
           (over (eglotx-inv--write-file root "over.toml" "123456"))
           (context (eglotx-presets--context-create
                     :root root :directories (list root)))
           (eglotx-presets--discovery-byte-limit 4)
           (attr-calls 0)
           (orig-attrs (symbol-function 'file-attributes)))
      (cl-letf (((symbol-function 'file-attributes)
                 (lambda (path &rest rest)
                   (cl-incf attr-calls)
                   (apply orig-attrs path rest))))
        ;; Missing file is negative-cached on first probe.
        (should-not (eglotx-presets--read-file context missing))
        (should (= attr-calls 1))
        (should-not (eglotx-presets--read-file context missing))
        (should (= attr-calls 1))
        ;; Small file fits in 4-byte budget.
        (should (equal (eglotx-presets--read-file context small) "ok"))
        (should (= (eglotx-presets--context-bytes-read context) 2))
        ;; Over-budget file is rejected and negative-cached without extra probes.
        (should-not (eglotx-presets--read-file context over))
        (let ((after-first attr-calls))
          (should-not (eglotx-presets--read-file context over))
          (should (= attr-calls after-first)))
        (should (= (eglotx-presets--context-bytes-read context) 2)))))
  ;; INV-B23: preset selection respects disabled add-ons, missing primary, and
  ;; single-backend native materialization rules.
  (eglotx-inv--with-temp-dir (root)
    (let* ((sub (file-name-as-directory (expand-file-name "packages/app" root)))
           (local-ts (eglotx-test--make-executable
                      root "node_modules/.bin/typescript-language-server"))
           (local-eslint (eglotx-test--make-executable
                          root "node_modules/.bin/vscode-eslint-language-server")))
      (ignore local-eslint)
      (make-directory sub t)
      (let ((default-directory sub)
            (exec-path nil)
            (project (eglotx-inv--project root)))
        ;; Disabled ESLint falls back to single-backend native contact.
        (let ((eglotx-presets-disabled-add-ons '(eslint)))
          (should (equal (eglotx-presets-javascript-typescript-contact nil project)
                         (list local-ts "--stdio"))))
        ;; Single-backend fast path rejects function `:initialization-options'.
        (should-error
         (eglotx-presets--materialize-contact
          (list (list :name "x" :command '("x")
                      :initialization-options (lambda (opts) opts)))
          nil "missing")
         :type 'eglotx-configuration-error)
        ;; Interactive missing primary returns nil while non-interactive errors.
        (let ((default-directory root)
              (exec-path nil))
          (should-not (eglotx-presets-go-contact t (eglotx-inv--project root)))
          (should-error (eglotx-presets-go-contact nil (eglotx-inv--project root))
                        :type 'eglotx-configuration-error))))))

(ert-deftest eglotx-inv-reg-b24-pyproject-toml-detection ()
  "INV-B24: Python `pyproject.toml' parser handles comments, multiline strings, CRLF, and brackets."
  ;; Inline `#` inside string does not truncate string or hide subsequent dependency.
  (should
   (eglotx-presets-python--toml-dependency-p
    "[project]\ndependencies = [\"pkg>=1.0 # hash\", \"ruff>=0.5\"]\n"
    "ruff"))
  ;; `#` comments after strings or code never match.
  (should-not
   (eglotx-presets-python--toml-dependency-p
    "[project]\ndependencies = [\"pytest\"] # \"ruff>=0.5\"\n"
    "ruff"))
  (should-not
   (eglotx-presets-python--pyproject-section-p
    "[project]\nname = \"app\" # [tool.ruff]\n"
    "tool.ruff"))
  ;; Multiline `"""' and `'''` strings hide false `[tool.ruff]' and `"ruff"` lines.
  (should-not
   (eglotx-presets-python--pyproject-section-p
    "[project]\ndescription = \"\"\"\n[tool.ruff]\n\"\"\"\n"
    "tool.ruff"))
  (should-not
   (eglotx-presets-python--toml-dependency-p
    "[project]\ndescription = '''\ndependencies = [\"ruff\"]\n'''\n"
    "ruff"))
  (should
   (eglotx-presets-python--toml-dependency-p
    (concat "[project]\n"
            "description = \"\"\"\n[tool.other]\nescaped \\\"\"\" stay\n\"\"\"\n"
            "dependencies = [\"ruff>=0.1\"]\n")
    "ruff"))
  ;; CRLF line endings work for both section headers and dependency arrays.
  (should
   (eglotx-presets-python--pyproject-section-p
    "[tool.ruff]\r\nline-length = 100\r\n"
    "tool.ruff"))
  (should
   (eglotx-presets-python--toml-dependency-p
    "[project]\r\ndependencies = [\r\n  \"ruff>=0.12\",\r\n]\r\n"
    "ruff"))
  ;; Bracket nesting `[` / `]' inside dependency arrays keeps section context.
  (let ((nested (concat "[project]\n"
                        "dependencies = [\n"
                        "  \"requests[socks]>=2.0\",\n"
                        "  \"[tool.ruff]\",\n"
                        "  \"ruff[format]>=0.12\",\n"
                        "]\n"
                        "[tool.other]\n"
                        "key = \"value\"\n")))
    (should-not (eglotx-presets-python--pyproject-section-p nested "tool.ruff"))
    (should (eglotx-presets-python--toml-dependency-p nested "ruff"))))

(provide 'eglotx-invariant-test)
;;; eglotx-invariant-test.el ends here
