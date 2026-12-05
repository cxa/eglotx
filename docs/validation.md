# Reliability checks

Operational, runtime, and security checklist before accepting a server change or reporting a live pass. See [presets](presets.md) for configuration and [test projects](../test/projects/README.md) for fixture setup.

## Environment and provenance

- Use an isolated checkout and a fresh output directory; record the commit, source hashes, Emacs, Eglot, jsonrpc, runtime, and server versions, loaded library paths, and actual server PID, arguments, and executable hash. A wrapper version or file extension does not prove which executable or backend ran.
- Check the initialization root on nested packages: use `project-vc-extra-root-markers` with `package.json` when the subpackage must be the root rather than a parent Git root.
- Test the pinned Biome version that accepts the repository configuration rather than upgrading globally; keep intentional capability refusals visible (a rejected legacy Biome registration batch is not watch coverage).
- Keep stdout for protocol frames and send launcher diagnostics to stderr.
- Security: do not execute unfamiliar project scripts or executable configuration during a static LSP probe; record excluded features.
- Record any override to `CORFU_E2E_MAX_SECONDS` explicitly when comparing runs.

## Result and cleanup verification

- Distinguish protocol success from useful feature output; count empty completion, hover, definition, and symbol results separately.
- When probing formatting manually, include an ignored source as a negative control.
- Wait for backend diagnostic publication; UI absence alone does not prove a backend cleared its diagnostics.
- Verify each backend before and after reconnect with the original source, backend set, and configuration.
- Check for residual detached child processes: Eglotx does not guarantee cleanup of arbitrary detached descendants or bound every cleanup callback.
- Preserve failed attempts, return nonzero for failed or incomplete runs, and never overwrite an accepted result with a rerun.

## Explicit limits

- Do not bypass cloud socket restrictions blocking real Biome tests; use an authorized environment.
- Report lifecycle and feature results separately; a partial feature result is not a full pass.
- Record any local Eglot timeout, Svelte generated-symbol, or legacy Biome exit workarounds; Eglotx does not install them. Project-only Python watches can require a server restart after an external library changes.
- LSP checks do not establish that an application builds or its tests pass; historical corpus results do not replace checks on a new commit.
