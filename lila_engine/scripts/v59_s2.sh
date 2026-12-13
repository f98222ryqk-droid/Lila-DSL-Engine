# ---- INJECTED PRELUDE (v59 split; not gate lines) ----
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
if [ -n "${ZIG:-}" ]; then :
elif command -v zig >/dev/null 2>&1; then ZIG="$(command -v zig)"
elif [ -x "$HOME/.local/zig/zig" ]; then ZIG="$HOME/.local/zig/zig"
else ZIG=/home/z/tools/zig-x86_64-linux-0.16.0/zig; fi
LILAC="$ROOT/compiler/target/release/lilac"
[ -x "$LILAC" ] || { echo "web gate: FAIL — build lilac first (cargo build --release)"; exit 1; }
WORK=/tmp/webgate
PASS=0; FAIL=0
GATE_CART=web_probe.libyte
export LILA_NO_THREADS=1
CHROME=""
for c in "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux64/chrome \
         "$HOME/.cache/ms-playwright"/chromium-*/chrome-linux/chrome \
         /usr/bin/chromium /usr/bin/chromium-browser /usr/bin/google-chrome; do
  if [ -x "$c" ]; then CHROME="$c"; break; fi
done
if [ -z "$CHROME" ]; then
  echo "web gate: SKIP — no chromium found (playwright cache or system)"
  exit 3   # the verify_gpu.sh SKIP convention: loud, never a silent pass
fi
# ---- 4. the native hashes (cross-tier) ----
cc -O2 -o "$WORK/web_hash_probe" scripts/web_hash_probe.c -ldl || { echo "FAIL: hash probe build"; exit 1; }
NATIVE_A_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 1 k=0 | awk '{print $3}')
NATIVE_A_F4=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 4 k=0 | awk '{print $3}')
NATIVE_B_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 1 k=1 | awk '{print $3}')
NATIVE_C_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 1 k=14 | awk '{print $3}')
NATIVE_E_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 1 k=16 | awk '{print $3}')
NATIVE_E_F4=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 4 k=16 | awk '{print $3}')
NATIVE_F_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe.libyte" 1 k=30 | awk '{print $3}')
NATIVE_T_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=0 | awk '{print $3}')
NATIVE_T_F4=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 4 k=0 | awk '{print $3}')
NATIVE_ADD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_add.libyte" 1 k=0 | awk '{print $3}')
NATIVE_TG_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=16 | awk '{print $3}')
NATIVE_TG_F4=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 4 k=16 | awk '{print $3}')
NATIVE_TGD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=20 | awk '{print $3}')
NATIVE_TD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=4 | awk '{print $3}')
NATIVE_ADDG_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_add.libyte" 1 k=16 | awk '{print $3}')
NATIVE_ADDGD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_add.libyte" 1 k=20 | awk '{print $3}')
NATIVE_ADDD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_add.libyte" 1 k=4 | awk '{print $3}')
NATIVE_PGX_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=0 | awk '{print $3}')
NATIVE_PGXG_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=16 | awk '{print $3}')
NATIVE_PGXGD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=20 | awk '{print $3}')
NATIVE_PGXD_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=4 | awk '{print $3}')
# v43: the dusk/vignette composition states (k=14/30, both carts)
NATIVE_T_C_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=14 | awk '{print $3}')
NATIVE_T_F_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_tex.libyte" 1 k=30 | awk '{print $3}')
NATIVE_PGX_C_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=14 | awk '{print $3}')
NATIVE_PGX_F_F1=$("$WORK/web_hash_probe" "$WORK/liblila_all.so" "$WORK/web_probe_pgx.libyte" 1 k=30 | awk '{print $3}')
[ -n "$NATIVE_A_F1" ] || { echo "FAIL: native hash probe produced nothing"; exit 1; }
[ -n "$NATIVE_T_F1" ] || { echo "FAIL: native hash probe produced nothing (tex)"; exit 1; }
[ -n "$NATIVE_ADD_F1" ] || { echo "FAIL: native hash probe produced nothing (add)"; exit 1; }
[ -n "$NATIVE_TG_F1" ] || { echo "FAIL: native hash probe produced nothing (TG)"; exit 1; }
[ -n "$NATIVE_ADDGD_F1" ] || { echo "FAIL: native hash probe produced nothing (AddGD)"; exit 1; }
[ -n "$NATIVE_PGX_F1" ] || { echo "FAIL: native hash probe produced nothing (PGX)"; exit 1; }
[ -n "$NATIVE_PGXGD_F1" ] || { echo "FAIL: native hash probe produced nothing (PGXGD)"; exit 1; }
[ -n "$NATIVE_T_C_F1" ] || { echo "FAIL: native hash probe produced nothing (T_C)"; exit 1; }
[ -n "$NATIVE_PGX_F_F1" ] || { echo "FAIL: native hash probe produced nothing (PGX_F)"; exit 1; }

# ---- END INJECTED PRELUDE ----
# ---- 5. the HTTP server + the gate runs ----
PORT=$((20000 + RANDOM % 20000))
( cd web && python3 -m http.server "$PORT" > /dev/null 2>&1 & echo $! > "$WORK/server.pid" )
# wait until the port actually answers (a cold python start can take a beat)
for i in $(seq 1 40); do
  if (exec 3<>"/dev/tcp/127.0.0.1/$PORT") 2>/dev/null; then exec 3>&- 3<&-; break; fi
  sleep 0.25
done

run_gate() {  # $1 = cfg, $2 = knobs, $3 = frame, $4 = extra URL params (optional)
  local cfg=$1 knobs=$2 frame=$3 extra=${4:-} out=""
  for attempt in 1 2; do
    out=$(timeout 90 "$CHROME" --headless=new --no-sandbox --disable-gpu \
      --no-proxy-server --enable-unsafe-swiftshader --use-angle=swiftshader \
      --user-data-dir="$WORK/profile-$cfg-$attempt" \
      --virtual-time-budget=20000 --dump-dom \
      "http://127.0.0.1:$PORT/editor.html?gate=$GATE&cfg=$cfg&frame=$frame&knobs=$knobs$extra" \
      2>/dev/null | rg -o 'GATEJSON\{[^"]*"config":"'"$cfg"'".*\}' | head -1 | sed 's/^GATEJSON//')
    # a verdict carrying an error (the frame-race self-check, a failed
    # fetch) is a cold-start casualty too — one retry, then it's real
    if [ -n "$out" ] && ! echo "$out" | rg -q '"error"'; then break; fi
  done
  echo "$out"
}

parse_fail() { echo "$1" | python3 -c "import json,sys; print(json.load(sys.stdin)['fail'])" 2>/dev/null || echo PARSE_FAIL; }
field() { echo "$1" | python3 -c "import json,sys; j=json.load(sys.stdin); print(j.get('$2','?'))" 2>/dev/null; }

declare -A PIXHASH HASHOF
for CFG in A_f1 A_f4 B_f1 C_f1 E_f1 E_f4 F_f1 T_f1 T_f4 TG_f1 TG_f4 TGD_f1 TD_f1 Add_f1 AddG_f1 AddGD_f1 AddD_f1 PGX_f1 PGXG_f1 PGXGD_f1 PGXD_f1 T_C_f1 T_F_f1 PGX_C_f1 PGX_F_f1; do
  case $CFG in
    A_f1) KNOBS=0; FRAME=1; NAT=$NATIVE_A_F1; GATE=web_probe; EXTRA="" ;;
    A_f4) KNOBS=0; FRAME=4; NAT=$NATIVE_A_F4; GATE=web_probe; EXTRA="" ;;
    B_f1) KNOBS=1; FRAME=1; NAT=$NATIVE_B_F1; GATE=web_probe; EXTRA="" ;;
    C_f1) KNOBS=14; FRAME=1; NAT=$NATIVE_C_F1; GATE=web_probe; EXTRA="" ;;
    E_f1) KNOBS=16; FRAME=1; NAT=$NATIVE_E_F1; GATE=web_probe; EXTRA="" ;;
    E_f4) KNOBS=16; FRAME=4; NAT=$NATIVE_E_F4; GATE=web_probe; EXTRA="" ;;
    F_f1) KNOBS=30; FRAME=1; NAT=$NATIVE_F_F1; GATE=web_probe; EXTRA="" ;;
    T_f1) KNOBS=0; FRAME=1; NAT=$NATIVE_T_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=T_f1.derived" ;;
    T_f4) KNOBS=0; FRAME=4; NAT=$NATIVE_T_F4; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=T_f4.derived" ;;
    TG_f1) KNOBS=16; FRAME=1; NAT=$NATIVE_TG_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=TG_f1.derived" ;;
    TG_f4) KNOBS=16; FRAME=4; NAT=$NATIVE_TG_F4; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=TG_f4.derived" ;;
    TGD_f1) KNOBS=20; FRAME=1; NAT=$NATIVE_TGD_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=TGD_f1.derived" ;;
    TD_f1) KNOBS=4; FRAME=1; NAT=$NATIVE_TD_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=TD_f1.derived" ;;
    Add_f1) KNOBS=0; FRAME=1; NAT=$NATIVE_ADD_F1; GATE=web_probe_add; EXTRA="&forge=webadd&minstream=300&exp=add_expectations&ref=Add_f1.derived" ;;
    AddG_f1) KNOBS=16; FRAME=1; NAT=$NATIVE_ADDG_F1; GATE=web_probe_add; EXTRA="&forge=webadd&minstream=300&exp=add_expectations&ref=AddG_f1.derived" ;;
    AddGD_f1) KNOBS=20; FRAME=1; NAT=$NATIVE_ADDGD_F1; GATE=web_probe_add; EXTRA="&forge=webadd&minstream=300&exp=add_expectations&ref=AddGD_f1.derived" ;;
    AddD_f1) KNOBS=4; FRAME=1; NAT=$NATIVE_ADDD_F1; GATE=web_probe_add; EXTRA="&forge=webadd&minstream=300&exp=add_expectations&ref=AddD_f1.derived" ;;
    PGX_f1) KNOBS=0; FRAME=1; NAT=$NATIVE_PGX_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_f1.derived" ;;
    PGXG_f1) KNOBS=16; FRAME=1; NAT=$NATIVE_PGXG_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGXG_f1.derived" ;;
    PGXGD_f1) KNOBS=20; FRAME=1; NAT=$NATIVE_PGXGD_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGXGD_f1.derived" ;;
    PGXD_f1) KNOBS=4; FRAME=1; NAT=$NATIVE_PGXD_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGXD_f1.derived" ;;
    T_C_f1) KNOBS=14; FRAME=1; NAT=$NATIVE_T_C_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=T_C_f1.derived" ;;
    T_F_f1) KNOBS=30; FRAME=1; NAT=$NATIVE_T_F_F1; GATE=web_probe_tex; EXTRA="&forge=webtex&minstream=300&exp=tex_expectations&ref=T_F_f1.derived" ;;
    PGX_C_f1) KNOBS=14; FRAME=1; NAT=$NATIVE_PGX_C_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_C_f1.derived" ;;
    PGX_F_f1) KNOBS=30; FRAME=1; NAT=$NATIVE_PGX_F_F1; GATE=web_probe_pgx; EXTRA="&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_F_f1.derived" ;;
  esac
  J="$(run_gate "$CFG" "$KNOBS" "$FRAME" "$EXTRA")"
  # v48.1 hygiene: ONE leg-level retry for the documented cold-start class.
  # run_gate already retries internally (2 fresh chromium boots), but a
  # pressure window kills BOTH boots — observed twice on the PGX legs in
  # the 19th-wipe restore battery (a different leg each time, always the
  # error-JSON verdict {fail:1, error} with no probes/hash). Retry ONLY
  # the transient class — empty/PARSE_FAIL/error-key (the editor's catch
  # sets J.error on throw; a genuine verdict NEVER carries the key, so
  # rg '"error"' cannot fire on a real probe fail). A REAL probe fail
  # (probes present, fail>0) or a cross-tier hash mismatch NEVER retries:
  # those are the gate's substance, not the browser's cold start.
  RETX=""
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    J2="$(run_gate "$CFG" "$KNOBS" "$FRAME" "$EXTRA")"
    if [ -n "$J2" ] && [ "$J2" != "PARSE_FAIL" ] && ! echo "$J2" | rg -q '"error"'; then
      J="$J2"; RETX=" (retry)"
    fi
  fi
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    echo "  $CFG: FAIL — no verdict after leg retry (cold-start class persisted)"; FAIL=$((FAIL+1)); continue
  fi
  F=$(parse_fail "$J")
  HASH=$(field "$J" hash); PIX=$(field "$J" pixelHash)
  D=$(field "$J" diff)
  PIXHASH[$CFG]=$PIX; HASHOF[$CFG]=$HASH
  OK=ok
  [ "$F" = "0" ] || OK=FAIL
  # the cross-tier hash: the wasm hash (hex) vs the native (decimal)
  NATHEX=$(printf '%x' "$NAT" 2>/dev/null)
  if [ "$HASH" != "$NATHEX" ]; then OK=FAIL; XBIT="x-tier-hash"; else XBIT="x-tier-ok"; fi
  # v48.1: probes count via .get — the old j['probes'] raised KeyError
  # (traceback noise) whenever the transient class slipped through
  NP=$(echo "$J" | python3 -c "import json,sys; j=json.load(sys.stdin); p=j.get('probes'); print(len(p) if p is not None else '?')" 2>/dev/null || echo '?')
  echo "  $CFG: $OK — probes $NP$RETX fail=$F hash=$HASH $XBIT diff=[$D]"
  if [ "$OK" = "ok" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); fi
done

# ---- 5b. the v52 pak viewport legs (the editor's .lilapak consumption) ----
# Five chromium boots against gate/webquilt.lilapak — the editor's pak tab
# pipeline on its own WebGL2 context: QP (textured S=4096 full + the tamper
# refusal + the reload identity), QL2 (the explicit mid level NO budget
# walk can reach — the merge log's errors are not monotone), QS128/260/384
# (the AUTO selection legs: LOD0 with real holes / LOD4 / the full
# fallback). The three-way pin (file JSON / in-page walk / GPU pixels),
# the impossible-color scan, and the pick assert fire IN-PAGE; this loop
# carries the same cold-start retry law as the main loop (the transient
# class only — a REAL probe fail never retries).
GATE=webquilt   # the pak legs boot the quilt cart (run_gate reads $GATE —
                # the main loop's last case must NOT leak through here)
for CFG in QP_f1 QL2_f1 QS128_f1 QS260_f1 QS384_f1; do
  case $CFG in
    QP_f1)   PAKS=4096; PAKLOD=full ;;
    QL2_f1)  PAKS=4096; PAKLOD=2 ;;
    QS128_f1) PAKS=128;  PAKLOD=auto ;;
    QS260_f1) PAKS=260;  PAKLOD=auto ;;
    QS384_f1) PAKS=384;  PAKLOD=auto ;;
  esac
  EXTRA="&pak=webquilt&exp=quilt_expectations&pakS=$PAKS&paklod=$PAKLOD"
  J="$(run_gate "$CFG" 0 1 "$EXTRA")"
  RETX=""
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    J="$(run_gate "$CFG" 0 1 "$EXTRA")"
    RETX=" (retry)"
  fi
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    echo "  $CFG: FAIL — no verdict after leg retry (cold-start class persisted)"; FAIL=$((FAIL+1)); continue
  fi
  F=$(parse_fail "$J"); PIX=$(field "$J" pixelHash)
  PIXHASH[$CFG]=$PIX; HASHOF[$CFG]=$(field "$J" hash)
  SUM=$(echo "$J" | python3 -c "import json,sys
j=json.load(sys.stdin)
p=j.get('probes') or []
pk=j.get('pak') or {}
sc=pk.get('scan') or {}
rl=pk.get('reload') or {}
print('%d/%d art=%d scanbad=%d reload=%s' % (sum(1 for x in p if x['ok']), len(p), sc.get('artPx',-1), sc.get('bad',-1), rl.get('identical','-')))" 2>/dev/null || echo '?')
  OK=ok
  [ "$F" = "0" ] || OK=FAIL
  [ -n "$PIX" ] || OK=FAIL
  echo "  $CFG (pak viewport, $PAKLOD@S=$PAKS): $OK — probes $SUM pix=$PIX$RETX"
  if [ "$OK" = "ok" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); fi
done

# ---- 5c. the v59 multi-mesh pak viewport legs (the editor's per-mesh
# consumption) ----
# Two chromium boots against gate/webcrate.lilapak — the pak tab's mesh
# selector driven by the gate: ML (mesh 0 = Lid, the full four-quadrant
# art) and MB (mesh 1 = Box, texels 1..4, boundaries at px 384) — the two
# renders pixel-DIFFERENT, so a leg that draws the wrong mesh fails every
# probe. The three-way pin (file JSON / in-page walk / GPU pixels), the
# impossible-color scan, the shape pin over BOTH meshes' feeds, and the
# ML leg's tamper refusal + reload identity fire IN-PAGE; the same
# cold-start retry law as the quilt loop.
GATE=webcrate
for CFG in ML_f1 MB_f1; do
  case $CFG in
    ML_f1) PAKMESH=0 ;;
    MB_f1) PAKMESH=1 ;;
  esac
  EXTRA="&pak=webcrate&exp=crate_expectations&pakS=16&paklod=full&pakmesh=$PAKMESH"
  J="$(run_gate "$CFG" 0 1 "$EXTRA")"
  RETX=""
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    J="$(run_gate "$CFG" 0 1 "$EXTRA")"
    RETX=" (retry)"
  fi
  if [ -z "$J" ] || [ "$J" = "PARSE_FAIL" ] || echo "$J" | rg -q '"error"'; then
    echo "  $CFG: FAIL — no verdict after leg retry (cold-start class persisted)"; FAIL=$((FAIL+1)); continue
  fi
  F=$(parse_fail "$J"); PIX=$(field "$J" pixelHash)
  PIXHASH[$CFG]=$PIX; HASHOF[$CFG]=$(field "$J" hash)
  SUM=$(echo "$J" | python3 -c "import json,sys
j=json.load(sys.stdin)
p=j.get('probes') or []
pk=j.get('pak') or {}
sc=pk.get('scan') or {}
rl=pk.get('reload') or {}
rf=pk.get('refusal') or {}
print('%d/%d meshes=%d scanbad=%d reload=%s tamper=%s' % (sum(1 for x in p if x['ok']), len(p), pk.get('meshes','?'), sc.get('bad',-1), rl.get('identical','-'), ('ok' if rf.get('rc') == -8 else '-') if rf else '-'))" 2>/dev/null || echo '?')
  OK=ok
  [ "$F" = "0" ] || OK=FAIL
  [ -n "$PIX" ] || OK=FAIL
  echo "  $CFG (pak viewport, mesh $PAKMESH): $OK — probes $SUM pix=$PIX$RETX"
  if [ "$OK" = "ok" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); fi
done

# ---- 6. determinism: A_f1 and T_f1 again, fresh chromium processes ----
# (the documented cold-start flake class gets ONE retry per determinism run)
det_check() {  # $1 = label, $2... = the run_gate args
  local label=$1; shift
  local JH HP HH ok=1
  for attempt in 1 2; do
    JH="$(run_gate "$@")"
    HP=$(field "$JH" pixelHash); HH=$(field "$JH" hash)
    if [ -n "$HP" ] && [ "$HP" = "${PIXHASH[$label]:-}" ] && [ "$HH" = "${HASHOF[$label]:-}" ]; then
      echo "  determinism $label: ok — pixelHash $HP + state hash reproduced in a fresh process$([ $attempt -gt 1 ] && echo ' (retry)')"
      return 0
    fi
  done
  echo "  determinism $label: FAIL — pix '$HP' vs '${PIXHASH[$label]:-}', hash '$HH' vs '${HASHOF[$label]:-}'"
  return 1
}
GATE=web_probe
det_check A_f1 A_f1 0 1 && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v38: the gamma path's determinism — the ping-pong chain must reproduce
# the pixel hash AND the state hash in a fresh chromium process
det_check E_f1 E_f1 16 1 && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
GATE=web_probe_tex
det_check T_f1 T_f1 0 1 "&forge=webtex&minstream=300&exp=tex_expectations&ref=T_f1.derived" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v41: the gamma textured walk's determinism — the LUT-pair arm must
# reproduce the pixel hash AND the state hash in a fresh chromium process
det_check TG_f1 TG_f1 16 1 "&forge=webtex&minstream=300&exp=tex_expectations&ref=TG_f1.derived" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v42: the PGX walk's determinism — the quads' BigInt transform + the
# unified run walk must reproduce BOTH hashes in a fresh chromium process
GATE=web_probe_pgx
det_check PGX_f1 PGX_f1 0 1 "&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_f1.derived" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v43: the full-composition determinism — dusk+vignette over the textured
# AND PGX composites must reproduce BOTH hashes in a fresh chromium process
GATE=web_probe_tex
det_check T_F_f1 T_F_f1 30 1 "&forge=webtex&minstream=300&exp=tex_expectations&ref=T_F_f1.derived" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
GATE=web_probe_pgx
det_check PGX_F_f1 PGX_F_f1 30 1 "&forge=webpgx&minstream=300&exp=pgx_expectations&ref=PGX_F_f1.derived" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v52: the pak viewport's determinism — the quilt render (fresh walk, fresh
# upload, the reload-identity path) must reproduce the pixel hash AND the
# cart's state hash in a fresh chromium process
GATE=webquilt
det_check QP_f1 QP_f1 0 1 "&pak=webquilt&exp=quilt_expectations&pakS=4096&paklod=full" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))
# v59: the multi-mesh pak viewport's determinism — the Lid render (fresh
# walk, fresh upload, the reload-identity path) must reproduce the pixel
# hash AND the cart's state hash in a fresh chromium process
GATE=webcrate
det_check ML_f1 ML_f1 0 1 "&pak=webcrate&exp=crate_expectations&pakS=16&paklod=full&pakmesh=0" && PASS=$((PASS+1)) || FAIL=$((FAIL+1))

kill "$(cat "$WORK/server.pid")" 2>/dev/null
pkill -f "http.server $PORT" 2>/dev/null

echo "== web gate: $PASS pass, $FAIL fail =="
[ "$FAIL" = "0" ] && echo "WEB VERDICT: PASS" || { echo "WEB VERDICT: FAIL"; exit 1; }
