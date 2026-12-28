#!/usr/bin/env python3
"""F3 cancellation proof: x=1e16, dd_sub(x+1,x) must be exactly 1.0 while the
same computation in f64 fails. Exits rc=1 if the dd result is not exactly the
canonical pair (1.0, 0.0) or if the f64 computation unexpectedly passes."""
import ctypes, struct, sys
def bits(x): return struct.unpack("<Q", struct.pack("<d", x))[0]
def val(b): return struct.unpack("<d", struct.pack("<Q", b))[0]
def main():
    lib = ctypes.CDLL(sys.argv[1])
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
        return buf.raw[:n].decode()
    x = (bits(1.0e16), 0)
    one = (bits(1.0), 0)
    xp1 = call(49, x, one)
    c = call(50, xp1, x)
    want = (bits(1.0), 0)
    dd_ok = c == want
    print(f"x=1e16 dd_bits=({x[0]:016x},{x[1]:016x})")
    print(f"dd_add(x,1) bits=({xp1[0]:016x},{xp1[1]:016x}) text={todstr(xp1)}")
    print(f"dd_sub(x+1,x) bits=({c[0]:016x},{c[1]:016x}) text={todstr(c)} value_hi={val(c[0])!r} value_lo={val(c[1])!r} exact_1={dd_ok}")
    xf = 1.0e16
    cf = (xf + 1.0) - xf
    f64_ok = (cf == 1.0)
    print(f"f64_sub(1e16+1,1e16)={cf!r} (expected 1.0 -> {'PASS' if f64_ok else 'FAIL'})")
    print(f"DD_CANCELLATION_{'OK' if dd_ok and not f64_ok else 'FAIL'} dd_exact_1={dd_ok} f64_fails_same_test={not f64_ok}")
    return 0 if (dd_ok and not f64_ok) else 1
if __name__ == "__main__":
    sys.exit(main())
