# Changelog

All notable changes to Eglotx are documented in this file. The project uses
[Semantic Versioning](https://semver.org/spec/v2.0.0.html) and follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

## [0.1.7] - 2026-12-06

### Fixed

- Validate finite numeric values (rejecting NaN and infinity) for timeouts,
  shutdown grace, backend priorities, and custom-variable safety predicates.
- Scope synchronous JSON-RPC request-ID capture to the initiating
  `eglotx-server` instance and clear the capture flag immediately on match.
- Reject reversed LSP content-change ranges and malformed or reversed
  `SymbolInformation` `location.range` entries.
- Preserve case-insensitive local root prefix matching in preset discovery
  via `file-equal-p`, handle inline `#` comments, multiline strings, CRLF
  line endings, and nested brackets when scanning `pyproject.toml`, and use
  deterministic GolangCI config ranking.

### Changed

- Optimize protocol and preset hot paths across content changes, file-watch
  reconciliation, plist deletion, diagnostic pruning, completions, symbol
  validation, and preset matching; deduplicate shared helpers and remove
  dead code.
- Prune duplicated implementation prose from internal documentation and
  checklists while keeping judgment rules, design rationales, non-goals,
  and operational/security guardrails; document the `eglotx--notify-backend`
  preset boundary exception and dynamic CI matrix.
- Remove redundant comments and non-public docstrings introduced since
  `0.1.6`, and extract small helper functions and
  `eglotx-presets--formatter-priority` for readability.
- Update `Assisted-by:` headers in package Elisp files from `Codex:GPT-5`
  to `GPT, Gemini`.

### Added

- Property-based regression tests (`test/eglotx-property-test.el`),
  algebraic/invariant tests (`test/eglotx-invariant-test.el`), and
  structural invariant tests (`test/eglotx-structure-test.el`) covering
  lexical binding, symbol/autoload prefixes, shell/sync-wait restrictions,
  core/preset separation, hot-path defaults, release metadata, fixture
  coverage, and documentation links.

## [0.1.6] - 2026-10-31

### Fixed

- Yield during large document-symbol validation while preserving request
  cancellation, deadlines, partial success, and backend payload identity.
- Keep deferred queue continuations advancing during synchronous JSON-RPC
  waits, and prevent timer reentry or retention after queue cleanup.
- Avoid copying registration tables and counting retained watchers for
  identical replays and absent-ID removals.
- Preserve relative watched-file bases for Eglot 1.24, including external roots.
  Accept identical registration replays and absent-ID unregistration.
  Reject changed replay options and mismatched methods atomically.
- Reject malformed document-symbol ranges at deferred request finalization.
  Preserve valid results and the normal partial-success policy.
- Disable adaptive read buffering only for owned backend processes.
- Wait for backend exit with one shared grace period. Report forced exits and
  clear retained registrations during shutdown.
- Load regression helpers before dependent ERT suites. Require effective,
  idempotent formatting edits in the affected Biome E2E tests.
- Avoid repeatedly rebuilding file watches for an unavailable project root.
  Probe the directory every 60 seconds and preserve the previous registration
  until rebuilding can proceed. Other persistent failures back off up to
  60 seconds and suppress repeated identical facade warnings. Reuse compiled
  watcher state across retries and preserve backoff when only owners change.

### Added

- `eglotx-symbol-chunk-size` to bound symbol traversal per deferred job.
- `eglotx-shutdown-timeout` to control the shared process-exit grace.
- A [reliability checklist](docs/validation.md) for repeatable validation.
- `eglotx-retry-file-watches` to retry registration immediately after restoring
  a project directory or resolving another watcher failure.

### Changed

- Disclose that Eglotx is an LLM-developed project in a README Warning.
- Discover the latest patch of each supported Emacs major for CI, include
  snapshot, and run the checks weekly as well as on pushes and pull requests.

## [0.1.5] - 2026-09-14

### Fixed

- Pass the nearest project TypeScript SDK to the JavaScript/TypeScript
  primary, including absolute nvm contacts and the native single-server path.
  A separately installed language server can now initialize when the SDK is
  in a nested package below Eglot's Git project root.  The real-server test
  now isolates the server package, clears host `NODE_PATH`, and asserts that
  TLS cannot be found on PATH or started without the absolute-path contact.
  It covers project SDKs, SDKs installed alongside TLS, and explicitly
  configured SDK paths.  These checks prevent an unrelated SDK from hiding
  this failure from
  [discussion #3](https://github.com/cxa/eglotx/discussions/3#discussioncomment-18427721).

## [0.1.4] - 2026-09-11

### Added

- A nested TypeScript/ESLint fixture and `make test-nested-eslint-e2e` covering
  real Git/project.el root discovery, an absolute TypeScript server path,
  preset contact precedence, diagnostics, and fix-all edits.
- MELPA installation instructions and TypeScript/ESLint setup and
  troubleshooting guidance.

### Fixed

- Keep discovered JavaScript/TypeScript add-ons when TLS is available only
  through an earlier absolute-path Eglot contact, such as an nvm installation
  outside Emacs's `exec-path`.  Preserve the configured command arguments.
- Allow ESLint fix-all actions to apply the project's configured rules instead
  of disabling every rule with an empty default `codeActionOnSave.rules` list.

These fixes address [#4](https://github.com/cxa/eglotx/issues/4), following
[discussion #3](https://github.com/cxa/eglotx/discussions/3#discussioncomment-18384243).

## [0.1.3] - 2026-07-23

### Added

- A minimal Angular fixture and opt-in real-server E2E target covering
  project-local TypeScript and Angular language servers, Angular probe
  arguments, and TypeScript plus inline-template diagnostics.

### Changed

- The manual core example now covers both Python major modes and explicitly
  distinguishes static contacts from preset discovery, fallback, optional
  backend gating, and the native single-server fast path.
- The project history now identifies Eglotx as the maintained successor to the
  archived `cxa/lspx` and `eglot-lspx` stack, and records the performance
  lessons carried forward from `cape-tailwindcss` without implying code or API
  compatibility.
- Preset setup now centers the autoloaded `eglotx-presets-mode` as the default
  interface, treats individual contact functions as an advanced mapping API,
  and removes a redundant explicit `require` from installed-package setup.
- The published `eglotx-presets-angular-contact` and
  `eglotx-presets-typescript-contact` are replaced by
  `eglotx-presets-javascript-typescript-contact`.  The replacement preserves
  the existing local-first, zero-configuration behavior: JavaScript, JSX,
  TypeScript, and TSX, including React, remain one cohort, while Angular still
  joins only projects with detected intent and remains restricted to
  TypeScript documents.  Existing manual mappings must use the new contact.
- The published `eglotx-presets-disabled-backends` variable is replaced by
  `eglotx-presets-disabled-add-ons`, a closed Customize set for the eight
  supported optional add-ons.  Its default remains `nil`; existing
  configurations must use the new name.

## [0.1.2] - 2026-07-20

### Added

- Expand the bundled JavaScript/TypeScript cohort to common React modes from
  `rjsx-mode`, `js2-mode`, `jtsx`, and `tsx-mode`, with exact
  `javascriptreact` or `typescriptreact` language IDs.

### Changed

- Stable `use-package :vc` and direct `package-vc-install` examples now use
  `:last-release` instead of embedding a version tag.

## [0.1.1] - 2026-07-20

### Added

- A zero-configuration Astro contact for `astro-ts-mode` and legacy
  `astro-mode`.  It runs `astro-ls --stdio` as the sole structural primary,
  supplies its required nearest project TypeScript SDK, and adds only
  intent-gated ESLint, Tailwind CSS, Biome 2.3+, and GraphQL backends with
  Astro-specific language and method boundaries.
- Separate minimal Astro ESLint and Biome fixtures plus real-server E2E targets
  for type/lint diagnostics, formatter ownership, and Astro/Tailwind
  completion/resolve.
- A zero-configuration Svelte contact for `svelte-mode` and `svelte-ts-mode`.
  It uses project-local-or-PATH `svelteserver` as the sole structural primary
  and adds only intent-gated ESLint, Tailwind CSS, Biome 2.3+, and GraphQL
  backends with Svelte-specific language and method boundaries.
- Separate minimal Svelte ESLint and Biome fixtures plus real-server E2E targets
  for diagnostics, formatter ownership, and Tailwind completion/resolve.

### Fixed

- Preserve static backend initialization options on the presets' ordinary
  one-server Eglot fast path.

## [0.1.0] - 2026-07-19

### Added

#### Core

- A pure-Emacs-Lisp `eglot-lsp-server` facade and `eglotx-contact` descriptors
  for argv/process transports, priority, required/optional lifecycle, language
  and method restrictions, per-child settings, and notification adapters.
- Concurrent method-specific routing with deterministic aggregation,
  capability negotiation, exact document synchronization, UTF-16 adaptation,
  cancellation, optional-backend degradation, and bounded shutdown cleanup.
- Backend provenance for diagnostics, progress, dynamic registrations,
  commands, incremental cursors, and opaque resolve follow-ups, including
  canonical unopened-document ownership and generation-safe open documents.
- Push, pull, and Eglot streaming diagnostic projection with independent
  backend snapshots, related-document handling, bounded/coalesced publication,
  source attribution, and retirement retractions.
- One-pass completion aggregation that preserves every child item and
  `CompletionList.itemDefaults`.  Common data/ranges use one batch plus
  O(backends) segment handles; explicit item data uses compact indexed handles.
  Live open-document candidates retain GC-managed ownership for delayed Corfu
  resolution without allocating a common-case owner per item.
- Singleton routing for stateful providers, bounded document-selector and
  watcher unions, provider-pinned refresh/file operations, stable collection
  merging, and conservative routing for unknown methods/capabilities.
- Bounded O(1) ownership ledgers, deferred work batches, stderr/event retention,
  request deadlines, non-local-exit-safe startup/retirement, and read-only
  `eglotx-status` snapshots.
- Public bounded `eglotx-backend-request` for asynchronous requests from an
  explicit child-notification adapter to one named sibling.
- A small `eglotx-eglot` adapter advertising resolve-time completion `textEdit`
  support already consumed by Eglot; the core retains a compatible eager path.

#### Presets

- A separate bounded discovery engine with contact-lifetime positive/negative
  caches, local-first executable resolution, remote-safe PATH behavior, and no
  recursive scan, shell, package manager, config evaluation, or installation.
- `eglotx-presets-mode` with nine owned contacts for Vue, Angular-aware JS/TS,
  HTML, CSS/SCSS/Less, JSON/JSONC, GraphQL, Python, Go, and Ruby.  One resolved
  server returns an ordinary Eglot contact; missing required tools delegate to
  the contact that the mode shadowed.
- Strong-intent add-ons and an opt-out for ESLint, Tailwind CSS, Biome,
  GraphQL, Angular, Ruff, GolangCI-Lint, and Sorbet; PATH alone does not opt an
  unrelated project into an add-on.
- A Vue SFC stack requiring VLS, TLS, and `@vue/typescript-plugin`, with the
  current private tsserver request/response bridge, local SDK/version handling,
  and intent-gated ESLint, Tailwind, GraphQL, and Biome 2.3+.
- Structural Web recipes and method/language boundaries for TypeScript,
  Angular, HTML, CSS, JSON, GraphQL, ESLint, Tailwind, and Biome.
- Alternative primary selection for Python, Go, and Ruby, paired respectively
  with intent-gated Ruff, GolangCI-Lint, and Sorbet add-ons.

#### Development

- Versioned `package-vc`/`use-package :vc` installation, synchronized release
  metadata validation, and development-only Elisp excluded from package
  byte-compilation.
- Hermetic byte-compilation and ERT checks, allocation/throughput benchmarks,
  minimal fixture projects, and opt-in real-server ESLint, Biome, Vue, and
  Tailwind-to-Corfu E2E targets.
- CI checks on Emacs 29.4, 30.2, and the current snapshot build.

[Unreleased]: https://github.com/cxa/eglotx/compare/v0.1.7...HEAD
[0.1.7]: https://github.com/cxa/eglotx/compare/v0.1.6...v0.1.7
[0.1.6]: https://github.com/cxa/eglotx/compare/v0.1.5...v0.1.6
[0.1.5]: https://github.com/cxa/eglotx/releases/tag/v0.1.5
[0.1.4]: https://github.com/cxa/eglotx/releases/tag/v0.1.4
[0.1.3]: https://github.com/cxa/eglotx/releases/tag/v0.1.3
[0.1.2]: https://github.com/cxa/eglotx/releases/tag/v0.1.2
[0.1.1]: https://github.com/cxa/eglotx/releases/tag/v0.1.1
[0.1.0]: https://github.com/cxa/eglotx/releases/tag/v0.1.0
