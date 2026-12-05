# Coding standards

Eglotx is latency-sensitive infrastructure. Preserve these rules when editing:

1. Process filters and JSON-RPC callbacks do bounded work; defer heavy traversal or aggregation to the facade FIFO.
2. Request completion, cancellation, timeout, and process failure share one idempotent cleanup path; every timer and table entry has an explicit owner.
3. Order merged results by descending priority then declaration order, never callback arrival order.
4. Never mutate a JSON object owned by Eglot or another backend; path-copy only changed paths and avoid whole-payload copies on hot paths.
5. Diagnostic or benchmark code must not alter protocol timing when disabled.
6. LSP capability combination is method-specific; never substitute generic deep merge for an explicit rule.
7. Test observable behavior through the facade with fake LSP processes; add pure-helper tests only when the protocol seam makes an edge case impractical.
8. Keep `eglotx.el` free of language- or server-specific policy; place new ecosystem rules in optional modules.
