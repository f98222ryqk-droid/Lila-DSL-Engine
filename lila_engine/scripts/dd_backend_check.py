#!/usr/bin/env python3
"""F3 backend identity: VM == C AOT == LLVM AOT == Wasm kernel surface.

Reconstructs the 20,000 deterministic dd inputs used by demo/dd_backend.lila
(the f64 formula for a and b), computes the expected 31-digit print lines
with the native f3_eval + f3_to_string, and compares:
  - VM printed dd lines;
  - C AOT run.log (interpreter pass + AOT pass; both halves);
  - LLVM AOT run.log (both halves);
  - the Wasm kernel surface on every raw op call used for those inputs
    (native f3_eval vs Wasm f3_eval_wasm bits, 0 mismatches).
"""
import argparse, ctypes, struct, subprocess, sys, os

def bits(x): return struct.unpack("<Q", struct.pack("<d", x))[0]
def val(b): return struct.unpack("<d", struct.pack("<Q", b))[0]

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lib", required=True)
    ap.add_argument("--wasm", required=True)
    ap.add_argument("--mjs", required=True)
    ap.add_argument("--vm-out", required=True)
    ap.add_argument("--c-log", required=True)
    ap.add_argument("--ll-log", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--inputs", type=int, default=20000)
    args = ap.parse_args()
    lib = ctypes.CDLL(args.lib)
    f = lib.f3_eval
    f.argtypes = [ctypes.c_uint32] + [ctypes.c_uint64] * 4 + [ctypes.POINTER(ctypes.c_uint64)] * 2
    fst = lib.f3_to_string
    fst.argtypes = [ctypes.c_uint64, ctypes.c_uint64, ctypes.c_char_p, ctypes.c_uint32]
    fst.restype = ctypes.c_uint32
    def call(op, a, b):
        oh = ctypes.c_uint64(); ol = ctypes.c_uint64()
        f(op, a[0], a[1], b[0], b[1], ctypes.byref(oh), ctypes.byref(ol))
        return oh.value, ol.value
    def todstr(pair):
        buf = ctypes.create_string_buffer(128)
        n = fst(pair[0], pair[1], buf, 128)
        return "dd " + buf.raw[:n].decode()
    one = (bits(1.0), 0)
    two = (bits(2.0), 0)
    expected = []
    records = []   # (op, a, b, expected pair)
    for i in range(args.inputs):
        t = float(i)
        af = t * 0.000317 - 3.17
        bf = t * 0.000193 + 0.7
        a = (bits(af), 0)
        b = (bits(bf), 0)
        r1 = call(49, a, b); records.append((49, a, b, r1)); expected.append(todstr(r1))
        r2 = call(50, a, b); records.append((50, a, b, r2)); expected.append(todstr(r2))
        r3 = call(51, a, b); records.append((51, a, b, r3)); expected.append(todstr(r3))
        den = call(49, b, two)
        r4 = call(52, a, den); records.append((52, a, den, r4)); expected.append(todstr(r4))
        aa = call(51, a, a); bb = call(51, b, b)
        s0 = call(49, aa, bb); s1 = call(49, s0, one); r5 = call(53, s1, (0, 0))
        records.append((51, a, a, aa)); records.append((51, b, b, bb))
        records.append((49, aa, bb, s0)); records.append((49, s0, one, s1))
        records.append((53, s1, (0, 0), r5)); expected.append(todstr(r5))
    vm_lines = [l.strip() for l in open(args.vm_out, errors="replace") if l.startswith("dd ")]
    def log_lines(p):
        return [l.strip() for l in open(p, errors="replace") if l.startswith("dd ")]
    c_all = log_lines(args.c_log); ll_all = log_lines(args.ll_log)
    N = len(expected)
    vm_bad = sum(1 for a, b in zip(vm_lines, expected) if a != b) + abs(len(vm_lines) - N)
    c_bad = 0
    if len(c_all) < 2 * N:
        c_bad += 2 * N - len(c_all)
    else:
        c_bad += sum(1 for a, b in zip(c_all[:N], expected) if a != b)
        c_bad += sum(1 for a, b in zip(c_all[N:2*N], expected) if a != b)
    ll_bad = 0
    if len(ll_all) < 2 * N:
        ll_bad += 2 * N - len(ll_all)
    else:
        ll_bad += sum(1 for a, b in zip(ll_all[:N], expected) if a != b)
        ll_bad += sum(1 for a, b in zip(ll_all[N:2*N], expected) if a != b)
    print(f"backend_lines={N} vm_mismatches={vm_bad} c_aot_mismatches={c_bad} llvm_aot_mismatches={ll_bad} vm_lines={len(vm_lines)} c_lines={len(c_all)} ll_lines={len(ll_all)}")
    # Wasm kernel surface: same raw op-call set (all records used above).
    os.makedirs(args.work, exist_ok=True)
    vec_path = os.path.join(args.work, "dd_wasm_vec.bin")
    out_path = os.path.join(args.work, "dd_wasm_out.bin")
    with open(vec_path, "wb") as fv:
        for (op, a, b, _r) in records:
            fv.write(struct.pack("<IQQQQ", op, a[0], a[1], b[0], b[1]))
    res = subprocess.run(["node", args.mjs, args.wasm, vec_path, out_path], capture_output=True, text=True)
    if res.returncode != 0:
        print("WASM_RUN_FAIL", res.stdout, res.stderr)
        return 1
    outb = open(out_path, "rb").read()
    if len(outb) != len(records) * 16:
        print(f"WASM_OUTPUT_SIZE_FAIL got={len(outb)} want={len(records)*16}")
        return 1
    wasm_bad = 0
    first = []
    for i, (op, a, b, r) in enumerate(records):
        gh, gl = struct.unpack_from("<QQ", outb, i * 16)
        if (gh, gl) != r:
            wasm_bad += 1
            if len(first) < 3:
                first.append((i, op, r, (gh, gl)))
    print(f"wasm_kernel_calls={len(records)} wasm_mismatches={wasm_bad}")
    for x in first:
        print("  wasm mismatch", x)
    ok = (vm_bad == 0 and c_bad == 0 and ll_bad == 0 and wasm_bad == 0)
    print(f"DD_BACKEND_IDENTITY_{'OK' if ok else 'FAIL'} vm={vm_bad} c_aot={c_bad} llvm_aot={ll_bad} wasm={wasm_bad}")
    return 0 if ok else 1

if __name__ == "__main__":
    sys.exit(main())
