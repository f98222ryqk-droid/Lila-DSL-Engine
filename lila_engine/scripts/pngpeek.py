#!/usr/bin/env python3
"""pngpeek.py — decode the runner's stored-block PNGs and print probe pixels."""
import struct, sys, zlib

def decode_png(path):
    data = open(path, "rb").read()
    assert data[:8] == b"\x89PNG\r\n\x1a\n", "not a png"
    pos, w, h, bd, ct = 8, 0, 0, 0, 0
    idat = b""
    while pos < len(data):
        ln, typ = struct.unpack(">I4s", data[pos:pos+8])
        chunk = data[pos+8:pos+8+ln]
        if typ == b"IHDR":
            w, h, bd, ct = struct.unpack(">IIBB", chunk[:10])
            assert bd == 8 and ct == 6, f"unexpected {bd=} {ct=}"
        elif typ == b"IDAT":
            idat += chunk
        pos += 12 + ln
    raw = zlib.decompress(idat)
    stride = w * 4
    fb = bytearray(w * h * 4)
    prev = bytearray(stride)
    p = 0
    for y in range(h):
        f = raw[p]; p += 1
        row = bytearray(raw[p:p+stride]); p += stride
        if f == 0:
            pass
        elif f == 1:  # sub
            for i in range(4, stride):
                row[i] = (row[i] + row[i-4]) & 255
        elif f == 2:  # up
            for i in range(stride):
                row[i] = (row[i] + prev[i]) & 255
        elif f == 3:  # average
            for i in range(stride):
                left = row[i-4] if i >= 4 else 0
                row[i] = (row[i] + ((left + prev[i]) >> 1)) & 255
        elif f == 4:  # paeth
            for i in range(stride):
                a = row[i-4] if i >= 4 else 0
                b = prev[i]
                cc = prev[i-4] if i >= 4 else 0
                pa, pb, pc = abs(b - cc), abs(a - cc), abs(a + b - 2*cc)
                pr = a if (pa <= pb and pa <= pc) else (b if pb <= pc else cc)
                row[i] = (row[i] + pr) & 255
        else:
            raise AssertionError(f"filter {f}")
        fb[y*stride:(y+1)*stride] = row
        prev = row
    return w, h, fb

if __name__ == "__main__":
    w, h, fb = decode_png(sys.argv[1])
    for arg in sys.argv[2:]:
        x, y = map(int, arg.split(","))
        i = (y * w + x) * 4
        print(f"({x},{y}) = ({fb[i]},{fb[i+1]},{fb[i+2]},{fb[i+3]}) #{fb[i]:02x}{fb[i+1]:02x}{fb[i+2]:02x}{fb[i+3]:02x}")
