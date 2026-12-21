import sys
mode = sys.argv[1]
if mode == "probe":
    def load(p):
        raw = open(p, 'rb').read().split(b'\n', 3)
        w, h = map(int, raw[1].split())
        return w, raw[3]
    w, b = load(sys.argv[2])
    _, l = load(sys.argv[3])
    def px(buf, x, y):
        i = (y * w + x) * 3
        return tuple(buf[i:i + 3])
    probes = {'inside': (49, 41), 'mid': (64, 41), 'outside': (74, 41)}
    base = {k: px(b, *v) for k, v in probes.items()}
    lit = {k: px(l, *v) for k, v in probes.items()}
    print("   spot base", base)
    print("   spot lit ", lit)
    assert base['inside'] == (43, 187, 57) and base['mid'] == (43, 187, 57) and base['outside'] == (43, 187, 57)
    assert lit['inside'] == (74, 255, 98), "inside cone probe mismatch"
    assert lit['outside'] == base['outside'], "outside cone probe changed"
    di = lit['inside'][0] - base['inside'][0]
    dm = lit['mid'][0] - base['mid'][0]
    assert dm > 0 and dm < di, "mid rise not between 0 and inside"
elif mode == "sabotage":
    raw = open(sys.argv[2], 'rb').read().split(b'\n', 3)
    w, h = map(int, raw[1].split())
    b = raw[3]
    def px(x, y):
        i = (y * w + x) * 3
        return tuple(b[i:i + 3])
    assert px(49, 41) == px(74, 41) == (43, 187, 57), (px(49, 41), px(74, 41))
elif mode == "paths":
    def load(p):
        raw = open(p, 'rb').read().split(b'\n', 3)
        w, h = map(int, raw[1].split())
        return w, raw[3]
    w, b = load(sys.argv[2])
    _, l = load(sys.argv[3])
    def px(buf, x, y):
        i = (y * w + x) * 3
        return tuple(buf[i:i + 3])
    exp = {'sphere': ((54, 41), (255, 48, 48), (255, 50, 50)),
           'box': ((73, 41), (43, 187, 57), (47, 207, 63)),
           'mesh': ((55, 55), (40, 80, 214), (41, 82, 220)),
           'terrain': ((73, 54), (185, 172, 53), (195, 181, 55))}
    for name, (p, before, after) in exp.items():
        vb = px(b, *p); vl = px(l, *p)
        print("   spot path", name, p, vb, "->", vl)
        assert vb == before and vl == after and vl != vb, (name, vb, vl)
elif mode == "patch":
    p = sys.argv[2]
    s = open(p).read()
    old = 'const cone_q = spotCone(n, L.aim, L.inner_q, L.outer_q);'
    assert s.count(old) == 1
    s = s.replace(old, 'const cone_q: i64 = 0;', 1)
    open(p, 'w').write(s)
