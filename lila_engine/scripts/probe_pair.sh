#!/usr/bin/env bash
# probe_pair.sh — build the v30 pair-scan wall probe (probe_pair.zig) at a
# profile, with the same config lifecycle build_engine.sh owns (write config
# -> build -> restore committed defaults). The probe ARMS spatial.zig's
# comptime-gated counters (root SPAT_STATS); shipping builds are untouched.
#
# Usage:  scripts/probe_pair.sh [profile]      # default: huge (pair4096)
#         build/probe_pair demo/stress_v24_pair4096.libyte 170 300
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/scripts/engine_profiles.sh"

PROFILE="${1:-huge}"
CFG="$ROOT/runtime/src/engine_config.zig"
ZIG="${ZIG:-$HOME/.local/zig/zig}"

mkdir -p "$ROOT/build"
cd "$ROOT/runtime"
cp "$CFG" "$CFG.probe.bak"
trap 'cp "$CFG.probe.bak" "$CFG"; rm -f "$CFG.probe.bak"' EXIT
load_profile "$PROFILE"
engine_write_config "$PROFILE" "$CFG"
"$ZIG" build-exe src/probe_pair.zig -O ReleaseSafe -lc \
    -femit-bin="$ROOT/build/probe_pair"
echo "built build/probe_pair (profile: $PROFILE; engine_config.zig restored)"
