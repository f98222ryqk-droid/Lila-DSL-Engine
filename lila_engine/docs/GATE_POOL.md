# C6 — cross-platform gate worker pool

`lila_engine/scripts/gate_pool.mjs` runs the gate battery with Node.js only.
It replaces the bash-only worker pool for Linux, macOS and Windows (with
`bash` on `PATH`, for example Git Bash on Windows).

## One command

```bash
node scripts/gate_pool.mjs [options] [gate ...]
```

The gate scripts still run with `bash` from the engine root. The pool itself
uses Node timers, `child_process.spawn`, `fs` and `os.cpus()`; it does not use
`mapfile`, `wait -n`, `nproc`, GNU `timeout` or `date +%s%3N`.

Useful forms:

```bash
node scripts/gate_pool.mjs --list
node scripts/gate_pool.mjs --filter 'test_v3|test_C6' --jobs 2
node scripts/gate_pool.mjs --out build/gates/local --json build/gates/local/summary.json
```

Options: `--dir`, `--jobs`, `--timeout`, `--filter`, `--out`, `--json`,
`--exclusive`, `--list`, `--fail-fast`, `--help`.

Default gate discovery is the same battery set as `run_gates.sh`
(`test_*.sh`, `v*_negtest.sh`, `v59_s*.sh`, `render_gate.sh`, `run_diff.sh`,
`verify.sh`, `verify_web.sh`, `freeze_goldens.sh`). Source-mutating gates
(`test_lsp.sh`, `test_mosaic_hdrp.sh`, `render_gate.sh`) run one at a time;
the rest run in a bounded worker pool.

## Machine-readable summary

The JSON file (`--json`, default `<out>/summary.json`) has:

```json
{
  "schema": 1,
  "platform": "linux",
  "arch": "x64",
  "node": "v24.x",
  "shell": "bash",
  "jobs": 4,
  "timeout_s": 1800,
  "duration_ms": 1234,
  "gate_ms_sum": 4567,
  "total": 3,
  "passed": 3,
  "failed": 0,
  "timeout": 0,
  "selected": 3,
  "skipped": 0,
  "gates": [
    {"name": "test_v3.sh", "status": "PASS", "rc": 0, "duration_ms": 820, "log": "/abs/out/logs/test_v3.sh.log"}
  ]
}
```

Per-gate logs go to `<out>/logs/<gate>.log`. `status` is `PASS`, `FAIL` or
`TIMEOUT` (timeout uses `rc=124`). Exit code is 0 only when every selected
gate passes and was executed.

## Gate

`bash scripts/test_C6.sh` runs synthetic gates in a temp directory:

1. normal run: 3/3 PASS, JSON schema, per-gate timings and logs;
2. parallelism: 3 gates sleeping 0.4s with `--jobs 3` finish faster than the
   sum of their measured durations;
3. failure: one gate exits 1, pool exits 1, summary marks `FAIL rc=1`;
4. timeout: `sleep 5` with `--timeout 1` is killed near 1s, `TIMEOUT rc=124`;
5. CLI: `--list`, `--filter`, `--jobs 0` rejected with exit 2.

`bash scripts/test_C6.sh --sabotage` runs a deliberately failing gate as the
subject, proves the pool goes RED with the marker, and exits non-zero.

## Not verified here

The pool ran on Linux x86-64 in this workspace. macOS and Windows execution is
not run here; the code only uses Node core modules and `bash` on `PATH`.
