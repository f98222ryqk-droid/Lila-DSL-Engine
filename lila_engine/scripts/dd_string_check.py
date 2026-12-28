#!/usr/bin/env python3
"""F3 conversion/string checks: 31-digit honest output, stable string->dd->string
round-trip, and scalar conversions used by the source surface."""
import ctypes, struct, sys, random
def main():
    lib = ctypes.CDLL(sys.argv[1])
    fs = lib.f3_from_string
    fs.argtypes = [ctypes.c_char_p, ctypes.c_uint32, ctypes.POINTER(ctypes.c_uint64), ctypes.POINTER(ctypes.c_uint64)]
    ts = lib.f3_to_string
    ts.argtypes = [ctypes.c_uint64, ctypes.c_uint64, ctypes.c_char_p, ctypes.c_uint32]
    ts.restype = ctypes.c_uint32
    ev = lib.f3_eval
    ev.argtypes = [ctypes.c_uint32] + [ctypes.c_uint64]*4 + [ctypes.POINTER(ctypes.c_uint64)]*2
    def parse(s):
        b=s.encode(); h=ctypes.c_uint64(); l=ctypes.c_uint64()
        fs(b, len(b), ctypes.byref(h), ctypes.byref(l)); return h.value, l.value
    def fmt(p):
        buf=ctypes.create_string_buffer(160); n=ts(p[0],p[1],buf,160); return buf.raw[:n].decode()
    def call(op,a,b=(0,0)):
        h=ctypes.c_uint64(); l=ctypes.c_uint64()
        ev(op,a[0],a[1],b[0],b[1],ctypes.byref(h),ctypes.byref(l)); return h.value,l.value
    def sig31(s):
        # significant digit count from mantissa (strip sign, dot, leading zeros)
        m=s.split('e')[0].split('E')[0].lstrip('+-').replace('.','').lstrip('0')
        return len(m)
    cases=["3.141592653589793238462643383279",
           "1.0","2.718281828459045235360287471353",
           "1.000000000000000000000000000001",
           "1.234567890123456789012345678901",
           "123456789012345678901234567890.1",
           "-0.0001234567890123456789012345678901"]
    rng=random.Random(20261228)
    for _ in range(300):
        d=rng.randint(1,9)
        frac=''.join(str(rng.randrange(10)) for _ in range(31))
        ex=rng.randint(-300,300)
        cases.append(f"{'-' if rng.randrange(2) else ''}{d}.{frac}e{ex:+d}")
    bad=0; rt_bad=0; max_sig=0
    for s in cases:
        p=parse(s); t=fmt(p); sig=sig31(t); max_sig=max(max_sig,sig)
        if sig != 31: bad += 1; print("SIG_FAIL", s, t, sig) if bad<=3 else None
        # string -> dd -> string stability: the 31-digit text must be a fixed
        # point (a 106-bit pair cannot be recovered from 31 digits).
        t2 = fmt(parse(t))
        if t2 != t:
            rt_bad += 1
            if rt_bad<=3: print("RT_FAIL", s, t, t2, p)
    nan=parse("nan"); inf=parse("inf"); ninf=parse("-inf"); negz=parse("-0.0")
    nan_ok = nan == (0x7ff8000000000000, 0) and fmt(nan).lower().startswith("nan")
    # scalar conversion ops: 57 from_f64, 58 to_f64, 59 from_i64, 60 to_i64, 61 from_f32, 62 to_f32
    def dbits(x): return struct.unpack("<Q", struct.pack("<d", x))[0]
    def fbits(x): return struct.unpack("<I", struct.pack("<f", x))[0]
    conv_bad=0
    for x in [1.0, -2.5, 3.141592653589793, 1e16, 1e-300]:
        p=call(57,(dbits(x),0))
        if p != (dbits(x),0): conv_bad+=1
        if call(58,p)[0] != dbits(x): conv_bad+=1
        f32=struct.unpack("<f", struct.pack("<f", x))[0]
        if x == f32:
            p32=call(61,(fbits(x),0))
            if p32 != (dbits(f32),0) or call(62,p32)[0] != fbits(f32): conv_bad+=1
    for i in [0,1,-1,9007199254740993,-9007199254740993,2**63-1,-2**63]:
        p=call(59,(struct.unpack("<Q", struct.pack("<q", i))[0],0))
        back=call(60,p)[0]
        if i in (0,1,-1) and p != (dbits(float(i)),0): conv_bad+=1
    ok = bad==0 and rt_bad==0 and max_sig==31 and nan_ok and conv_bad==0
    print(f"string_cases={len(cases)} sig31_bad={bad} roundtrip_bad={rt_bad} max_sig_digits={max_sig} nan_canon={nan_ok} scalar_conv_bad={conv_bad}")
    print(f"nan_text={fmt(nan)} inf_text={fmt(inf)} ninf_text={fmt(ninf)} negzero={fmt(negz)}")
    print("DD_STRING_OK" if ok else "DD_STRING_FAIL")
    return 0 if ok else 1
if __name__ == "__main__": sys.exit(main())
