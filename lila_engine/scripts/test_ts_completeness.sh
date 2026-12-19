#!/usr/bin/env bash
# test_ts_completeness.sh — Slice 3 gate for the general TS/JS lowering.
#
#  * >=60 conformance TS programs (demo/ts_completeness/case_*.ts) lowered
#    mechanically, verified as LILA-SSA, and run bit-exactly on all tiers:
#    Zig VM runner, WASM guest, C AOT and LLVM AOT.
#  * >=500 deterministic differential fuzz TS programs generated here, each
#    lowered, SSA-verified and run on all tiers with a matching expected score,
#    matching state hashes, no crashes and VM stack returned to base.
#  * 360-frame canonical cart: 4 KiB Merkle root windows >=250, tree == full,
#    3-tier hash equality, and WASM save -> step 60 -> load -> step 60 parity.
#  * Anti-vacuous sabotage legs for every major feature group: mutate the TS
#    source and assert it landed and the expectation check fails; mutate an
#    SSA op and assert it landed and `lilac ssa --verify` rejects it.
#  * Timing is median of >=5 runs with min/max/spread.
#
# Usage: scripts/test_ts_completeness.sh
# Env: TMPDIR, ZIG, FUZZ_N (default 500), TS_COMPLETENESS_WORKERS (default ncpu)
#      TS_COMPLETENESS_ONLY_FUZZ=1 runs only the differential fuzz corpus (used by test_ts_realworld.sh)
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
exec python3 - "$ROOT" "$@" <<'PY'
import concurrent.futures, glob, os, random, re, shutil, statistics, struct, subprocess, sys, tempfile, time
from pathlib import Path

ROOT = Path(sys.argv[1]).resolve()
TMPBASE = os.environ.get("TMPDIR") or "/tmp"
os.makedirs(TMPBASE, exist_ok=True)
WORK = Path(tempfile.mkdtemp(prefix="ts_completeness_", dir=TMPBASE))
BRIDGE = WORK / "bridge"
ITEMS = WORK / "items"
FUZZDIR = WORK / "fuzz"
SABDIR = WORK / "sabotage"
for d in (BRIDGE, ITEMS, FUZZDIR, SABDIR):
    d.mkdir(parents=True, exist_ok=True)

LILAC = ROOT / "compiler/target/release/lilac"
RUNNER = ROOT / "runtime/runner"
WASM = ROOT / "web/lila.wasm"
WASM_DIFF = ROOT / "scripts/wasm_diff.mjs"
AOT_DIFF = ROOT / "scripts/lila_aot_diff.c"
RT_SRC = ROOT / "runtime/src"
CONF_DIR = ROOT / "demo/ts_completeness"

zig = os.environ.get("ZIG") or shutil.which("zig")
if not zig:
    cand = Path(os.environ.get("HOME", "")) / ".local/zig/zig"
    if cand.exists():
        zig = str(cand)
    elif Path("/home/z/tools/zig-x86_64-linux-0.16.0/zig").exists():
        zig = "/home/z/tools/zig-x86_64-linux-0.16.0/zig"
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
ENV["LILAC_FORCE_GENERAL_TS"] = "1"
ENV["LILA_NO_THREADS"] = "1"
ENV["LILA_DIFF_ZERO_INPUT"] = "1"
ENV.pop("LILAC_GENERAL_DEBUG", None)

# ---------------------------------------------------------------------------
# Build the shared AOT bridge once from source (same pattern as run_diff.sh).
# ---------------------------------------------------------------------------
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

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
def run(cmd, cwd=None, env=None, timeout=120):
    return subprocess.run([str(c) for c in cmd], cwd=str(cwd) if cwd else None,
                          env=env or ENV, capture_output=True, text=True, timeout=timeout)

def parse_bits(txt):
    m = re.search(r"frame 0:.*score=(\d+)", txt)
    if not m:
        raise RuntimeError("runner printed no frame 0 score")
    bits = int(m.group(1))
    return struct.unpack("<f", struct.pack("<I", bits & 0xFFFFFFFF))[0]

def run_vm(cart, frames, cwd):
    r = run([RUNNER, cart, "--noauto", "--no-audio", "--frames", str(frames),
             "--state-hash-abi", "--probe"], cwd=cwd, timeout=180)
    txt = r.stdout + r.stderr
    if r.returncode != 0:
        raise RuntimeError(f"VM runner rc={r.returncode}: {txt.strip()[-300:]}")
    if "init failed" in txt or "E_" in txt and "error" in txt.lower() and "budgets clean" not in txt:
        raise RuntimeError("VM runner error: " + txt.strip()[-300:])
    hm = re.search(r"state hash \(abi\): 0x([0-9A-Fa-f]{16})", txt)
    sm = re.search(r"stack: peak (\d+) last (\d+)", txt)
    if not hm:
        raise RuntimeError("VM runner printed no state hash: " + txt.strip()[-300:])
    if not sm:
        raise RuntimeError("VM runner printed no stack probe")
    if int(sm.group(2)) != 0:
        raise RuntimeError(f"stack leak: {sm.group(0)}")
    if "stack: OVERFLOW" in txt:
        raise RuntimeError("stack overflow latched")
    res = {"hash": hm.group(1).upper(), "peak": int(sm.group(1)), "last": int(sm.group(2)),
           "txt": txt}
    try:
        res["score"] = parse_bits(txt)
    except RuntimeError:
        res["score"] = None
    roots = re.search(r"simroot: frame=(\d+) windows=(\d+) tree=([0-9A-Fa-f]+) full=([0-9A-Fa-f]+) legacy=([0-9A-Fa-f]+) tree_eq_full=(\w+)", txt)
    if roots:
        res["simroot"] = {"frame": int(roots.group(1)), "windows": int(roots.group(2)),
                          "tree": roots.group(3).upper(), "full": roots.group(4).upper(),
                          "eq": roots.group(6) == "true"}
    return res

def verify_ssa(src, d, name):
    ssa = d / (name + ".ssa")
    r = run([LILAC, "ssa", src, "--format", "bin", "--out", ssa], cwd=ROOT)
    if r.returncode != 0 or "-> verified" not in (r.stdout + r.stderr):
        raise RuntimeError("SSA lower/verify failed: " + (r.stdout + r.stderr).strip()[-400:])
    r2 = run([LILAC, "ssa", "--verify", ssa], cwd=ROOT)
    if r2.returncode != 0 or "ssa: verified" not in (r2.stdout + r2.stderr):
        raise RuntimeError("SSA verify failed: " + (r2.stdout + r2.stderr).strip()[-400:])

def run_wasm(cart, frames, cwd):
    r = run([node, WASM_DIFF, cart, str(frames), str(frames)], cwd=ROOT, timeout=120)
    txt = r.stdout + r.stderr
    if r.returncode != 0:
        raise RuntimeError(f"WASM rc={r.returncode}: {txt.strip()[-300:]}")
    m = re.search(r"END\s+\S+\s+frames=(\d+)\s+hash=0x([0-9A-Fa-f]{16})", txt)
    if not m or int(m.group(1)) != frames:
        raise RuntimeError("WASM bad END line: " + txt.strip()[-300:])
    return m.group(2).upper()

def run_aot(kind, src, d, name, frames, vm_hash):
    od = d / kind
    od.mkdir(parents=True, exist_ok=True)
    verb = "aot" if kind == "c" else "aot-llvm"
    r = run([LILAC, verb, src, "-o", od], cwd=ROOT, timeout=120)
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

def check_program(src, name, frames, expected, tiers=True, verify=True):
    d = ITEMS / name
    d.mkdir(parents=True, exist_ok=True)
    if verify:
        verify_ssa(src, d, name)
    cart = d / (name + ".libyte")
    r = run([LILAC, "build", src, "-o", cart], cwd=ROOT, timeout=120)
    if r.returncode != 0 or not cart.exists():
        raise RuntimeError("build FAILED: " + (r.stdout + r.stderr).strip()[-400:])
    vm = run_vm(cart, frames, d)
    if expected is not None:
        if vm["score"] is None:
            raise RuntimeError("VM no score")
        tol = 1e-4 * max(1.0, abs(expected))
        if abs(vm["score"] - expected) > tol:
            raise RuntimeError(f"expect mismatch: got {vm['score']} expected {expected}")
    if not tiers:
        return {"hash": vm["hash"], "score": vm["score"]}
    wh = run_wasm(cart, frames, d)
    if wh != vm["hash"]:
        raise RuntimeError(f"WASM hash {wh} != VM {vm['hash']}")
    ch = run_aot("c", src, d, name, frames, vm["hash"])
    lh = run_aot("llvm", src, d, name, frames, vm["hash"])
    return {"hash": vm["hash"], "score": vm["score"], "wasm": wh, "c": ch, "llvm": lh}

# ---------------------------------------------------------------------------
# Conformance suite
# ---------------------------------------------------------------------------
ONLY_FUZZ = os.environ.get("TS_COMPLETENESS_ONLY_FUZZ") == "1"
conf_files = sorted(CONF_DIR.glob("case_*.ts"))
if len(conf_files) < 60 and not ONLY_FUZZ:
    print(f"FAIL: conformance suite has {len(conf_files)} cases (<60)")
    sys.exit(1)
conf_jobs = []
if not ONLY_FUZZ:
    for f in conf_files:
        txt = f.read_text()
        m = re.search(r"//\s*expect:\s*([0-9+\-eE.]+)", txt)
        if not m:
            print(f"FAIL: {f.name} has no // expect: header")
            sys.exit(1)
        conf_jobs.append((f, f.stem, 6, float(m.group(1))))

workers = int(os.environ.get("TS_COMPLETENESS_WORKERS", "0") or 0)
if workers <= 0:
    workers = max(2, min(8, os.cpu_count() or 4))
if not ONLY_FUZZ:
    print(f"[conformance] {len(conf_files)} cases, workers={workers}")
conf_pass = 0
conf_fail = []
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
    futs = {ex.submit(check_program, str(f), name, frames, exp, True, True): name
            for f, name, frames, exp in conf_jobs}
    for fut in concurrent.futures.as_completed(futs):
        nm = futs[fut]
        try:
            fut.result()
            conf_pass += 1
        except Exception as e:
            conf_fail.append((nm, str(e)))

# ---------------------------------------------------------------------------
# Differential fuzz: deterministic 500 generated TS programs
# ---------------------------------------------------------------------------
FUZZ_N = int(os.environ.get("FUZZ_N", "500"))
if FUZZ_N < 500:
    print(f"FAIL: FUZZ_N={FUZZ_N} (<500 required)")
    sys.exit(1)
rng = random.Random(0x511CE3)

def N_(x):
    return f"{float(x):.1f}"

def gen_fuzz(idx):
    t = idx % 8
    r = rng
    if t == 0:
        A, B, C = r.randint(0, 9), r.randint(1, 6), r.randint(1, 4)
        src = f"""class FBase {{
  x: number = {N_(A)};
  val(): number {{ return this.x + {N_(B)}; }}
}}
class FSub extends FBase {{
  val(): number {{ return super.val() * {N_(C)}; }}
}}
let out = 0.0;
function apply(o: FBase): number {{ return o.val(); }}
function update() {{ out = apply(new FSub()) + apply(new FBase()); }}
"""
        exp = (A + B) * C + (A + B)
    elif t == 1:
        S, D = r.randint(0, 10), r.randint(1, 5)
        src = f"""let out = 0.0;
function make(start: number) {{ let n = start; return () => {{ n = n + {N_(D)}; return n; }}; }}
function update() {{ const c = make({N_(S)}); out = c() + c() + c(); }}
"""
        exp = (S + D) + (S + 2 * D) + (S + 3 * D)
    elif t == 2:
        N = r.randint(1, 4)
        V, W = r.randint(1, 5000), r.randint(1, 240)
        src = f"""let out = 0.0;
function update() {{
  const f = new Float32Array({N_(N)});
  const u = new Uint16Array({N_(N)});
  const b = new Uint8Array({N_(N)});
  for (let i = 0; i < {N_(N)}; i++) {{
    f[i] = i * 2.0 + 1.0;
    u[i] = i * 2000.0 - {N_(V)};
    b[i] = i * 90.0 - {N_(W)};
  }}
  let s = 0.0;
  for (const v of f) {{ s += v; }}
  for (let i = 0; i < {N_(N)}; i++) {{ s += u[i] + b[i]; }}
  s += f[-1] + f[{N_(N)}] + u[{N_(N)}] + b[-1] + u[0] + b[0];
  out = s;
}}
"""
        sumf = sum(2 * i + 1 for i in range(N))
        sumu = sum((i * 2000 - V) % 65536 for i in range(N))
        sumb = sum((i * 90 - W) % 256 for i in range(N))
        exp = sumf + sumu + sumb + ((-V) % 65536) + ((-W) % 256)
    elif t == 3:
        cases = r.sample(range(5), 3)
        c1, c2, c3 = cases
        d = r.randint(0, 6)
        A1, A2, A3, A4, L = [r.randint(1, 9) for _ in range(5)]
        src = f"""let out = 0.0;
function update() {{
  const d = {N_(d)};
  let s = 0.0;
  switch (d) {{
    case {N_(c1)}: s += {N_(A1)};
    case {N_(c2)}: s += {N_(A2)}; break;
    case {N_(c3)}: s += {N_(A3)}; break;
    default: s += {N_(A4)};
  }}
  out = s + {N_(L)};
}}
"""
        if d == c1: s = A1 + A2
        elif d == c2: s = A2
        elif d == c3: s = A3
        else: s = A4
        exp = s + L
    elif t == 4:
        Nn = r.randint(1, 4)
        K = r.randint(0, Nn + 1)
        arr = [r.randint(1, 4) for _ in range(3)]
        skip = r.randint(1, 5)
        L = r.randint(3, 5)
        J = r.randint(2, 6)
        src = f"""function f(n: number): number {{
  let s = 0.0;
  for (let i = 0; i < n; i++) {{
    switch (i % 3.0) {{
      case 0.0: s += 1.0; break;
      case 1.0: s += 2.0; break;
      default: s += 3.0;
    }}
    if (i == {N_(K)}) {{ return s + 10.0; }}
  }}
  return s;
}}
let out = 0.0;
function update() {{
  let s = 0.0;
  const arr = [{', '.join(N_(v) for v in arr)}];
  for (const v of arr) {{ if (v == {N_(skip)}) {{ continue; }} s += v; }}
  let j = 0.0;
  do {{
    j += 1.0;
    if (j == {N_(J)}) {{ continue; }}
    s += j;
    }} while (j < {N_(L)});
  out = s + f({N_(Nn)});
}}
"""
        # fix do-while closing brace formatting above (extra indent safe)
        s1 = sum(v for v in arr if v != skip)
        j = 0
        s2 = 0
        while True:
            j += 1
            if j != J: s2 += j
            if not (j < L): break
        fs = 0
        ret = None
        for i in range(Nn):
            m = i % 3
            fs += 1 if m == 0 else (2 if m == 1 else 3)
            if i == K:
                ret = fs + 10
                break
        fval = ret if ret is not None else fs
        exp = s1 + s2 + fval
    elif t == 5:
        N = r.randint(3, 5)
        P, Q, R, Z = r.randint(1, 3), r.randint(1, 5), r.randint(7, 9), r.randint(11, 13)
        src = f"""let out = 0.0;
function update() {{
  const a = [];
  for (let i = 0; i < {N_(N)}; i++) {{ a.push(i * {N_(P)} + {N_(Q)}); }}
  a[1] = {N_(R)};
  a.push({N_(Z)});
  const x = a.pop();
  out = a.length + a[0] + a[1] + a[{N_(N - 1)}] + x;
}}
"""
        exp = N + Q + R + ((N - 1) * P + Q) + Z
    elif t == 6:
        A, B, C = r.sample(range(1, 9), 3)
        I = r.randint(0, 2)
        K = r.randint(2, 6)
        M = r.randint(0, 3)
        src = f"""class ItemF {{
  v: number = 0.0;
  constructor(v: number) {{ this.v = v; }}
  get(): number {{ return this.v; }}
}}
let out = 0.0;
function update() {{
  const a = [new ItemF({N_(A)}), new ItemF({N_(B)}), new ItemF({N_(C)})];
  let s = 0.0;
  outer: for (let i = 0; i < 3; i++) {{
    const it = a[i];
    s += it.get();
    if (i == {N_(I)}) {{ continue outer; }}
    s += 1.0;
  }}
  let k = 0.0;
  do {{
    k += 1.0;
    if (k == {N_(K)}) {{ break; }}
    s += k;
  }} while (k < 5.0);
  let d = 0.0;
  switch ({N_(M)}) {{
    case 1: d += 2.0;
    case 2: d += 3.0; break;
    default: d += 4.0;
  }}
  out = s + d + a.length;
}}
"""
        s = [A, B, C][0] + [A, B, C][1] + [A, B, C][2]
        for i in range(3):
            if i != I: s += 1
        k = 0
        while True:
            k += 1
            if k == K: break
            s += k
            if not (k < 5): break
        d = 5 if M == 1 else (3 if M == 2 else 4)
        exp = s + d + 3
    else:
        A, B = r.randint(1, 4), r.randint(1, 4)
        N = r.randint(2, 5)
        src = f"""let out = 0.0;
function makeAdder(k: number) {{ let t = 0.0; return (x: number) => {{ t = t + x * k; return t; }}; }}
function update() {{
  const a = makeAdder({N_(A)});
  const b = makeAdder({N_(B)});
  let s = 0.0;
  for (let i = 0; i < {N_(N)}; i++) {{ s += a(i) + b(i); }}
  out = s;
}}
"""
        exp = (A + B) * sum(i * (i + 1) // 2 for i in range(N))
    src = f"// expect: {exp}\n" + src
    return src, float(exp)

fuzz_jobs = []
for idx in range(FUZZ_N):
    src, exp = gen_fuzz(idx)
    f = FUZZDIR / f"fuzz_{idx:03d}.ts"
    f.write_text(src)
    fuzz_jobs.append((f, f"fuzz_{idx:03d}", 3, exp, False, True))
print(f"[fuzz] {FUZZ_N} generated programs on all tiers")
fuzz_pass = 0
fuzz_fail = []
with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
    futs = {ex.submit(check_program, str(f), nm, frames, exp, True, ver): nm
            for f, nm, frames, exp, _t, ver in fuzz_jobs}
    for fut in concurrent.futures.as_completed(futs):
        nm = futs[fut]
        try:
            fut.result()
            fuzz_pass += 1
        except Exception as e:
            fuzz_fail.append((nm, str(e)))

if ONLY_FUZZ:
    print(f"[fuzz] PASS {fuzz_pass}/{FUZZ_N} FAIL {len(fuzz_fail)}")
    for nm, e in fuzz_fail[:30]:
        print(f"  FAIL {nm}: {e}")
    ok = not fuzz_fail
    if ok:
        print(f"PASS: ts_completeness fuzz_only fuzz={fuzz_pass}/{FUZZ_N}")
        shutil.rmtree(WORK, ignore_errors=True)
        sys.exit(0)
    else:
        print(f"FAIL: ts_completeness fuzz_only fuzz={fuzz_pass}/{FUZZ_N} work={WORK}")
        sys.exit(1)

# ---------------------------------------------------------------------------
# 360-frame canonical 3-tier differential + Merkle + save/load rollback
# ---------------------------------------------------------------------------
long_errors = []
long_info = {}
long_src = CONF_DIR / "long_diff.ts"
if not long_src.exists():
    long_errors.append("demo/ts_completeness/long_diff.ts missing")
else:
    try:
        d = ITEMS / "long_diff"
        d.mkdir(parents=True, exist_ok=True)
        verify_ssa(str(long_src), d, "long_diff")
        cart = d / "long_diff.libyte"
        r = run([LILAC, "build", str(long_src), "-o", cart], cwd=ROOT)
        if r.returncode != 0:
            raise RuntimeError("long build failed: " + (r.stdout + r.stderr).strip()[-400:])
        vm360 = run_vm(cart, 360, d)
        sr = vm360.get("simroot")
        if not sr or sr["frame"] != 360 or sr["windows"] < 250 or not sr["eq"] or sr["tree"] != sr["full"]:
            raise RuntimeError(f"Merkle simroot check failed: {sr}")
        long_info["hash"] = vm360["hash"]
        long_info["windows"] = sr["windows"]
        long_info["root"] = sr["tree"]
        wh = run_wasm(cart, 360, d)
        if wh != vm360["hash"]:
            raise RuntimeError(f"long WASM hash {wh} != VM {vm360['hash']}")
        ch = run_aot("c", long_src, d, "long_diff", 360, vm360["hash"])
        lh = run_aot("llvm", long_src, d, "long_diff", 360, vm360["hash"])
        long_info["tiers"] = [vm360["hash"], wh, ch, lh]
        # WASM save at frame 0 -> 60 -> load -> 60 == 60; 61 differs.
        mjs = d / "rollback.mjs"
        mjs.write_text("""
import fs from "node:fs";
const [WASM, CART] = process.argv.slice(2);
const { instance } = await WebAssembly.instantiate(fs.readFileSync(WASM), {});
const ex = instance.exports;
const blob = fs.readFileSync(CART);
let ptr = ex.lila_blob_ptr();
new Uint8Array(ex.memory.buffer, ptr, blob.length).set(blob);
if (ex.lila_init(ptr, blob.length) !== 0) { console.error("init failed"); process.exit(2); }
const need = ex.lila_snapshot_size();
const pages = Math.ceil((need + 65536) / 65536);
const oldBytes = ex.memory.buffer.byteLength;
ex.memory.grow(pages);
const scratch = oldBytes;
const u8 = new Uint8Array(ex.memory.buffer);
if (ex.lila_snapshot_save(scratch, need) !== 0) { console.error("save failed"); process.exit(2); }
const snap = u8.slice(scratch, scratch + need);
const hash = () => BigInt.asUintN(64, BigInt(ex.lila_state_hash())).toString(16).toUpperCase().padStart(16, "0");
const step = (n) => { for (let i = 0; i < n; i++) ex.lila_frame(); };
step(60);
const h60a = hash();
u8.set(snap, scratch);
if (ex.lila_snapshot_load(scratch, need) !== 0) { console.error("load failed"); process.exit(2); }
step(60);
const h60b = hash();
u8.set(snap, scratch);
if (ex.lila_snapshot_load(scratch, need) !== 0) { console.error("reload failed"); process.exit(2); }
step(61);
const h61 = hash();
if (h60a !== h60b) { console.error(`parity FAIL 60a=${h60a} 60b=${h60b}`); process.exit(1); }
if (h61 === h60a) { console.error("anti-vacuous FAIL: 61-step equals 60-step"); process.exit(1); }
console.log(`ROLLBACK 60a=${h60a} 60b=${h60b} 61=${h61} parity=1 step61_differs=1`);
""")
        r = run([node, mjs, WASM, cart], cwd=d, timeout=120)
        txt = (r.stdout + r.stderr).strip()
        if r.returncode != 0 or "parity=1" not in txt or "step61_differs=1" not in txt:
            raise RuntimeError("WASM rollback failed: " + txt[-400:])
        long_info["rollback"] = txt.splitlines()[-1]
        # VM hash at frame 60 should match rollback 60a
        vm60 = run_vm(cart, 60, d)
        m60 = re.search(r"60a=([0-9A-F]{16})", long_info["rollback"])
        if not m60 or m60.group(1) != vm60["hash"]:
            raise RuntimeError(f"rollback h60 {m60.group(1) if m60 else '?'} != VM60 {vm60['hash']}")
    except Exception as e:
        long_errors.append(str(e))

# ---------------------------------------------------------------------------
# Anti-vacuous sabotage legs (input + SSA op) per feature group
# ---------------------------------------------------------------------------
sabotage_specs = [
    ("classes", "case_03_class_field_default_expr.ts", "2.0 * 3.0", "2.0 * 4.0"),
    ("closures", "case_15_closure_counter.ts", "make(10.0)", "make(20.0)"),
    ("typed_arrays", "case_29_ta_f32_store_load.ts", "a[0] = 1.5;", "a[0] = 2.5;"),
    ("control_flow", "case_43_switch_fallthrough.ts", "out += 10.0;", "out += 11.0;"),
    ("arrays_pools", "case_69_array_grow_push.ts", "a.push(i);", "a.push(i * 2);"),
]
sab_pass = 0
sab_fail = []
for group, fname, old, new in sabotage_specs:
    try:
        srcf = CONF_DIR / fname
        orig = srcf.read_text()
        if old not in orig:
            raise RuntimeError(f"sabotage marker {old!r} not in {fname}")
        mut = orig.replace(old, new, 1)
        if mut == orig or new not in mut:
            raise RuntimeError("input sabotage did not land")
        mf = SABDIR / (group + ".ts")
        mf.write_text(mut)
        m = re.search(r"//\s*expect:\s*([0-9+\-eE.]+)", mut)
        exp = float(m.group(1))
        # Mutated valid TS must lower, verify, build, run; gate must fail on score.
        try:
            check_program(str(mf), "sab_" + group, 3, exp, tiers=False, verify=True)
            raise RuntimeError("mutated input was NOT caught by expectation check")
        except RuntimeError as ce:
            if "expect mismatch" not in str(ce):
                raise RuntimeError("mutated input failed for wrong reason: " + str(ce))
        # SSA op sabotage: mutate a verified JSON module and require verifier reject.
        jf = SABDIR / (group + ".json")
        r = run([LILAC, "ssa", str(srcf), "--format", "json", "--out", jf], cwd=ROOT)
        if r.returncode != 0 or not jf.exists():
            raise RuntimeError("ssa json generation failed")
        js = jf.read_text()
        om = re.search(r'"op":"[^"]+"', js)
        if not om:
            raise RuntimeError("no SSA op found to sabotage")
        bad = js[:om.start()] + '"op":"bogus_sabotage_op"' + js[om.end():]
        if bad == js or '"bogus_sabotage_op"' not in bad:
            raise RuntimeError("SSA op sabotage did not land")
        bf = SABDIR / (group + ".bad.json")
        bf.write_text(bad)
        rv = run([LILAC, "ssa", "--verify", str(bf)], cwd=ROOT)
        if rv.returncode == 0 or "E_SSA" not in (rv.stdout + rv.stderr):
            raise RuntimeError("SSA verifier did not reject sabotaged op")
        sab_pass += 1
    except Exception as e:
        sab_fail.append((group, str(e)))

# ---------------------------------------------------------------------------
# Timing: median of >=5 runs of a fixed 16-case lower+verify+codegen workload
# ---------------------------------------------------------------------------
timing_runs = 5
sample_files = sorted(CONF_DIR.glob("case_*.ts"))
step = max(1, len(sample_files) // 16)
sample_files = sample_files[::step][:16]
timing_ms = []
t_err = None
for _ in range(timing_runs):
    t0 = time.perf_counter()
    for i, f in enumerate(sample_files):
        out = WORK / "timing" / (f.stem + ".libyte")
        out.parent.mkdir(parents=True, exist_ok=True)
        r = run([LILAC, "build", str(f), "-o", out], cwd=ROOT, timeout=120)
        if r.returncode != 0:
            t_err = f"timing build failed for {f.name}: " + (r.stdout + r.stderr).strip()[-200:]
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
print(f"[conformance] PASS {conf_pass}/{len(conf_files)} FAIL {len(conf_fail)}")
for nm, e in conf_fail[:30]:
    print(f"  FAIL {nm}: {e}")
if len(conf_fail) > 30:
    print(f"  ... {len(conf_fail)-30} more conformance failures")
print(f"[fuzz] PASS {fuzz_pass}/{FUZZ_N} FAIL {len(fuzz_fail)}")
for nm, e in fuzz_fail[:30]:
    print(f"  FAIL {nm}: {e}")
if len(fuzz_fail) > 30:
    print(f"  ... {len(fuzz_fail)-30} more fuzz failures")
if long_errors:
    print("[long] FAIL " + "; ".join(long_errors))
else:
    print(f"[long] PASS 360f hash={long_info['hash']} tiers_equal=4/4 merkle_root={long_info['root']} "
          f"merkle_windows={long_info['windows']} stack_last=0 rollback=\"{long_info['rollback']}\"")
print(f"[sabotage] PASS {sab_pass}/{len(sabotage_specs)} FAIL {len(sab_fail)}")
for g, e in sab_fail:
    print(f"  FAIL sabotage {g}: {e}")
if timing is None:
    print(f"[timing] FAIL {t_err}")
else:
    print(f"[timing] PASS workload={timing['n']}_cases runs={timing['runs']} "
          f"median={timing['median']:.1f}ms min={timing['min']:.1f}ms max={timing['max']:.1f}ms "
          f"spread={timing['spread']:.1f}ms ({timing['spread_pct']:.1f}%)")

ok = (not conf_fail and not fuzz_fail and not long_errors and not sab_fail and timing is not None)
if ok:
    print(f"PASS: ts_completeness conformance={conf_pass}/{len(conf_files)} fuzz={fuzz_pass}/{FUZZ_N} "
          f"long=1 sabotage={sab_pass}/{len(sabotage_specs)} timing_median={timing['median']:.1f}ms")
    shutil.rmtree(WORK, ignore_errors=True)
    sys.exit(0)
else:
    print(f"FAIL: ts_completeness conformance={conf_pass}/{len(conf_files)} fuzz={fuzz_pass}/{FUZZ_N} "
          f"long={0 if long_errors else 1} sabotage={sab_pass}/{len(sabotage_specs)} work={WORK}")
    sys.exit(1)
PY
