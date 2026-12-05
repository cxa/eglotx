;;; eglotx-presets-ruby.el --- Ruby contacts for Eglotx  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 CHEN Xian'an

;; Author: CHEN Xian'an <xianan.chen@gmail.com>
;; Assisted-by: Codex:GPT-5

;; This file is not part of GNU Emacs.

;; This program is free software: you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;;; Commentary:

;; Prefer Ruby LSP, whose upstream explicitly coordinates with Sorbet.  Keep
;; Solargraph as a single-server fallback, never as another concurrent primary.

;;; Code:

(require 'cl-lib)
(require 'eglotx-preset-engine)

(defconst eglotx-presets--ruby-entry
  '(((ruby-mode :language-id "ruby")
     (ruby-ts-mode :language-id "ruby"))
    . eglotx-presets-ruby-contact)
  "Entry installed only for Ruby source buffers.")

(defconst eglotx-presets-ruby--primary-candidates
  '((:id ruby-lsp :name "ruby-lsp" :program "ruby-lsp" :arguments nil)
    (:id solargraph :name "solargraph"
     :program "solargraph" :arguments ("stdio")))
  "Ordered Ruby primary language-server alternatives.")

(defconst eglotx-presets-ruby--sorbet-only
  (append
   eglotx-presets--sync-methods
   '(:textDocument/completion
     :completionItem/resolve
     :textDocument/hover
     :textDocument/signatureHelp
     :textDocument/declaration
     :textDocument/definition
     :textDocument/typeDefinition
     :textDocument/implementation
     :textDocument/references
     :textDocument/documentHighlight
     :textDocument/documentSymbol
     :textDocument/rename
     :textDocument/prepareRename
     :textDocument/codeAction
     :codeAction/resolve
     :textDocument/diagnostic
     :workspace/diagnostic
     :workspace/symbol
     :workspace/executeCommand))
  "Type-oriented methods Sorbet may own in the Ruby recipe.")

(defun eglotx-presets-ruby--sorbet-intent-p (context)
  "Return non-nil when CONTEXT has Sorbet's official project config."
  (eglotx-presets--find-ancestor-file context "sorbet/config"))

;;;###autoload
(defun eglotx-presets-ruby-contact (&optional interactive project)
  "Return one Ruby primary, plus Sorbet for an explicitly typed project.

INTERACTIVE and PROJECT have the common preset-contact semantics documented by
`eglotx-presets-mode'."
  (let* ((context (eglotx-presets--make-context project))
         (bin-directories (eglotx-presets--bin-directories context '("bin/")))
         (primary
          (eglotx-presets--select-primary
           context eglotx-presets-ruby--primary-candidates bin-directories))
         (srb
          (when (and (eq (plist-get (car primary) :id) 'ruby-lsp)
                     (not (eglotx-presets--add-on-disabled-p 'sorbet))
                     (eglotx-presets-ruby--sorbet-intent-p context))
            (eglotx-presets--context-resolve-executable
             context "srb"
             (eglotx-presets--context-local-executable
              context "srb" bin-directories))))
         backends)
    (when primary
      (push (eglotx-presets--primary-backend primary) backends))
    (when srb
      (push (list :name "sorbet"
                  :command (list srb "tc" "--lsp")
                  :priority 120
                  :required nil
                  :only eglotx-presets-ruby--sorbet-only)
            backends))
    (eglotx-presets--materialize-contact
     (nreverse backends) interactive
     "Neither ruby-lsp nor solargraph is executable"
     (eglotx-presets--context-project context))))

(provide 'eglotx-presets-ruby)
;;; eglotx-presets-ruby.el ends here
