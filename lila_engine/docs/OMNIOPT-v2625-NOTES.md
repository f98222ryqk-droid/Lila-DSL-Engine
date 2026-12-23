# v2.62.5 — zero-malloc hot loops + interned ops

| surface | before | after |
|---|---|---|
| scalar interpreter Op/Call/Helper | fresh Vec<u64> per executed instruction | reusable env buffer (0 allocs) |
| packed interpreter helpers/prims | Vec<[u64;8]> + Vec<u64> per lane per instr (~9 allocs) | reusable lane+scalar buffers (0 allocs) |
| Instr clones (op name) | String allocation per clone | Arc<str> — refcount bump |
| cache_key canonical text | fresh ~1.5 KB String per probe (2 probes/run) | reused thread-local buffer (keys byte-identical) |
| stratified battery | rebuilt per stage1_stratified call | Arc share per (width, frame, count) |
| --proof witness envs | 2 envs + 6 plane clones PER tuple | 2 pooled envs + shared planes |
