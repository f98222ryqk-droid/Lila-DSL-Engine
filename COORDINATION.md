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
| C7b | agent/C7b | Agent-C | IN_PROGRESS | lila_engine/runtime/src/world_stream.zig, lila_engine/runtime/src/world_stream_fixture.zig, lila_engine/runtime/src/probe_world_stream.zig, lila_engine/runtime/src/asset.zig, lila_engine/runtime/src/engine.zig, lila_engine/scripts/test_C7b_stream_wire.sh, lila_engine/docs/WORLD_STREAM_C7B.md, lila_engine/WORKLOG.md, lila_engine/BACKLOG.md |
| F6c | agent/F6c | Agent-A | IN_PROGRESS | lila_engine/spec/render_spec.toml, lila_engine/compiler/src/checker/expr.rs, lila_engine/compiler/src/codegen.rs, lila_engine/compiler/src/opt/cbackend.rs, lila_engine/compiler/src/opt/llvm_backend.rs, lila_engine/runtime/src/core.zig, lila_engine/runtime/src/ddmath.zig, lila_engine/runtime/src/vm.zig, lila_engine/runtime/src/lila_aot_bridge.zig, lila_engine/runtime/src/lila_aot_runtime.h, lila_engine/runtime/src/gen_spec_registry.zig, lila_engine/compiler/src/gen_opcodes.rs, lila_engine/compiler/src/gen_spec_registry.rs, lila_engine/compiler/src/gen_spec_gates.rs, lila_engine/runtime/src/gen_gates.zig, lila_engine/runtime/src/gen_host_abi.zig, lila_engine/scripts/test_F6c_dd_fixed.sh, lila_engine/tests/dd/F6c*, lila_engine/docs/DD_FIXED_F6C.md |
