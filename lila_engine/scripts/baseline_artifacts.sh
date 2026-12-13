#!/usr/bin/env bash
# baseline_artifacts.sh — record reference movies from a runner binary into a dir.
# Usage: baseline_artifacts.sh <runner> <outdir>
set -uo pipefail
RUN="$1"; OUT="$2"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$OUT"
cd "$ROOT"

CARTS="demo/demo.libyte demo/demo17.libyte demo/demo19.libyte demo/demo20.libyte demo/bench19.libyte demo/bench_f32.libyte demo/bench_f64.libyte demo/showcase.libyte demo/voidrunner.libyte demo/diff_spat.libyte demo/diff_tbl.libyte demo/diff_loc.libyte demo/diff_f64.libyte demo/mesh_demo.libyte demo/mesh_skin.libyte demo/mesh_tex.libyte demo/micro.libyte demo/delay.libyte demo/table_f64.libyte demo/web_probe.libyte demo/asset_showcase.libyte demo/stress_v24_pair.libyte demo/stress_v24_pair2048.libyte demo/stress_v24_move.libyte demo/stress_v24_move2048.libyte"

n=0
for cart in $CARTS; do
  [ -f "$cart" ] || continue
  name=$(basename "$cart" .libyte)
  if "$RUN" "$cart" --frames 300 --record "$OUT/${name}.lir" >/dev/null 2>&1; then
    n=$((n+1))
  fi
done
( cd "$OUT" && sha256sum *.lir > SHA256SUMS )
echo "recorded $n movies in $OUT"
