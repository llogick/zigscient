# pool/ — interned-value infrastructure

The InternPool-based infrastructure shared across the analysis backend:

- `InternPool.zig` — the interned-value pool (the load-bearing type; used by
  `analysis/Asta.zig`, `analysis/Aira.zig`, `features/*`, and the analysis
  test harness).
- `string_pool.zig` — string interning used by the pool.
- `segmented_list.zig` — fast string-table used by the pool.
- `error_msg.zig` — error-set message formatting used by `Asta.zig`.
- `completions.zig` — pool-based completions (future work; the LSP-facing
  implementation lives in `features/completions.zig`).
- `degibberish.zig` — human-readable type descriptions (future work).
- `pool.zig` — the facade that `components.zig` exports as `ls_kit.asta`.
