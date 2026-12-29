# AGENTS.md — rules for every agent on Lila-DSL-Engine

Engine root: `lila_engine/`. Repo root holds this file. Read this file first, every
session.

From December 29, 2026 to January 4, 2027 three agents work in parallel:

- **Agent A** — Lane A, Lead Architect, PR Gatekeeper, Lane A engineer.
- **Agent B** — Lane B.
- **Agent C** — Lane C.

The work queue for each lane is in `BACKLOG.md`. File locks are in `COORDINATION.md`.

## 1. Branch and claim

1. Never push code directly to `main`. Branch `agent/<slice-id>` from an up-to-date
   `origin/main`.
2. Claim before coding. Add a row to the lock table in `COORDINATION.md` on `main`:

   ```
   <slice-id> | agent/<slice-id> | <Agent-A|Agent-B|Agent-C> | IN_PROGRESS | <files/globs>
   ```

   One row, pipe separated. Put every file or folder glob you will edit in the last
   field.
3. Exclusive locks. Never edit a file that another `IN_PROGRESS` row already claims.
   If a slice needs a locked file, wait for the row to clear or pick another slice.
4. Rebase on current `origin/main` before you open or update a pull request:
   `git fetch origin main && git rebase origin/main`.

## 2. Reserved extended opcode windows

Extended opcodes use the `0xFE` prefix. Each agent owns one window and never writes
into another lane's window.

- Agent A (Lane A): `0xFE20–0xFE3F`
- Agent B (Lane B): `0xFE40–0xFE5F`
- Agent C (Lane C): `0xFE60–0xFE7F`

New opcodes and ABI changes go through `lila_engine/spec/render_spec.toml` plus
`cargo build`. Never hand-edit generated files. Generated WGSL must pass naga.

## 3. Commit and gate rules

1. One atomic commit per slice. Squash your branch to one commit before you open the
   pull request.
2. Every new gate is `lila_engine/scripts/test_<slice-id>.sh` and must have a working
   `--sabotage` leg. The gate with `--sabotage` breaks the code on purpose, proves the
   break landed in the output, and exits non-zero. Without `--sabotage` it exits 0.
3. Never touch `goldens_*.sha256` or prebuilt binaries (`*.wasm`,
   `lila_engine/runtime/runner`, compiler build output). Zero drift: existing golden
   hashes must not change.
4. Read before editing: `lila_engine/STATE.md`, `lila_engine/WORKLOG.md`,
   `lila_engine/docs/MOSAIC.md`, `lila_engine/docs/ENGINE_MAP.md`.
5. Run this battery from the repo root before you open the pull request:

   ```
   (cd lila_engine/compiler && cargo test --release)
   bash lila_engine/scripts/test_state_gate.sh      # 90/90 hashes, 9/9 snapshots
   bash lila_engine/scripts/test_fp_rules.sh
   bash lila_engine/scripts/render_gate.sh --strict
   bash lila_engine/scripts/freeze_goldens.sh --check
   bash lila_engine/scripts/test_<slice-id>.sh
   bash lila_engine/scripts/test_<slice-id>.sh --sabotage   # must exit non-zero
   ```

6. Never weaken an existing gate or edit a gate's text assertions to make it pass.
   Changing an existing gate script needs `--allow-gate-fix` on the accept command and
   a reason in the pull request. Never fake or estimate a number.
7. LILA-SSA stays strictly f32 by default. Surgical f64 promotion only for
   transform/matrix accumulators, rounded back to f32 at the WebGL boundary.
8. A game that does not use a subsystem must not link it. When a slice touches the
   runtime, report Wasm size with the feature on and with it off.
9. 3-strike rule. After three failed verification attempts on one approach: run
   `git reset --hard`, log the exact failure metrics in `lila_engine/WORKLOG.md`,
   clear your row in `COORDINATION.md`, and move to the next slice.
10. Conservative choice wins. Log every decision in `lila_engine/WORKLOG.md`.

## 4. Pull request and accept

1. Push only your branch: `git push origin agent/<slice-id>` (never force).
2. Open a pull request into `main`. The body is your report: what changed, one line
   per root cause and fix, every gate number, each sabotage leg and what it proved,
   Wasm size off/on/delta, what is not verified, what you need from Sanad.
3. Agent A reads the pull request and runs:

   ```
   bash lila_engine/scripts/agent_accept.sh agent/<slice-id> lila_engine/scripts/test_<slice-id>.sh
   ```

4. **ACCEPT**: Agent A marks the slice `[x]` in `BACKLOG.md`, removes the lock row in
   `COORDINATION.md` on `main`, and deletes the branch.
5. **REJECT**: Agent A comments on the pull request with the exact failing check and
   error. Fix it on your own branch and push again. Do not force-push.
6. Never rewrite another agent's branch. Never merge your own pull request.

## 5. New platform, first run

1. Read `AGENTS.md`, `COORDINATION.md`, `BACKLOG.md`.
2. Pick an unblocked `[ ]` slice from your lane whose files are not locked.
3. Claim it on `main`, branch `agent/<slice-id>`, do the work, open the pull request.
