# COORDINATION.md — lock table

Rules are in `AGENTS.md`. One row per active slice.

Claim format (one row, same fields everywhere):

```
<slice-id> | agent/<slice-id> | <Agent-A|Agent-B|Agent-C> | IN_PROGRESS | <files/globs>
```

- Add the row on `main` before you start coding.
- Status values: `IN_PROGRESS` (coding), `REVIEW` (pull request open).
- Agent A removes the row when the slice is merged, and marks the slice `[x]` in
  `BACKLOG.md`. On the self-merge fast path, the merging agent removes its own row.
- Never edit a file claimed by another `IN_PROGRESS` or `REVIEW` row.

| Slice | Branch | Agent | Status | Locked Files |
|---|---|---|---|---|
| E10.2c | agent/E10.2c | Agent-A | DONE | lila_engine/compiler/src/lib.rs, lila_engine/tests/e10/repair_build_cap.lila, lila_engine/scripts/test_e10_2c.sh, lila_engine/docs/E9_VDG.md, lila_engine/WORKLOG.md, COORDINATION.md |
| E10.3a | agent/E10.3a | Agent-A | DONE | lila_engine/runtime/src/q32_fast.zig, lila_engine/runtime/src/q32_fast_probe.zig, lila_engine/scripts/test_e10_3a.sh, lila_engine/docs/Q32_FAST_E10_3A.md, lila_engine/WORKLOG.md, COORDINATION.md |
| E10.3b | agent/E10.3b | Agent-A | DONE | lila_engine/compiler/src/opt/q32_storage.rs, lila_engine/compiler/src/opt/mod.rs, lila_engine/compiler/examples/e10_3b_probe.rs, lila_engine/scripts/test_e10_3b.sh, lila_engine/docs/Q32_STORAGE_E10_3B.md, lila_engine/WORKLOG.md, COORDINATION.md |
| E10.3c | agent/E10.3c | Agent-A | DONE | lila_engine/spec/render_spec.toml, lila_engine/compiler/build.rs, lila_engine/compiler/src/libyte.rs, lila_engine/compiler/src/lib.rs, lila_engine/compiler/src/disasm.rs, lila_engine/compiler/src/main.rs, lila_engine/runtime/src/loader.zig, lila_engine/compiler/examples/e10_3c_probe.rs, lila_engine/scripts/test_e10_3c.sh, lila_engine/docs/WIRE_V21_E10_3C.md, lila_engine/WORKLOG.md, COORDINATION.md |
| E10.4 | agent/E10.4 | Agent-A | DONE | lila_engine/runtime/src/math_kernels.zig, lila_engine/runtime/src/e10_4_probe.zig, lila_engine/scripts/test_e10_4.sh, lila_engine/docs/MATH_KERNELS_E10_4.md, lila_engine/WORKLOG.md, COORDINATION.md |
| E10.4b | agent/E10.4b | Agent-A | IN_PROGRESS | lila_engine/runtime/src/dom_js.zig, lila_engine/runtime/src/wasm_domjs.zig, lila_engine/runtime/src/engine_config.zig, lila_engine/scripts/engine_profiles.sh, lila_engine/scripts/build_web_js_wasm.sh, lila_engine/scripts/wasm_aot_build.py, lila_engine/scripts/e10_4b_probe.mjs, lila_engine/scripts/e10_4b_framediff.mjs, lila_engine/scripts/test_e10_4b.sh, lila_engine/web/js_cart.html, lila_engine/web/js_cart_ssa.html, lila_engine/web/lila_domjs_glreal_fastmath.wasm, lila_engine/web/lila_domjs_ssa_fastmath.wasm, lila_engine/docs/MATH_KERNELS_E10_4.md, lila_engine/docs/MATH_KERNELS_E10_4B.md, lila_engine/WORKLOG.md, COORDINATION.md |
