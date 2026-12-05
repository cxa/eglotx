# Eglotx implementation specification

## Goal

Provide Eglot with an in-process `eglot-lsp-server` multiplexer facade in Emacs Lisp with no external multiplexer runtime, plus an optional preset layer that stays decoupled from the core. Performance and predictable protocol behavior take precedence over broad but ambiguous merging.

Public signatures and customization defaults live in [`api.md`](api.md); exact preset recipes live in [`presets.md`](presets.md); design rationales live in [`architecture.md`](architecture.md); verified runtime behavior is established by `make check`.

## Design policy

- **Preset selection:** Choose one structural primary per recipe and add an optional backend only when both its executable and a documented strong project-intent signal exist. Interchangeable primaries stay alternatives rather than running concurrently; required multi-process stacks are explicit exceptions. `eglotx-presets-disabled-add-ons` suppresses optional add-ons only—replacing a primary or entire recipe requires a user contact ahead of the catalog.
- **Discovery and trust:** Project-local executables take precedence over `PATH` within each recipe's bounded ecosystem paths, respecting local vs remote `PATH`. Discovery never invokes a shell, package manager, config evaluator, or recursive workspace scan, and remote projects skip directory-listing marker discovery.
- **Facade boundaries:** Keep no JSON encode/decode, socket, or subprocess hop between Eglot and the facade. Route unknown methods to the highest-priority eligible live backend instead of inventing a generic merge, and keep unknown static capabilities stricter (primary-only when covering the full cohort). Keep partial-result tokens omitted; keep streaming diagnostics strictly an Eglot-facing projection rather than a child protocol.
- **Remote and failure posture:** Required backend lifecycle failure closes the facade; optional backend failure withdraws only its owned state and degrades without auto-restarting or replaying workspace state. Ordinary request errors follow partial-success policy rather than retiring the backend. Remote projects may supply a custom zero-argument process factory instead of silently falling back to a local process. Normal teardown exit grace is skipped on unrecoverable failure and does not bound arbitrary cleanup callbacks.

## Current non-goals

- Automatically restarting a crashed backend and replaying complete workspace state.
- Acting as a general stdio LSP executable for non-Eglot clients.
- Guessing project-specific server sets inside the facade core.
- Defaulting to Terraform plus TFLint while TFLint performs a complete, non-debounced inspection on every document change.
- Sending Angular external HTML templates through the JS/TS facade before one child process can be shared safely across separate Eglot cohorts.
- Inferring or implementing server-specific private protocols in the core (only an explicitly configured adapter may use the generic bounded directed-request seam).
- Multiplexing `workspace/diagnostic` (document pull diagnostics only).
