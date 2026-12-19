#!/usr/bin/env bash
# test_ts_realworld.sh — Slice 4 gate for real-world TS/JS transpiler coverage.
#
#  * 60 realistic programs in demo/ts_realworld/*.js lowered by scripts/js_front.mjs,
#    verified as LILA-SSA, and run bit-exactly on all four tiers:
#    Zig VM runner, WASM guest, C AOT and LLVM AOT. Each program's expected probe
#    output is checked on the VM; the 4-tier state hash chain proves determinism.
#  * Differential fuzz corpus at 500 generated TS programs on all 4 runtimes
#    (reuses scripts/test_ts_completeness.sh fuzz generator/checker; 0 crashes,
#    0 leaks, 0 hash mismatches).
#  * Turbo Rush full gate (existing 300-frame 4-tier cart, rollback parity,
#    visual/pixel checks) with unchanged pinned seed hashes.
#  * Anti-vacuous legs: a deliberately wrong lowering of a new feature (`>>> 0`
#    lowered as signed `>>`) is asserted to have landed in generated LILA and
#    to fail the expectation check; an unsupported general-TS construct raises
#    its named E_TS_* error.
#  * Timing is median of >=5 runs with min/max/spread.
#
# Usage: scripts/test_ts_realworld.sh
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 - "$ROOT" "$@" <<'PY'
import concurrent.futures, os, re, shutil, statistics, subprocess, sys, tempfile, time
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve()
TMPBASE = os.environ.get("TMPDIR") or "/tmp"
os.makedirs(TMPBASE, exist_ok=True)
WORK = Path(tempfile.mkdtemp(prefix="ts_realworld_", dir=TMPBASE))
BRIDGE = WORK / "bridge"
ITEMS = WORK / "items"
SAB = WORK / "sabotage"
for d in (BRIDGE, ITEMS, SAB):
    d.mkdir(parents=True, exist_ok=True)

LILAC = ROOT / "compiler/target/release/lilac"
RUNNER = ROOT / "runtime/runner"
WASM = ROOT / "web/lila.wasm"
WASM_DIFF = ROOT / "scripts/wasm_diff.mjs"
AOT_DIFF = ROOT / "scripts/lila_aot_diff.c"
RT_SRC = ROOT / "runtime/src"
RW_DIR = ROOT / "demo/ts_realworld"
JS_FRONT = ROOT / "scripts/js_front.mjs"

zig = os.environ.get("ZIG") or shutil.which("zig")
if not zig:
    cand = Path(os.environ.get("HOME", "")) / ".local/zig/zig"
    if cand.exists():
        zig = str(cand)
gcc = os.environ.get("CC") or shutil.which("gcc") or "gcc"
node = os.environ.get("NODE") or shutil.which("node") or "node"

def die_missing(p, what):
    if not p or not Path(p).exists():
        print(f"FAIL: missing {what}: {p}")
        sys.exit(2)

die_missing(str(LILAC), "release compiler (run cargo build --release)")
die_missing(str(RUNNER), "runtime runner (build it first)")
die_missing(str(WASM), "web/lila.wasm")
die_missing(str(WASM_DIFF), "scripts/wasm_diff.mjs")
die_missing(str(AOT_DIFF), "scripts/lila_aot_diff.c")
die_missing(str(JS_FRONT), "scripts/js_front.mjs")
if not zig or not Path(zig).exists():
    print("FAIL: zig not found (set ZIG=...)")
    sys.exit(2)
if not shutil.which(gcc):
    print(f"FAIL: gcc not found ({gcc})")
    sys.exit(2)
if not shutil.which(node):
    print(f"FAIL: node not found ({node})")
    sys.exit(2)

ENV = os.environ.copy()
ENV["LILA_NO_THREADS"] = "1"
ENV["LILA_DIFF_ZERO_INPUT"] = "1"
ENV.pop("LILAC_GENERAL_DEBUG", None)

# Shared AOT bridge, built once from source (same pattern as the other gates).
so = BRIDGE / "liblila_all.so"
t0 = time.perf_counter()
r = subprocess.run(
    [zig, "build-lib", "aot_all.zig", "-dynamic", "-O", "ReleaseFast", "-lc",
     "--name", "lila_all", "-femit-bin=" + str(so)],
    cwd=RT_SRC, capture_output=True, text=True, env=ENV, timeout=240)
if r.returncode != 0 or not so.exists():
    print("FAIL: bridge build failed:\n" + (r.stderr + r.stdout)[-2000:])
    sys.exit(1)
for name in ("liblila_c.so", "liblila_aot_bridge.so"):
    shutil.copyfile(so, BRIDGE / name)
print(f"[setup] bridge built in {(time.perf_counter()-t0)*1000:.0f} ms")

def run(cmd, cwd=None, env=None, timeout=180):
    return subprocess.run([str(c) for c in cmd], cwd=str(cwd) if cwd else None,
                          env=env or ENV, capture_output=True, text=True, timeout=timeout)

def verify_ssa(lila, d, name):
    ssa = d / (name + ".ssa")
    r = run([LILAC, "ssa", lila, "--format", "bin", "--out", ssa], cwd=ROOT)
    if r.returncode != 0 or "-> verified" not in (r.stdout + r.stderr):
        raise RuntimeError("SSA lower/verify failed: " + (r.stdout + r.stderr).strip()[-400:])
    r2 = run([LILAC, "ssa", "--verify", ssa], cwd=ROOT)
    if r2.returncode != 0 or "ssa: verified" not in (r2.stdout + r2.stderr):
        raise RuntimeError("SSA verify failed: " + (r2.stdout + r2.stderr).strip()[-400:])

def run_vm_probe(cart, frames, expected, cwd):
    r = run([RUNNER, cart, "--noauto", "--no-audio", "--frames", str(frames),
             "--state-hash-abi", "--probe", "--js-dom-dump"], cwd=cwd, timeout=180)
    txt = r.stdout + r.stderr
    if r.returncode != 0:
        raise RuntimeError(f"VM runner rc={r.returncode}: {txt.strip()[-300:]}")
    if "init failed" in txt:
        raise RuntimeError("VM runner init failed: " + txt.strip()[-300:])
    je = re.search(r"js: error=(\d+)", txt)
    if je and je.group(1) != "0":
        raise RuntimeError("VM JS runtime error: " + txt.strip()[-300:])
    sm = re.search(r"stack: peak (\d+) last (\d+)", txt)
    if not sm:
        raise RuntimeError("VM runner printed no stack probe")
    if int(sm.group(2)) != 0:
        raise RuntimeError(f"stack leak: {sm.group(0)}")
    hm = re.search(r"state hash \(abi\): 0x([0-9A-Fa-f]{16})", txt)
    if not hm:
        raise RuntimeError("VM runner printed no state hash: " + txt.strip()[-300:])
    pm = re.search(r'STORAGE key="probe_out" val="([^"]*)"', txt)
    if not pm:
        raise RuntimeError("VM runner printed no probe_out: " + txt.strip()[-300:])
    got = pm.group(1)
    if got != expected:
        raise RuntimeError(f"expect mismatch: got {got!r} expected {expected!r}")
    return {"hash": hm.group(1).upper(), "probe": got}

def run_wasm(cart, frames):
    r = run([node, WASM_DIFF, cart, str(frames), str(frames)], cwd=ROOT, timeout=180)
    txt = r.stdout + r.stderr
    if r.returncode != 0:
        raise RuntimeError(f"WASM rc={r.returncode}: {txt.strip()[-300:]}")
    m = re.search(r"END\s+\S+\s+frames=(\d+)\s+hash=0x([0-9A-Fa-f]{16})", txt)
    if not m or int(m.group(1)) != frames:
        raise RuntimeError("WASM bad END line: " + txt.strip()[-300:])
    return m.group(2).upper()

def run_aot(kind, lila, d, name, frames, vm_hash):
    od = d / kind
    od.mkdir(parents=True, exist_ok=True)
    verb = "aot" if kind == "c" else "aot-llvm"
    r = run([LILAC, verb, lila, "-o", od], cwd=ROOT, timeout=180)
    if r.returncode != 0:
        raise RuntimeError(f"{kind} aot FAILED: " + (r.stdout + r.stderr).strip()[-400:])
    if kind == "c":
        cc = [gcc, "-O0", "-I" + str(od), "-I" + str(RT_SRC), "-c",
              od / "lila_aot.c", "-o", od / "lila_aot.o"]
        r = run(cc, cwd=ROOT)
        if r.returncode != 0:
            raise RuntimeError("C compile FAILED: " + (r.stdout + r.stderr).strip()[-400:])
        link = [gcc, "-O0", "-I" + str(od), "-I" + str(RT_SRC), AOT_DIFF, od / "lila_aot.o",
                "-L" + str(BRIDGE), "-llila_c", "-llila_aot_bridge",
                "-Wl,-rpath," + str(BRIDGE), "-o", od / "diffbin"]
    else:
        cc = [zig, "cc", "-c", "-O0", od / "lila_aot.ll", "-o", od / "lila_aot.o"]
        r = run(cc, cwd=ROOT)
        if r.returncode != 0:
            raise RuntimeError("LLVM ir compile FAILED: " + (r.stdout + r.stderr).strip()[-400:])
        ll = (od / "lila_aot.ll").read_text(errors="ignore")
        tm = re.search(r"@lila_aot_table = global \[(\d+) x ptr\]", ll)
        if not tm:
            raise RuntimeError("LLVM ir missing aot table")
        link = [gcc, "-O0", "-I" + str(od), "-I" + str(RT_SRC),
                "-DLILA_AOT_LLVM", "-DLILA_AOT_TABLE_N=" + tm.group(1),
                AOT_DIFF, od / "lila_aot.o",
                "-L" + str(BRIDGE), "-llila_c", "-llila_aot_bridge",
                "-Wl,-rpath," + str(BRIDGE), "-o", od / "diffbin"]
    r = run(link, cwd=ROOT)
    if r.returncode != 0:
        raise RuntimeError(f"{kind} link FAILED: " + (r.stdout + r.stderr).strip()[-400:])
    r = run([od / "diffbin", od / "game.libyte", str(frames)], cwd=od, timeout=180)
    txt = r.stdout + r.stderr
    if r.returncode != 0 or f"ALL {frames} FRAMES BIT-IDENTICAL" not in txt:
        raise RuntimeError(f"{kind} AOT differential FAILED: " + txt.strip()[-400:])
    fm = re.search(r"FINAL abi interp=([0-9A-Fa-f]{16}) aot=([0-9A-Fa-f]{16})", txt)
    if not fm:
        raise RuntimeError(f"{kind} AOT no FINAL line: " + txt.strip()[-300:])
    if fm.group(1).upper() != fm.group(2).upper():
        raise RuntimeError(f"{kind} interp != aot FINAL")
    if fm.group(2).upper() != vm_hash:
        raise RuntimeError(f"{kind} FINAL {fm.group(2)} != VM {vm_hash}")
    return fm.group(2).upper()

def check_realworld(src, name, frames, expected):
    d = ITEMS / name
    d.mkdir(parents=True, exist_ok=True)
    lila = d / (name + ".lila")
    r = run([node, "--expose-internals", JS_FRONT, src, "-o", lila], cwd=ROOT, timeout=120)
    if r.returncode != 0 or not lila.exists():
        raise RuntimeError("JS front FAILED: " + (r.stderr + r.stdout).strip()[-400:])
    verify_ssa(str(lila), d, name)
    cart = d / (name + ".libyte")
    r = run([LILAC, "build", lila, "-o", cart], cwd=ROOT, timeout=120)
    if r.returncode != 0 or not cart.exists():
        raise RuntimeError("build FAILED: " + (r.stdout + r.stderr).strip()[-400:])
    vm = run_vm_probe(cart, frames, expected, d)
    wh = run_wasm(cart, frames)
    if wh != vm["hash"]:
        raise RuntimeError(f"WASM hash {wh} != VM {vm['hash']}")
    ch = run_aot("c", lila, d, name, frames, vm["hash"])
    lh = run_aot("llvm", lila, d, name, frames, vm["hash"])
    return {"hash": vm["hash"], "probe": vm["probe"], "wasm": wh, "c": ch, "llvm": lh}

# ---------------------------------------------------------------------------
# 60 real-world programs on all four tiers
# ---------------------------------------------------------------------------
rw_files = sorted(RW_DIR.glob("*.js"))
if len(rw_files) != 60:
    print(f"FAIL: demo/ts_realworld has {len(rw_files)} programs (need 60)")
    sys.exit(1)
rw_jobs = []
for f in rw_files:
    txt = f.read_text()
    m = re.search(r"//\s*expect:\s*(.*)", txt)
    if not m:
        print(f"FAIL: {f.name} has no // expect: header")
        sys.exit(1)
    exp = m.group(1).strip()
    if not exp:
        print(f"FAIL: {f.name} has empty // expect: header")
        sys.exit(1)
    rw_jobs.append((f, f.stem, 2, exp))

workers = int(os.environ.get("TS_REALWORLD_WORKERS", "0") or 0)
if workers <= 0:
    workers = max(2, min(8, os.cpu_count() or 4))
print(f"[realworld] {len(rw_files)} programs, workers={workers}")
rw_pass = 0
rw_fail = []
t_rw = time.perf_counter()
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
    futs = {ex.submit(check_realworld, str(f), name, frames, exp): name
            for f, name, frames, exp in rw_jobs}
    for fut in concurrent.futures.as_completed(futs):
        nm = futs[fut]
        try:
            fut.result()
            rw_pass += 1
        except Exception as e:
            rw_fail.append((nm, str(e)))
rw_secs = time.perf_counter() - t_rw

# ---------------------------------------------------------------------------
# Differential fuzz corpus at 500 programs (0 crashes, 0 leaks, 0 mismatches)
# ---------------------------------------------------------------------------
print("[fuzz] running 500 generated TS programs on all 4 runtimes via test_ts_completeness.sh")
fenv = ENV.copy()
fenv["FUZZ_N"] = "500"
fenv["TS_COMPLETENESS_ONLY_FUZZ"] = "1"
t0 = time.perf_counter()
r = run(["bash", ROOT / "scripts/test_ts_completeness.sh"], cwd=ROOT, env=fenv, timeout=3600)
fuzz_txt = r.stdout + r.stderr
fuzz_secs = time.perf_counter() - t0
fuzz_ok = (r.returncode == 0 and "[fuzz] PASS 500/500 FAIL 0" in fuzz_txt
           and "PASS: ts_completeness fuzz_only fuzz=500/500" in fuzz_txt)
print(f"[fuzz] {'PASS' if fuzz_ok else 'FAIL'} 500 programs in {fuzz_secs:.1f}s")
if not fuzz_ok:
    print(fuzz_txt[-1500:])

# ---------------------------------------------------------------------------
# Turbo Rush full gate: existing 300-frame 4-tier cart + rollback parity +
# visual checks, with pinned unchanged seed hashes.
# ---------------------------------------------------------------------------
print("[turbo] running scripts/test_turbo_rush_full.sh (unchanged-hash assertion)")
t0 = time.perf_counter()
r = run(["bash", ROOT / "scripts/test_turbo_rush_full.sh"], cwd=ROOT, timeout=3600)
turbo_txt = r.stdout + r.stderr
turbo_secs = time.perf_counter() - t0
turbo_ok = (r.returncode == 0
            and "FAIL 0" in turbo_txt
            and "PASS " in turbo_txt)
turbo_hash_ok = True
pinned = {
    "seed 7 final state hash": "0XDB342CDA8A7A521B",
    "seed 8 final state hash": "0XFB0F6724AA8A5746",
    "rollback 60a": "0XFE2CEDB0389895A5",
    "rollback 61": "0X4CCEB308ED97C6AE",
}
for label, want in pinned.items():
    if want not in turbo_txt.upper():
        turbo_hash_ok = False
        print(f"[turbo] pinned hash {label} {want} not found")
print(f"[turbo] {'PASS' if (turbo_ok and turbo_hash_ok) else 'FAIL'} in {turbo_secs:.1f}s "
      f"(gate={'ok' if turbo_ok else 'fail'} hashes={'unchanged' if turbo_hash_ok else 'changed'})")
if not (turbo_ok and turbo_hash_ok):
    print(turbo_txt[-1800:])

# ---------------------------------------------------------------------------
# Anti-vacuous: deliberately wrong lowering of a new feature (`>>> 0` as `>>`)
# ---------------------------------------------------------------------------
sab_errors = []
sab_old = "'>>>':18"
sab_new = "'>>>':17"
try:
    front_orig = JS_FRONT.read_text()
    if front_orig.count(sab_old) != 1:
        raise RuntimeError(f"lowering sabotage marker count={front_orig.count(sab_old)} (expected 1)")
    front_mut = front_orig.replace(sab_old, sab_new, 1)
    if front_mut == front_orig or sab_new not in front_mut or front_orig.count(sab_old) == front_mut.count(sab_old):
        raise RuntimeError("lowering sabotage did not land in js_front source")
    sab_front = SAB / "js_front_wrong_ushr.mjs"
    sab_front.write_text(front_mut)
    ref_js = RW_DIR / "32_ushr0_fingerprint.js"
    ref_exp = re.search(r"//\s*expect:\s*(.*)", ref_js.read_text()).group(1).strip()
    ref_lila = SAB / "ref.lila"; sab_lila = SAB / "sab.lila"
    r = run([node, "--expose-internals", JS_FRONT, ref_js, "-o", ref_lila], cwd=ROOT)
    if r.returncode != 0:
        raise RuntimeError("reference lowering failed")
    r = run([node, "--expose-internals", sab_front, ref_js, "-o", sab_lila], cwd=ROOT)
    if r.returncode != 0 or not sab_lila.exists():
        raise RuntimeError("sabotaged lowering failed to run: " + (r.stdout + r.stderr)[-300:])
    ref_txt = ref_lila.read_text(); sab_txt = sab_lila.read_text()
    if ref_txt == sab_txt:
        raise RuntimeError("wrong lowering produced identical LILA (sabotage not observable)")
    if sab_new not in sab_front.read_text() or sab_old in sab_front.read_text():
        raise RuntimeError("sabotage text assertion failed")
    sab_cart = SAB / "sab.libyte"
    r = run([LILAC, "build", sab_lila, "-o", sab_cart], cwd=ROOT)
    if r.returncode != 0 or not sab_cart.exists():
        raise RuntimeError("sabotaged build FAILED: " + (r.stdout + r.stderr)[-300:])
    try:
        run_vm_probe(sab_cart, 2, ref_exp, SAB)
        raise RuntimeError("wrong lowering was NOT caught by expectation check")
    except RuntimeError as ce:
        if "expect mismatch" not in str(ce):
            raise RuntimeError("wrong lowering failed for wrong reason: " + str(ce))
except Exception as e:
    sab_errors.append(str(e))
sab_ok = not sab_errors
print(f"[sabotage] {'PASS' if sab_ok else 'FAIL'} wrong >>>0 lowering landed and failed expectation check")
if not sab_ok:
    print("  " + "; ".join(sab_errors))

# ---------------------------------------------------------------------------
# Anti-vacuous: unsupported general-TS construct raises its named E_TS_* code
# ---------------------------------------------------------------------------
err_errors = []
err_cases = [
    ("try_catch.ts", 'function f() { let x = 1; try { x = 2; } catch (e) { x = 3; } return x; }\nlet y = f();\n', "E_TS_TRY"),
    ("object_literal.ts", 'function f() { let o = { a: 1 }; return o.a; }\nlet y = f();\n', "E_TS_OBJECT_LITERAL"),
]
for fname, body, want in err_cases:
    try:
        tf = SAB / fname
        tf.write_text(body)
        eenv = ENV.copy(); eenv["LILAC_FORCE_GENERAL_TS"] = "1"
        r = run([LILAC, "build", tf, "-o", SAB / (fname + ".libyte")], cwd=ROOT, env=eenv)
        txt = r.stdout + r.stderr
        if r.returncode == 0 or want not in txt:
            raise RuntimeError(f"{fname}: rc={r.returncode}, expected {want}, got: {txt.strip()[-300:]}")
    except Exception as e:
        err_errors.append(str(e))
err_ok = not err_errors
print(f"[named-error] {'PASS' if err_ok else 'FAIL'} {len(err_cases)} unsupported constructs raised E_TS_* codes")
if not err_ok:
    for e in err_errors:
        print("  " + e)

# ---------------------------------------------------------------------------
# Timing: median of >=5 runs of a fixed real-world lower+verify+build workload
# ---------------------------------------------------------------------------
timing_runs = 5
sample_files = rw_files[::max(1, len(rw_files) // 10)][:10]
timing_ms = []
t_err = None
for _ in range(timing_runs):
    t0 = time.perf_counter()
    td = WORK / "timing"; td.mkdir(parents=True, exist_ok=True)
    for f in sample_files:
        lila = td / (f.stem + ".lila")
        r = run([node, "--expose-internals", JS_FRONT, f, "-o", lila], cwd=ROOT, timeout=120)
        if r.returncode != 0:
            t_err = f"timing front failed for {f.name}: " + (r.stderr + r.stdout)[-200:]
            break
        r = run([LILAC, "ssa", lila, "--format", "bin", "--out", td / (f.stem + ".ssa")], cwd=ROOT, timeout=120)
        if r.returncode != 0 or "-> verified" not in (r.stdout + r.stderr):
            t_err = f"timing ssa failed for {f.name}: " + (r.stdout + r.stderr)[-200:]
            break
        r = run([LILAC, "build", lila, "-o", td / (f.stem + ".libyte")], cwd=ROOT, timeout=120)
        if r.returncode != 0:
            t_err = f"timing build failed for {f.name}: " + (r.stdout + r.stderr)[-200:]
            break
    timing_ms.append((time.perf_counter() - t0) * 1000.0)
    if t_err:
        break
if t_err:
    timing = None
else:
    med = statistics.median(timing_ms)
    lo, hi = min(timing_ms), max(timing_ms)
    spread = hi - lo
    spread_pct = (spread / med * 100.0) if med > 0 else 0.0
    timing = {"runs": timing_runs, "n": len(sample_files), "median": med, "min": lo,
              "max": hi, "spread": spread, "spread_pct": spread_pct, "all": timing_ms}

# ---------------------------------------------------------------------------
# Report
# ---------------------------------------------------------------------------
print(f"[realworld] PASS {rw_pass}/{len(rw_files)} FAIL {len(rw_fail)} in {rw_secs:.1f}s")
for nm, e in rw_fail[:30]:
    print(f"  FAIL {nm}: {e}")
if len(rw_fail) > 30:
    print(f"  ... {len(rw_fail)-30} more realworld failures")
print(f"[fuzz] PASS {500 if fuzz_ok else 0}/500 FAIL {0 if fuzz_ok else 1}")
print(f"[turbo] PASS {1 if (turbo_ok and turbo_hash_ok) else 0}/1 FAIL {0 if (turbo_ok and turbo_hash_ok) else 1}")
print(f"[sabotage] PASS {1 if sab_ok else 0}/1 FAIL {0 if sab_ok else 1}")
print(f"[named-error] PASS {len(err_cases) if err_ok else 0}/{len(err_cases)} FAIL {0 if err_ok else len(err_errors)}")
if timing is None:
    print(f"[timing] FAIL {t_err}")
else:
    print(f"[timing] PASS workload={timing['n']}_programs runs={timing['runs']} "
          f"median={timing['median']:.1f}ms min={timing['min']:.1f}ms max={timing['max']:.1f}ms "
          f"spread={timing['spread']:.1f}ms ({timing['spread_pct']:.1f}%)")

ok = (not rw_fail and fuzz_ok and turbo_ok and turbo_hash_ok and sab_ok and err_ok and timing is not None)
if ok:
    print(f"PASS: ts_realworld realworld={rw_pass}/{len(rw_files)} fuzz=500/500 turbo=1 "
          f"sabotage=1 named_error={len(err_cases)}/{len(err_cases)} timing_median={timing['median']:.1f}ms")
    shutil.rmtree(WORK, ignore_errors=True)
    sys.exit(0)
else:
    print(f"FAIL: ts_realworld realworld={rw_pass}/{len(rw_files)} fuzz={1 if fuzz_ok else 0} "
          f"turbo={1 if (turbo_ok and turbo_hash_ok) else 0} sabotage={1 if sab_ok else 0} "
          f"named_error={0 if not err_ok else len(err_cases)} work={WORK}")
    sys.exit(1)
PY
