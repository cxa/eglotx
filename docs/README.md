# Eglotx documentation

| Document | Authority and audience |
| --- | --- |
| [`../README.md`](../README.md) | Installation, first use, the product model, and operational troubleshooting. |
| [`api.md`](api.md) | Public Emacs Lisp functions, backend descriptors, customization variables, and the optional Eglot adapter. |
| [`presets.md`](presets.md) | Current bundled contact catalog, exact discovery policy, executable precedence, and deliberate exclusions. |
| [`spec.md`](spec.md) | Design priorities, preset selection policy, and non-goals. |
| [`architecture.md`](architecture.md) | Process topology, preset boundary exception, and non-obvious design rationales. |
| [`releasing.md`](releasing.md) | Maintainer checklist for versioning, tagging, pushing, and creating a GitHub release. |
| [`validation.md`](validation.md) | Operational, runtime, and security checklist for live server checks. |
| [`../CHANGELOG.md`](../CHANGELOG.md) | User-visible changes by release; not a second feature specification. |
| [`research/`](research/) | Dated, source-linked decision inputs; historical unless promoted into `presets.md` or code. |

When documents disagree, public Elisp docstrings and current code define what the package accepts, `presets.md` defines current recipe policy, and `test/*.el` defines verified behavior. Update code, tests, and affected docs in the same change. Preserve historical claims in `research/` and add a status note pointing to current behavior.
