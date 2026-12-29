#!/usr/bin/env bash
# agent_accept.sh — accept a slice branch onto main, or say why not.
#
# Usage (from anywhere in a clone with push access to origin):
#   bash lila_engine/scripts/agent_accept.sh <branch> <slice-gate.sh> [--allow-gate-fix] [--dry-run]
#
# <branch> is the agent branch, e.g. agent/v2-fix-gates.
# <slice-gate.sh> is the slice gate: a repo-root path, or a name under
# lila_engine/scripts/.
#
# What it does:
#   1. fetch main and the branch;
#   2. in a throwaway worktree, bring the branch up to date with origin/main
#      (fast-forward when possible, otherwise a merge commit; conflicts fail);
#   3. block edits to goldens_*.sha256 and prebuilt binaries;
#   4. require the branch to hold a lock row for itself in COORDINATION.md;
#   5. refuse edits to existing scripts unless --allow-gate-fix is given;
#   6. from the repo root of the worktree run:
#        (cd lila_engine/compiler && cargo build --release)
#        (cd lila_engine/compiler && cargo test --release)
#        bash lila_engine/scripts/test_state_gate.sh
#        bash lila_engine/scripts/freeze_goldens.sh --check
#        bash <slice-gate.sh>
#   7. require bash <slice-gate.sh> --sabotage to exit non-zero (and not 2, 126, 127);
#   8. push the accepted tree to origin/main, never forced: if main moved while the
#      battery ran, the push is rejected and nothing is lost; run it again.
#
# The worktree is fresh, so it builds its own compiler binary: cargo test does not
# produce compiler/target/release/lilac, and several gates call that binary.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
cd "$ROOT" || exit 2

BRANCH="${1:-}"
SLICE_GATE="${2:-}"
ALLOW_GATE_FIX=0
DRY_RUN=0
shift 2 2>/dev/null || true
for arg in "$@"; do
  case "$arg" in
    --allow-gate-fix) ALLOW_GATE_FIX=1 ;;
    --dry-run) DRY_RUN=1 ;;
    *) echo "ACCEPT FAIL: unknown flag $arg"; exit 2 ;;
  esac
done

if [ -z "$BRANCH" ] || [ -z "$SLICE_GATE" ]; then
  echo "usage: bash lila_engine/scripts/agent_accept.sh <branch> <slice-gate.sh> [--allow-gate-fix] [--dry-run]"
  exit 2
fi

fail() { echo "ACCEPT FAIL: $*"; exit 1; }

git status --porcelain | grep -q . && fail "working tree is dirty"
# Fetch the branch into a real remote-tracking ref so origin/<branch> exists.
git fetch origin main "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH" \
  || fail "cannot fetch main or $BRANCH"
BASE="$(git rev-parse origin/main)"
HEAD_SHA="$(git rev-parse "origin/$BRANCH" 2>/dev/null)" || fail "branch origin/$BRANCH not found"

# 2. throwaway worktree at the branch head, brought up to date with main.
WT="$(mktemp -d)"
git worktree add --detach "$WT" "$HEAD_SHA" >/dev/null 2>&1 || fail "cannot create worktree"
cleanup() { git worktree remove --force "$WT" >/dev/null 2>&1; git worktree prune >/dev/null 2>&1; }
trap cleanup EXIT
if ! git merge-base --is-ancestor "$BASE" "$HEAD_SHA"; then
  git -C "$WT" -c user.name=agent-accept -c user.email=agent-accept@local \
    merge --no-edit "$BASE" >/dev/null 2>&1 \
    || fail "$BRANCH conflicts with origin/main. Rebase on origin/main and push again."
  echo "MERGED: $BRANCH brought up to date with origin/main ($BASE)"
fi
TREE_SHA="$(git -C "$WT" rev-parse HEAD)"

CHANGED="$(git diff --name-only "$BASE" "$TREE_SHA")"
[ -n "$CHANGED" ] || fail "$BRANCH has no changes against main"

# 3. protected paths: golden manifests and prebuilt binaries.
if echo "$CHANGED" | grep -Eq '(^|/)goldens_[^/]*\.sha256$|(^|/)goldens_.*sha256$'; then
  echo "$CHANGED" | grep -E 'goldens_.*sha256$'
  fail "branch edits goldens_*.sha256"
fi
if echo "$CHANGED" | grep -Eq '\.wasm$|^lila_engine/runtime/runner$|^lila_engine/compiler/target/|\.(so|dylib|dll|exe|o|a)$'; then
  echo "$CHANGED" | grep -E '\.wasm$|^lila_engine/runtime/runner$|^lila_engine/compiler/target/|\.(so|dylib|dll|exe|o|a)$'
  fail "branch edits a prebuilt binary"
fi

# 4. claim row in COORDINATION.md (on the branch, or on main if Agent A holds it).
if ! { git show "$TREE_SHA:COORDINATION.md" 2>/dev/null || git show "$HEAD_SHA:COORDINATION.md" 2>/dev/null; } | grep -Fq "| $BRANCH |"; then
  fail "COORDINATION.md has no lock row for $BRANCH"
fi

# 5. edits to existing scripts need --allow-gate-fix.
EXISTING_EDITS=""
while IFS= read -r f; do
  [ -n "$f" ] || continue
  case "$f" in
    lila_engine/scripts/*.sh)
      if git cat-file -e "$BASE:$f" 2>/dev/null; then
        EXISTING_EDITS="$EXISTING_EDITS$f"$'\n'
      fi
      ;;
  esac
done <<EOF
$CHANGED
EOF
if [ -n "$EXISTING_EDITS" ] && [ "$ALLOW_GATE_FIX" -ne 1 ]; then
  printf '%s' "$EXISTING_EDITS"
  fail "branch edits existing scripts. Pass --allow-gate-fix only for a gate fix"
fi

# Resolve the slice gate relative to the repo root.
GATE_REL=""
for cand in "$SLICE_GATE" "lila_engine/scripts/$SLICE_GATE" "lila_engine/$SLICE_GATE"; do
  if git cat-file -e "$TREE_SHA:$cand" 2>/dev/null; then GATE_REL="$cand"; break; fi
done
[ -n "$GATE_REL" ] || fail "slice gate $SLICE_GATE not found on $BRANCH"

# 6. run the battery on the tree that would land.
LOG="$(mktemp -d)"

run_step() {
  # run_step <name> <command...>
  # The name is often a repo path (lila_engine/scripts/test_x.sh); flatten it so
  # the per-step log path has no missing directories.
  local name="$1"; shift
  local safe="${name//\//_}"
  if "$@" >"$LOG/$safe.log" 2>&1; then
    echo "PASS: $name"
    return 0
  fi
  echo "FAIL: $name"
  tail -40 "$LOG/$safe.log"
  return 1
}

cd "$WT" || fail "cannot enter worktree"

# The binary the gates call must exist in this fresh worktree before they run.
run_step "cargo build --release" bash -c 'cd lila_engine/compiler && cargo build --release' || fail "cargo build --release failed"
run_step "cargo test --release" bash -c 'cd lila_engine/compiler && cargo test --release' || fail "cargo test --release failed"
run_step "test_state_gate.sh" bash lila_engine/scripts/test_state_gate.sh || fail "test_state_gate.sh failed"
run_step "freeze_goldens.sh --check" bash lila_engine/scripts/freeze_goldens.sh --check || fail "freeze_goldens.sh --check failed"
run_step "$GATE_REL" bash "$GATE_REL" || fail "$GATE_REL failed"

# 7. sabotage leg must make the gate fail.
bash "$GATE_REL" --sabotage >"$LOG/sabotage.log" 2>&1
SAB_RC=$?
if [ "$SAB_RC" -eq 0 ]; then
  echo "FAIL: $GATE_REL --sabotage exited 0 (the sabotage leg did not fail the gate)"
  tail -20 "$LOG/sabotage.log"
  fail "sabotage leg is vacuous"
fi
if [ "$SAB_RC" -eq 2 ] || [ "$SAB_RC" -eq 126 ] || [ "$SAB_RC" -eq 127 ]; then
  echo "FAIL: $GATE_REL --sabotage exited $SAB_RC (setup or usage error, not a gate failure)"
  tail -20 "$LOG/sabotage.log"
  fail "sabotage leg did not run"
fi
if ! grep -Eiq 'sabotage' "$LOG/sabotage.log"; then
  echo "FAIL: $GATE_REL --sabotage output does not show the sabotage landed"
  tail -20 "$LOG/sabotage.log"
  fail "sabotage output has no proof marker"
fi
echo "PASS: $GATE_REL --sabotage exits non-zero (rc=$SAB_RC, sabotage landed)"

echo "ACCEPT OK: $BRANCH passed every check against $BASE ($TREE_SHA)"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "dry run: origin/main not changed"
  exit 0
fi

# 8. Never force. If main moved while the battery ran, this is rejected and
# nothing is lost: fetch and run the whole check again.
cd "$ROOT" || fail "cannot leave worktree"
if ! git push origin "$TREE_SHA:refs/heads/main"; then
  fail "push to main was rejected (no credentials, or main moved while the gate ran). Nothing changed on main; push the accepted tree with your GitHub tool, then run again if needed."
fi
echo "ACCEPT DONE: origin/main now at $TREE_SHA"
echo "Next: mark the slice [x] in BACKLOG.md, remove its row in COORDINATION.md, delete the branch."
