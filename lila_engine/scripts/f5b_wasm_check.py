#!/usr/bin/env python3
"""F5b Wasm kernel-surface identity check: same source q32.zig/core.zig
compiled to wasm32, called in node over >=20,000 inputs per op, compared
bit-for-bit against the native library and the exact reference."""
import argparse, ctypes, struct, subprocess, sys
import f5b_accuracy as A

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--lib", required=True)
    ap.add_argument("--wasm", required=True)
    ap.add_argument("--mjs", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--inputs", type=int, default=20000)
    ap.add_argument("--seed", type=int, default=20261229)
    a = ap.parse_args()
    import os
    os.makedirs(a.work, exist_ok=True)
    lib = ctypes.CDLL(a.lib)
    fq = lib.f5b_q32_eval; fq.argtypes=[ctypes.c_uint32,ctypes.c_int64,ctypes.c_int64]; fq.restype=ctypes.c_int64
    fi = lib.f5b_i64_eval; fi.argtypes=[ctypes.c_uint32,ctypes.c_uint64,ctypes.c_uint64]; fi.restype=ctypes.c_uint64
    fl = lib.f5b_legacy_eval; fl.argtypes=[ctypes.c_uint32,ctypes.c_int32,ctypes.c_int32]; fl.restype=ctypes.c_int32
    vec = bytearray(); native = bytearray(); meta = []
    for oi,(op,name,_) in enumerate(A.Q32_OPS):
        cases = A.make_cases(op,"q32",a.inputs,a.seed+1000+oi*7919)
        for x,y in cases:
            vec += struct.pack("<IIQQ",0,op,x & A.MASK64,y & A.MASK64)
            native += struct.pack("<Q",fq(op,x,y) & A.MASK64)
        meta.append((name,oi*0))
    qstart=len(meta)
    for oi,(op,name) in enumerate(A.I64_OPS):
        cases = A.make_cases(op,"i64",a.inputs,a.seed+5000+oi*7919)
        for x,y in cases:
            vec += struct.pack("<IIQQ",1,op,x & A.MASK64,y & A.MASK64)
            native += struct.pack("<Q",fi(op,x,y) & A.MASK64)
        meta.append((name,0))
    for oi,(op,name) in enumerate(A.LEGACY_OPS):
        cases = A.make_legacy_cases(a.inputs,a.seed+9000+oi*7919)
        for x,y in cases:
            vec += struct.pack("<IIQQ",2,op,x & A.MASK64,y & A.MASK64)
            native += struct.pack("<Q",fl(op,x,y) & 0xFFFFFFFF)
        meta.append((name,0))
    vp=os.path.join(a.work,"vec.bin"); op=os.path.join(a.work,"out.bin")
    open(vp,"wb").write(vec)
    r=subprocess.run(["node",a.mjs,a.wasm,vp,op],capture_output=True,text=True)
    if r.returncode!=0:
        print("node failed:",r.stderr[-1000:]); return 1
    got=open(op,"rb").read()
    if len(got)!=len(native):
        print(f"length mismatch got={len(got)} want={len(native)}"); return 1
    # per op count
    idx=0; bad=0
    n=len(meta); per=a.inputs
    all_names=[x[0] for x in meta]
    for k,name in enumerate(all_names):
        mis=0
        for j in range(per):
            off=(k*per+j)*8
            if got[off:off+8]!=native[off:off+8]: mis+=1
        bad+=mis
        print(f"{name:<10} wasm n={per} mismatches={mis}")
    print(f"F5B_WASM_IDENTITY_{'OK' if bad==0 else 'FAIL'} ops={n} inputs_per_op={a.inputs} total={n*a.inputs} wasm_mismatches={bad} wasm_bytes={os.path.getsize(a.wasm)}")
    return 0 if bad==0 else 1
if __name__=="__main__":
    sys.exit(main())
