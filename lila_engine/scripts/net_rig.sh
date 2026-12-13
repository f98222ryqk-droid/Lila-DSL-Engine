#!/usr/bin/env bash
# =============================================================================
# net_rig.sh — the lilanet_udp two-box rig (actually runs the socket layer)
# =============================================================================
# Builds the engine shared lib (zig) + the UDP rollback client (cc), then
# launches THREE real peers over UDP loopback on demo17.libyte. Each peer
# simulates the full rollback protocol for real: hello join, input
# broadcast, commit boundary, hash gossip. The pass/fail gate is the
# client's own referee: every committed frame's hash must match BOTH other
# peers' gossip for that frame (determinism, deployed) — any divergence
# exits non-zero and the rig fails.
#
# usage: scripts/net_rig.sh            (from the v23 root)
# =============================================================================

set -u
cd "$(dirname "$0")/.."

# locate zig: PATH first, then the usual local install
ZIG_BIN="$(command -v zig || true)"
if [[ -z $ZIG_BIN ]]; then
    for c in "$HOME/.local/zig/zig" "$HOME/.local/zig"*/zig; do
        [[ -x $c ]] && { ZIG_BIN="$c"; break; }
    done
fi
[[ -n $ZIG_BIN ]] || { echo "rig: zig not found (set PATH or install to ~/.local/zig)"; exit 1; }

OUT=/tmp/lila_netrig
rm -rf "$OUT"; mkdir -p "$OUT"

echo "== net rig: building =="
"$ZIG_BIN" build-lib runtime/src/lila_c.zig -dynamic -O ReleaseFast -lc \
    -femit-bin="$OUT/liblila_c.so" || { echo "rig: engine lib build FAILED"; exit 1; }
cc -O2 hosting/net/lilanet_udp.c -o "$OUT/lilanet_udp" \
   -Ihosting/include -L"$OUT" -llila_c -Wl,-rpath,"$OUT" -lm \
   || { echo "rig: client build FAILED"; exit 1; }

CART=demo/demo17.libyte
[[ -f $CART ]] || { echo "rig: missing $CART"; exit 1; }

echo "== net rig: 3 peers, UDP loopback, 3600 frames =="
"$OUT/lilanet_udp" "$CART" 19700 0 127.0.0.1:19701 127.0.0.1:19702 >"$OUT/p0.log" 2>&1 &
P0=$!
"$OUT/lilanet_udp" "$CART" 19701 1 127.0.0.1:19700 127.0.0.1:19702 >"$OUT/p1.log" 2>&1 &
P1=$!
"$OUT/lilanet_udp" "$CART" 19702 2 127.0.0.1:19700 127.0.0.1:19701 >"$OUT/p2.log" 2>&1 &
P2=$!

rc=0
wait $P0 || rc=1
wait $P1 || rc=1
wait $P2 || rc=1

for f in 0 1 2; do
    echo "---- peer $f ----"
    grep -E "peers:|predicted|rollbacks:|divergences|whole run|never joined" "$OUT/p$f.log"
done

if grep -q "DIVERGENCE" "$OUT"/p*.log; then
    echo "NET RIG FAILED: hash-gossip divergence"; exit 1
fi
if [[ $rc -ne 0 ]]; then
    echo "NET RIG FAILED: a peer exited non-zero"; exit 1
fi
echo "NET RIG PASS: 3 peers, 0 divergences, hash gossip clean"
