#!/usr/bin/env bash
# scripts/test_turbo_rush_mosaic.sh — Slice S3 gate for turbo_rush_s3.
#
# Proves the new full-3D turbo_rush cart (turbo_rush/turbo_rush_s3.libyte)
# uses textures, soft PCSS shadows, deterministic 3D audio and the live glyph
# HUD together:
#   - 300 frames at seed 7 twice: identical state hash, pinned; seed 8 differs
#   - build/turbo/preview.png rendered from frame 150, 512x384 PNG, not blank,
#     and frame-150 PPM sha256 pinned
#   - HUD lines decoded from the PPM (95-glyph font) match cart SRAM state at
#     frames 150 and 299 (score, speed, distance, combo from coins)
#   - audio mix WAV hash pinned at a fixed frame, deterministic, non-silent
#     and stereo; --s3-off-audio changes it
#   - texture pixel diff vs --s3-off-textures and shadow pixel diff vs
#     --s3-off-shadows on the road, with the shadow mask moving between frames
#   - four sabotage legs: each prints "SABOTAGE ... landed" and makes the
#     corresponding check fail
#
#   LILA_GATE_TMP=/path/you/own scripts/test_turbo_rush_mosaic.sh
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 2
RUNNER="$ROOT/runtime/runner"
OUT="${LILA_GATE_TMP:-$ROOT/build/turbo_rush_mosaic}"
rm -rf "$OUT"
mkdir -p "$OUT" || exit 2

fail=0
bad() { echo "FAIL: $*"; fail=1; }

[ -x "$RUNNER" ] || { echo "error: no runner at $RUNNER — build the runtime first" >&2; exit 2; }

hash_of() { grep -oE 'state hash: 0x[0-9a-fA-F]+' "$1" | head -1 | cut -d' ' -f3; }

# =====================================================================
# Slice S3: the full 3D feature set in one cart (turbo_rush_s3.libyte)
# Textures + soft PCSS shadows + 3D audio + live glyph HUD.
# The old cart and every old pin above are untouched; this cart calls
# SHADOW_CASTERS/SHADOW_PCSS, which is the opt-in S3 render path.
# =====================================================================
echo
echo "== S3. turbo_rush_s3: textures, soft shadows, 3D audio, live HUD"
CART_S3="$ROOT/turbo_rush/turbo_rush_s3.libyte"
PIN_HASH="0x0B6BC0DFAF30037E"
S3="$OUT/s3"
mkdir -p "$S3"
if [ ! -f "$CART_S3" ]; then
    bad "missing S3 cart $CART_S3"
else
    cat > "$OUT/s3check.py" <<'PYEOF'
import hashlib, re, struct, sys, zlib

PIN_HASH = "0x0B6BC0DFAF30037E"
PIN_PPM150 = "ade6e30475afd77f8c3e4b4bb94a55991a88446bc38819c486aae1ba61d8e016"
PIN_WAV = "c602059cc014b36855282ef9b5bc251824f584bda8ae212915e0e4045354c1d9"

def fail(msg):
    print("FAIL: " + msg)
    sys.exit(1)

def load_ppm(path):
    data = open(path, "rb").read()
    parts = data.split(b"\n", 3)
    if len(parts) != 4 or parts[0] != b"P6":
        fail("%s: not binary P6" % path)
    w, h = map(int, parts[1].split())
    if parts[2] != b"255" or len(parts[3]) != w * h * 3:
        fail("%s: bad PPM payload" % path)
    return w, h, parts[3]

def load_font_rev():
    # Slice 5 moved the shared 95-glyph table to font5x7.zig; engine.glyph5x7
    # delegates to it. Parse the shared table (same 7-row shapes, full check).
    src = open("runtime/src/font5x7.zig").read()
    seg = src[src.index("pub fn glyph5x7"):]
    rev = {}
    for m in re.finditer(r"^\s*('(?:\\.|[^'])'|0x[0-9A-Fa-f]+)\s*=>\s*\.\{([^}]*)\}", seg, re.M):
        lit, rows = m.group(1), m.group(2)
        if lit.startswith("'"):
            body = lit[1:-1]
            ch = {"\\'": "'", "\\\\": "\\"}.get(body, body)
        else:
            ch = chr(int(lit, 16))
        vals = tuple(int(x.strip().replace("0b", ""), 2) for x in rows.split(",") if x.strip())
        if len(vals) == 7:
            rev[vals] = ch
    if len(rev) != 95:
        fail("font has %d shapes, expected 95" % len(rev))
    return rev

def decode_line(px, w, x0, y0, n, rev):
    out = ""
    for k in range(n):
        rows = []
        for r in range(7):
            bits = 0
            for c in range(5):
                x = x0 + k * 6 + c
                y = y0 + r
                o = (y * w + x) * 3
                bits = (bits << 1) | (1 if px[o:o+3] == b"\xff\xff\xff" else 0)
            rows.append(bits)
        out += rev.get(tuple(rows), "?")
    return out.rstrip()

def diff_pts(a, b):
    w, h, A = load_ppm(a)
    w2, h2, B = load_ppm(b)
    if (w, h) != (w2, h2):
        fail("PPM size mismatch")
    pts = []
    for y in range(h):
        for x in range(w):
            o = (y * w + x) * 3
            if A[o:o+3] != B[o:o+3]:
                pts.append((x, y))
    return pts

def roadband(pts):
    return sum(1 for x, y in pts if 140 <= x <= 372 and 180 <= y <= 380)

def stat(pts):
    xs = [p[0] for p in pts]
    ys = [p[1] for p in pts]
    return len(pts), (min(xs), min(ys), max(xs), max(ys)), (sum(xs) / len(xs), sum(ys) / len(ys))

def sha(path):
    return hashlib.sha256(open(path, "rb").read()).hexdigest()

def s3vals(log):
    t = open(log, errors="replace").read()
    m = re.search(r"S3 features=textures,shadows,audio,hud tex_samples=(\d+) tex_tiles=0x([0-9A-Fa-f]+) hud_ink=(\d+) shadow_pcss=(\w+) light_radius_raw=(-?\d+) shadow_casters=(\d+)", t)
    if not m:
        fail("%s: no S3 summary line" % log)
    return {
        "samples": int(m.group(1)), "tiles": int(m.group(2), 16), "ink": int(m.group(3)),
        "pcss": m.group(4), "radius": int(m.group(5)), "casters": int(m.group(6)),
    }

def sram5(path):
    b = open(path, "rb").read()
    if len(b) < 32:
        fail("%s: SRAM too short" % path)
    return struct.unpack_from("<5I", b, 0)

cmd = sys.argv[1]
if cmd == "texture":
    log, base, off = sys.argv[2:5]
    v = s3vals(log)
    if v["tiles"] != 0xFF or v["samples"] < 100000:
        fail("S3 texture summary off: tiles=0x%X samples=%d" % (v["tiles"], v["samples"]))
    pts = diff_pts(base, off)
    n, bbox, c = stat(pts)
    rb = roadband(pts)
    print("   S3 textures: tiles=0x%X samples=%d diff=%d roadband=%d bbox=%s" % (v["tiles"], v["samples"], n, rb, bbox))
    if n < 30000 or rb < 10000:
        fail("texture pixel diff too small: total=%d roadband=%d" % (n, rb))
elif cmd == "shadow":
    onlog, b150, o150, b299, o299 = sys.argv[2:7]
    v = s3vals(onlog)
    if v["pcss"] != "true" or v["radius"] <= 0 or v["casters"] < 1:
        fail("S3 shadow summary off: %s" % v)
    p150 = diff_pts(b150, o150)
    p299 = diff_pts(b299, o299)
    n150, bb150, c150 = stat(p150)
    n299, bb299, c299 = stat(p299)
    r150, r299 = roadband(p150), roadband(p299)
    moved = abs(c150[0] - c299[0]) + abs(c150[1] - c299[1])
    print("   S3 shadows: pcss=true radius_raw=%d casters=%d f150 diff=%d road=%d c=(%.1f,%.1f) f299 diff=%d road=%d c=(%.1f,%.1f) moved=%.1f" % (
        v["radius"], v["casters"], n150, r150, c150[0], c150[1], n299, r299, c299[0], c299[1], moved))
    if n150 < 5000 or r150 < 5000 or n299 < 5000 or r299 < 5000:
        fail("shadow pixel diff too small: f150=%d/%d f299=%d/%d" % (n150, r150, n299, r299))
    if moved < 20.0:
        fail("shadow mask did not move between f150 and f299 (centroid delta %.1f)" % moved)
elif cmd == "hud":
    log, p150, s151, p299, s300, off150 = sys.argv[2:8]
    v = s3vals(log)
    if v["ink"] < 500:
        fail("S3 HUD summary off: hud_ink=%d" % v["ink"])
    rev = load_font_rev()
    vals = []
    for frame, ppm, sram in ((150, p150, s151), (299, p299, s300)):
        sv = sram5(sram)
        score, spd, dist, combo, coins = sv[0] // 256, sv[1] // 256, sv[2] // 256, sv[3], sv[4]
        w, h, px = load_ppm(ppm)
        got = [decode_line(px, w, 8, y0, 18, rev) for y0 in (8, 22, 36, 50)]
        want = ["SPD %03d" % spd, "SCORE %05d" % score, "COMBO x%d" % combo, "DIST %05d" % dist]
        print("   S3 HUD f%d: %s (sram score=%d spd=%d dist=%d combo=%d coins=%d)" % (frame, " | ".join(got), score, spd, dist, combo, coins))
        if got != want:
            fail("HUD mismatch f%d: got %r want %r" % (frame, got, want))
        if combo != min(1 + coins // 3, 9):
            fail("combo %d != 1+coins/3 from cart state (coins=%d)" % (combo, coins))
        vals.append((score, spd, dist, combo))
    if vals[0][:3] == vals[1][:3]:
        fail("HUD values did not change between f150 and f299: %r" % (vals,))
    pts = diff_pts(p150, off150)
    n, bbox, c = stat(pts)
    if n < 200 or bbox[2] >= 120 or bbox[3] >= 80:
        fail("HUD pixel diff vs --s3-off-hud too small or outside HUD: n=%d bbox=%s" % (n, bbox))
    print("   S3 HUD off diff=%d bbox=%s" % (n, bbox))
elif cmd == "audio":
    mix, mix2, off = sys.argv[2:5]
    h = sha(mix)
    h2 = sha(mix2)
    ho = sha(off)
    if h != PIN_WAV or h2 != PIN_WAV:
        fail("audio mix hash moved: got=%s repeat=%s pin=%s" % (h, h2, PIN_WAV))
    if ho == PIN_WAV:
        fail("--s3-off-audio produced the same mix hash as on")
    b = open(mix, "rb").read()
    if len(b) != 352844:
        fail("audio mix size %d != 352844" % len(b))
    d = b[44:]
    frames = len(d) // 4
    nz = 0
    peak = 0
    side = 0
    for i in range(0, len(d), 4):
        l, r = struct.unpack_from("<hh", d, i)
        if l or r:
            nz += 1
        peak = max(peak, abs(l), abs(r))
        side += abs(l - r)
    print("   S3 audio: sha256=%s off_sha256=%s frames=%d nonzero=%d peak=%d stereo_delta=%d" % (h, ho, frames, nz, peak, side))
    if nz < 80000 or peak < 1000 or side < 1000:
        fail("audio mix is silent or mono: nonzero=%d peak=%d stereo_delta=%d" % (nz, peak, side))
elif cmd == "preview":
    ppm, png = sys.argv[2:4]
    if sha(ppm) != PIN_PPM150:
        fail("pinned PPM hash moved: got=%s pin=%s" % (sha(ppm), PIN_PPM150))
    w, h, px = load_ppm(ppm)
    if (w, h) != (512, 384):
        fail("preview PPM size %dx%d" % (w, h))
    if len(set(px[i:i+3] for i in range(0, len(px), 3))) < 100:
        fail("preview PPM is blank/flat")
    pb = open(png, "rb").read()
    if not pb.startswith(b"\x89PNG\r\n\x1a\n"):
        fail("preview is not a PNG")
    pw, ph = struct.unpack(">II", pb[16:24])
    if (pw, ph) != (512, 384) or len(pb) < 4096:
        fail("preview PNG size %dx%d bytes=%d" % (pw, ph, len(pb)))
    print("   S3 preview: %s %dx%d bytes=%d png_sha256=%s ppm_sha256=%s" % (png, pw, ph, len(pb), sha(png), PIN_PPM150))
else:
    fail("unknown s3check command: " + cmd)
PYEOF

    run_s3() { # name args...
        local name="$1"; shift
        rm -rf "$S3/$name"
        mkdir -p "$S3/$name"
        ( cd "$ROOT" && "$RUNNER" "$CART_S3" --boot mosaic --state-hash \
            --ppm-dir "$S3/$name/ppm" --sram "$S3/$name/sram.bin" --mix-wav "$@" ) > "$S3/$name/log.txt" 2>&1
        local rc=$?
        if [ -f "$ROOT/out/mix.wav" ]; then cp "$ROOT/out/mix.wav" "$S3/$name/mix.wav"; fi
        return "$rc"
    }

    echo "   running clean seed 7 (twice) and seed 8, 300 frames..."
    run_s3 base7  --seed 7 --frames 300 || bad "S3 seed 7 run 1 failed"
    run_s3 base7b --seed 7 --frames 300 || bad "S3 seed 7 run 2 failed"
    run_s3 seed8  --seed 8 --frames 300 || bad "S3 seed 8 run failed"
    run_s3 f151   --seed 7 --frames 151 || bad "S3 151-frame HUD-state run failed"
    h7="$(hash_of "$S3/base7/log.txt")"
    h7b="$(hash_of "$S3/base7b/log.txt")"
    h8="$(hash_of "$S3/seed8/log.txt")"
    echo "   S3 state hashes seed7=$h7 seed7b=$h7b seed8=$h8"
    if [ -z "$h7" ] || [ "$h7" != "$h7b" ]; then
        bad "S3 same seed did not give the same state hash ($h7 vs $h7b)"
    fi
    if [ -z "$h8" ] || [ "$h7" = "$h8" ]; then
        bad "S3 seed 7 and seed 8 gave the SAME state hash ($h7)"
    fi
    if [ "$h7" != "$PIN_HASH" ]; then
        bad "S3 seed-7 state hash moved: got=$h7 pin=$PIN_HASH"
    elif [ -n "$h7" ]; then
        echo "   S3 seed-7 300f state hash matches pin $PIN_HASH"
    fi

    echo "   running feature-off and sabotage variants..."
    run_s3 offtex    --seed 7 --frames 300 --s3-off-textures || bad "S3 off-textures run failed"
    run_s3 offshadow --seed 7 --frames 300 --s3-off-shadows  || bad "S3 off-shadows run failed"
    run_s3 offhud    --seed 7 --frames 300 --s3-off-hud      || bad "S3 off-hud run failed"
    run_s3 offaudio  --seed 7 --frames 300 --s3-off-audio    || bad "S3 off-audio run failed"
    run_s3 sabtex    --seed 7 --frames 300 --s3-sabotage-tex     || bad "S3 sabotage-tex run failed"
    run_s3 sabshadow --seed 7 --frames 300 --s3-sabotage-shadow  || bad "S3 sabotage-shadow run failed"
    run_s3 sabhud    --seed 7 --frames 300 --s3-sabotage-hud      || bad "S3 sabotage-hud run failed"
    run_s3 sabaudio  --seed 7 --frames 300 --s3-sabotage-audio    || bad "S3 sabotage-audio run failed"

    mkdir -p "$ROOT/build/turbo"
    python3 - "$S3/base7/ppm/turbo_f0150.ppm" "$ROOT/build/turbo/preview.png" <<'PYEOF'
import struct, sys, zlib
src, dst = sys.argv[1], sys.argv[2]
d = open(src, "rb").read()
parts = d.split(b"\n", 3)
w, h = map(int, parts[1].split())
rgb = parts[3]
raw = b"".join(b"\x00" + rgb[y * w * 3:(y + 1) * w * 3] for y in range(h))
def chunk(t, data):
    c = struct.pack(">I", len(data)) + t + data
    return c + struct.pack(">I", zlib.crc32(t + data) & 0xffffffff)
png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw, 9)) + chunk(b"IEND", b"")
open(dst, "wb").write(png)
PYEOF

    if python3 "$OUT/s3check.py" preview "$S3/base7/ppm/turbo_f0150.ppm" "$ROOT/build/turbo/preview.png"; then
        echo "   S3 preview written: build/turbo/preview.png"
    else
        bad "S3 preview / pinned PPM hash check failed"
    fi
    if python3 "$OUT/s3check.py" texture "$S3/base7/log.txt" "$S3/base7/ppm/turbo_f0150.ppm" "$S3/offtex/ppm/turbo_f0150.ppm"; then :; else
        bad "S3 texture check failed"
    fi
    if python3 "$OUT/s3check.py" shadow "$S3/base7/log.txt" \
        "$S3/base7/ppm/turbo_f0150.ppm" "$S3/offshadow/ppm/turbo_f0150.ppm" \
        "$S3/base7/ppm/turbo_f0299.ppm" "$S3/offshadow/ppm/turbo_f0299.ppm"; then :; else
        bad "S3 shadow check failed"
    fi
    if python3 "$OUT/s3check.py" hud "$S3/base7/log.txt" \
        "$S3/f151/ppm/turbo_f0150.ppm" "$S3/f151/sram.bin" \
        "$S3/base7/ppm/turbo_f0299.ppm" "$S3/base7/sram.bin" \
        "$S3/offhud/ppm/turbo_f0150.ppm"; then :; else
        bad "S3 HUD check failed"
    fi
    if python3 "$OUT/s3check.py" audio "$S3/base7/mix.wav" "$S3/base7b/mix.wav" "$S3/offaudio/mix.wav"; then :; else
        bad "S3 audio check failed"
    fi

    echo "   S3 sabotage legs (each prints landed and breaks its own check):"
    if grep -q '^SABOTAGE s3-textures landed' "$S3/sabtex/log.txt"; then
        grep -m1 '^SABOTAGE s3-textures landed' "$S3/sabtex/log.txt"
        if python3 "$OUT/s3check.py" texture "$S3/sabtex/log.txt" "$S3/sabtex/ppm/turbo_f0150.ppm" "$S3/offtex/ppm/turbo_f0150.ppm" >/dev/null; then
            bad "SABOTAGE s3-textures landed but the texture check still passed"
        else
            echo "   CORRUPT s3-textures: landed, texture check fails"
        fi
    else
        bad "SABOTAGE s3-textures did not print landed"
    fi
    if grep -q '^SABOTAGE s3-shadows landed' "$S3/sabshadow/log.txt"; then
        grep -m1 '^SABOTAGE s3-shadows landed' "$S3/sabshadow/log.txt"
        if python3 "$OUT/s3check.py" shadow "$S3/sabshadow/log.txt" \
            "$S3/sabshadow/ppm/turbo_f0150.ppm" "$S3/offshadow/ppm/turbo_f0150.ppm" \
            "$S3/sabshadow/ppm/turbo_f0299.ppm" "$S3/offshadow/ppm/turbo_f0299.ppm" >/dev/null; then
            bad "SABOTAGE s3-shadows landed but the shadow check still passed"
        else
            echo "   CORRUPT s3-shadows: landed, shadow check fails"
        fi
    else
        bad "SABOTAGE s3-shadows did not print landed"
    fi
    if grep -q '^SABOTAGE s3-hud landed' "$S3/sabhud/log.txt"; then
        grep -m1 '^SABOTAGE s3-hud landed' "$S3/sabhud/log.txt"
        if python3 "$OUT/s3check.py" hud "$S3/sabhud/log.txt" \
            "$S3/sabhud/ppm/turbo_f0150.ppm" "$S3/f151/sram.bin" \
            "$S3/sabhud/ppm/turbo_f0299.ppm" "$S3/base7/sram.bin" \
            "$S3/sabhud/ppm/turbo_f0150.ppm" >/dev/null; then
            bad "SABOTAGE s3-hud landed but the HUD check still passed"
        else
            echo "   CORRUPT s3-hud: landed, HUD check fails"
        fi
    else
        bad "SABOTAGE s3-hud did not print landed"
    fi
    if grep -q '^SABOTAGE s3-audio landed' "$S3/sabaudio/log.txt"; then
        grep -m1 '^SABOTAGE s3-audio landed' "$S3/sabaudio/log.txt"
        if python3 "$OUT/s3check.py" audio "$S3/sabaudio/mix.wav" "$S3/sabaudio/mix.wav" "$S3/offaudio/mix.wav" >/dev/null; then
            bad "SABOTAGE s3-audio landed but the audio check still passed"
        else
            echo "   CORRUPT s3-audio: landed, audio check fails"
        fi
    else
        bad "SABOTAGE s3-audio did not print landed"
    fi
fi
echo
if [ "$fail" -eq 0 ]; then
echo "PASS: turbo_rush_s3 S3 gate (textures, soft shadows, 3D audio, live HUD, preview, sabotage caught)"
else
echo "FAIL: turbo_rush_s3 S3 gate"
fi
exit "$fail"
