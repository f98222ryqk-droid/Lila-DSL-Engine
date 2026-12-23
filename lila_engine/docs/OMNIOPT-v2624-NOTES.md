# v2.62.4 — the memory/bandwidth pass (measured)

| surface | before | after |
|---|---|---|
| per-env plane copies | 3 planes × 8 B/lane × 64 cloned per env (≈1.2 MB memcpy/battery) | `Arc<[u64]>` shares — 0 copies |
| env allocations | 128 envs per stage-1 battery | 2 pooled envs (`reset()`) |
| tuple battery builds | up to 4 per run (stage1 packed + scalar + fast_tuples + packed_equiv) | 1 Arc share per (width, frame) |
| cache record | 208 B (two full strings) | 24 B head + winner (~71 B on disk measured) |
| cache reads per process | 2 full file reads (2.4b probe + funnel) | 1 (thread-local shadow) |
| dup appends | re-verdict re-appended the record | never (disk_keys ledger) |
| legacy GFX6 file | read forever | read once, compacted to GFX7 |
