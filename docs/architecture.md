# Eglotx architecture

This document records the process topology, preset boundary exception, and non-obvious design rationales behind Eglotx. See [`spec.md`](spec.md) for design priorities and non-goals, [`api.md`](api.md) for public interfaces, and [`docs/README.md`](README.md) for the documentation map.

## Process topology

```mermaid
flowchart LR
    E["Eglot"] <-->|"direct Emacs Lisp objects"| F["eglotx-server facade"]
    A["inert pipe anchor"] -.->|"lifecycle only"| F
    F <-->|"jsonrpc.el + LSP framing"| B1["backend 1 process"]
    F <-->|"jsonrpc.el + LSP framing"| B2["backend 2 process"]
    F <-->|"jsonrpc.el + LSP framing"| BN["backend N process"]
    B1 -.->|"declared private notification"| F
    F -.->|"bounded directed request"| B2
```

`eglot-lsp-server` expects a live process object for lifecycle tracking, which Eglotx satisfies with an inert pipe anchor carrying no LSP bytes. Because the facade overrides the JSON-RPC send and shutdown boundary, Eglot exchanges already-decoded Lisp objects directly in-process while each backend remains a separate `jsonrpc-process-connection` performing framing and malformed-message containment.

## Preset boundary

Dependency direction is one-way: presets require the core, while `eglotx.el` never requires presets or encodes language/manifest policy. Presets construct facades via `eglotx-contact` and bridge siblings via `eglotx-backend-request`, with one deliberate exception: `eglotx-presets.el` currently calls `eglotx--notify-backend` directly to deliver Vue's `tsserver/response` payload.

On the single-backend fast path, the materializer maps static `:initialization-options` to Eglot's `:initializationOptions` contact keyword (used by Astro for `typescript.tsdk`) so single-server sessions skip facade overhead. Function-valued transformations are rejected on that path rather than invoked with Eglot's different contact-function contract.

## Design rationales

- **Source-owned snapshots:** Eglotx indexes diagnostic state by `(backend, canonical-document, modality)`—mirroring `lsp-mode`'s workspace-owned diagnostics—because a single facade connection otherwise loses backend provenance and lets one empty publication clear a sibling.
- **Static registration IDs vs diagnostic identifiers:** Initialize-time `StaticRegistrationOptions.id` values are child-connection identities and are stripped rather than reimplemented. Diagnostic provider `identifier` strings are incremental cursor namespaces and must be virtualized per backend leg.
- **Sticky stateful providers:** Semantic tokens, notebook sync, and static workspace file operations withdraw on owner loss instead of failing over to a sibling whose legend, lifecycle, or filters were never advertised. Dynamic file-operation registration is rejected because workspace file-operation events carry no registration ID, making overlapping child filters ambiguous.
- **Partial-cohort static selector suppression:** Scheme- or pattern-only `documentSelector` values cannot claim facade-wide capability coverage because Eglot does not enforce selectors before issuing requests.
- **Omitting partial-result and fan-out work-done tokens:** Forwarding raw partial-result chunks would expose callback timing and bypass method merging and command/data ownership. Fan-out requests omit work-done tokens because multiple child lifecycles cannot safely share one client token.
- **Streaming diagnostics stickiness and `flymake-list-only-diagnostics` pruning:** Streaming projection for push-only cohorts is session-sticky so retiring an optional pull backend never switches projections mid-session. Unopened URIs always receive ordinary aggregates because Eglot's list-only store lacks streaming continuations, and Eglotx prunes Eglot's exact `nil` alist cell after retractions or `didOpen` so Eglot does not retain it until shutdown.
- **Completion Lisp-property leases + bounded fallback:** Valid JSON string handles carry private Lisp-property leases to their compact shared-default batch (`O(backends)` state for Tailwind) so live Eglot/Corfu candidates survive fallback-cache eviction, GC, and `didChange`; copied strings fall back to the bounded cache, while binding the lease to the exact document record defeats close/reopen ABA.
- **Deferred-work timer rearm and replacement:** The queue timer rearms *before* running its callback so successive chunks advance inside synchronous JSON-RPC process waits, and a non-local exit replaces the timer object so Emacs does not leave it marked as triggered.
- **Incremental retirement barrier and commit-after-dispatch:** Optional-backend retirement completes source removal before client retraction so Eglot never sees a half-retired backend; retraction/reset queue heads commit only after their dispatcher returns so errors or `quit` retry idempotently with exponential backoff.
- **Remote TRAMP marker skip:** Remote projects skip directory-listing marker discovery to avoid triggering full-directory TRAMP transfers during synchronous contact resolution.
- **Idempotent terminal transitions:** Even in single-threaded Emacs, cancellation, timeout, process sentinel exit, and a late reply can queue adjacent in one event loop, requiring every terminal transition to be idempotent.
