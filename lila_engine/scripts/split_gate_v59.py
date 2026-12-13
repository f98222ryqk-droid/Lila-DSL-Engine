#!/usr/bin/env python3
"""split_gate_v59.py — the wall-clock split of verify_web.sh (the v46
splitter re-derived for the v59 gate; the provenance tool).

WHY: this 2-core/4GB box cannot hold the ~18-min web gate inside the
10-min tool ceiling, and the sandbox kills setsid'd background processes
at tool-call teardown (the v44 keepalive-probe lesson). The honest
solution is a WALL-CLOCK SPLIT of ONE gate run: sed-extracted
byte-identical stage scripts, each stage the gate's own lines, with a
COVERAGE PROOF that the concatenation of the stages' executable lines
equals the gate's executable lines exactly (no missing, no reordered,
no invented).

THE SPLIT (the v46 boundaries, re-derived against the v59 gate — v59
added the crate pak/cart/expectations lines to s1a and the ML/MB
multi-mesh legs + the ML determinism to s2):
  s1a  1..249    prelude + builds + fixture/instrument + the flat refs
                 (the WORK wipe lives HERE and ONLY here — state creation;
                 v52: + the quilt pak/cart + quilt_expectations.json;
                 v59: + the crate pak/cart + crate_expectations.json)
  s1b  250..423  the v37 tex leg + the v40 additive leg (CPU refs)
  s1c  424..525  the v42 PGX leg + the native cross-tier hashes
  s2   526..end  the HTTP server + the 25 main legs + the 5 v52 pak
                 viewport legs + the 2 v59 multi-mesh legs + determinism
                 (incl. QP_f1 + ML_f1) + verdict

(The HTTP server and every chromium leg must share ONE stage — the
sandbox kills background processes at tool-call teardown, the v44 law.)

RULES (the v44/v45/v46 lessons, enforced by the asserts below):
  * stage scripts MUST live in lila/scripts/ — the gate's ROOT is
    BASH_SOURCE-relative; /tmp and scripts/gate_stages/ both break it;
  * bash functions do not survive across processes — every stage that
    calls gen_ref re-includes the function body in its INJECTED PRELUDE
    (sentinel-marked, verbatim from the gate, excluded from the coverage
    proof);
  * the WORK wipe (rm -rf) rides s1a only — later stages consume state;
  * each stage re-inits PASS/FAIL and the verdict stays in s2.

Usage:  python3 scripts/split_gate_v59.py        # writes v59_s{1a,1b,1c,2}.sh
        python3 scripts/split_gate_v59.py --run  # split, then run 1a..2 in order
"""

import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
GATE = os.path.join(HERE, "verify_web.sh")

BOUNDS = [(1, 249, "v59_s1a.sh"), (250, 423, "v59_s1b.sh"),
          (424, 525, "v59_s1c.sh"), (526, 10 ** 9, "v59_s2.sh")]

PRELUDE_BEGIN = "# ---- INJECTED PRELUDE (v59 split; not gate lines) ----"
PRELUDE_END = "# ---- END INJECTED PRELUDE ----"

# the shared toolchain/state re-establishment (verbatim semantics of the
# gate's own prelude, minus the wipes)
TOOLCHAIN = f"""{PRELUDE_BEGIN}
set -uo pipefail
ROOT="$(cd "$(dirname "${{BASH_SOURCE[0]}}")/.." && pwd)"
cd "$ROOT"
if [ -n "${{ZIG:-}}" ]; then :
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)"
elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"
else ZIG=/home/z/tools/zig-x86_64-linux-0.16.0/zig; fi
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || {{ echo "web gate: FAIL — build lilac first (cargo build --release)"; exit 1; }}
WORK=/tmp/webgate
PASS=0; FAIL=0
GATE_CART=web_probe.libyte
export LILA_NO_THREADS=1
"""

# gen_ref re-included verbatim where a stage calls it (bash functions do
# not persist across processes — the v44 lesson)
GEN_REF = """gen_ref() {  # $1 = out-name, $2 = ENGINE frame F (dumps at loop index F-1 = engine frame F), $3... = runner knobs
  local name=$1 frames=$2; shift 2
  local d="$WORK/$name"
  mkdir -p "$d"
  cp "$WORK/$GATE_CART" "$d/game.libyte"
  ( cd "$d" && "$ROOT/runtime/runner" game.libyte --frames "$frames" "$@" ) > /dev/null 2>&1
  # loop index F-1 is dumped AFTER F engine.frame() calls = engine frame F
  local png="$d/frame_$(printf '%04d' $((frames - 1))).png"
  [ -f "$png" ] || { echo "FAIL: reference $name ($png missing)"; return 1; }
  python3 - "$png" "$ROOT/web/gate/$name.raw" << 'PYEOF'
import sys
sys.path.insert(0, "scripts")   # verify_web.sh runs from the repo root
from pngpeek import decode_png
w, h, fb = decode_png(sys.argv[1])
open(sys.argv[2], "wb").write(bytes(fb))
PYEOF
}
"""

# s2 also needs the browser resolution loop (its legs + determinism drive
# chromium) — verbatim from the gate, minus nothing
CHROME_BLOCK = """CHROME=""
for c in "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux64/chrome \\
         "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux/chrome \\
         /usr/bin/chromium /usr/bin/chromium-browser /usr/bin/google-chrome; do
  if [ -x "$c" ]; then CHROME="$c"; break; fi
done
if [ -z "$CHROME" ]; then
  echo "web gate: SKIP — no chromium found (playwright cache or system)"
  exit 3   # the verify_gpu.sh SKIP convention: loud, never a silent pass
fi
"""

# s2 also re-derives the NATIVE_* cross-tier hashes (bash variables do not
# survive across processes; the originals live in s1c — re-included
# VERBATIM: the gate's section-4 lines, extracted at split time)
def native_hashes_block() -> str:
    with open(GATE) as f:
        lines = f.read().splitlines()
    # 0-based [487:525] = gate lines 488..525 (section 4, v59-shifted)
    return "\n".join(lines[487:525]) + "\n"


def is_executable(line: str) -> bool:
    s = line.strip()
    return bool(s) and not s.startswith("#")


def main():
    gate_lines = open(GATE).read().splitlines()
    stages = {}
    for i, (lo, hi, name) in enumerate(BOUNDS):
        chunk = gate_lines[lo - 1:hi]
        if i == 0:
            body = "\n".join(chunk) + "\n"
        else:
            prelude = TOOLCHAIN
            if name in ("v59_s1b.sh", "v59_s1c.sh"):
                prelude += GEN_REF
            if name == "v59_s2.sh":
                prelude += CHROME_BLOCK
                prelude += native_hashes_block()
            prelude += PRELUDE_END + "\n"
            body = prelude + "\n".join(chunk) + "\n"
        path = os.path.join(HERE, name)
        with open(path, "w") as f:
            f.write(body)
        os.chmod(path, 0o755)
        stages[name] = body

    # ---- THE COVERAGE PROOF ----
    # every stage's executable lines OUTSIDE the injected prelude, in file
    # order, concatenated across stages, must equal the gate's executable
    # lines exactly: no missing line, no reorder, nothing invented.
    covered = []
    for _, _, name in BOUNDS:
        in_prelude = False
        for ln in stages[name].splitlines():
            if ln.strip() == PRELUDE_BEGIN:
                in_prelude = True
                continue
            if ln.strip() == PRELUDE_END:
                in_prelude = False
                continue
            if in_prelude:
                continue
            if is_executable(ln):
                covered.append(ln)
    gate_exec = [ln for ln in gate_lines if is_executable(ln)]
    if covered != gate_exec:
        for i, (a, b) in enumerate(zip(covered, gate_exec)):
            if a != b:
                print(f"COVERAGE DIVERGES at exec line {i}:\n  stage: {a}\n  gate:  {b}")
                sys.exit(1)
        print(f"COVERAGE LENGTH MISMATCH: stages {len(covered)} vs gate {len(gate_exec)}")
        sys.exit(1)
    print(f"coverage proof: {len(covered)} executable lines, order-exact, "
          f"4 stages over the {len(gate_lines)}-line gate")

    if "--run" in sys.argv:
        for _, _, name in BOUNDS:
            print(f"\n===== running {name} =====", flush=True)
            rc = subprocess.call(["bash", os.path.join(HERE, name)])
            if rc != 0:
                print(f"{name} FAILED rc={rc}")
                sys.exit(rc)
        print("\nALL FOUR STAGES GREEN")


if __name__ == "__main__":
    main()
