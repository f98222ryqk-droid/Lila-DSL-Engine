import sys
mode = sys.argv[1]
if mode in ('probe', 'sabotage'):
    def load(p):
        raw = open(p, 'rb').read().split(b'\n', 3)
        w, h = map(int, raw[1].split())
        return w, raw[3]
    w, b = load(sys.argv[2])
    _, l = load(sys.argv[3])
    def px(buf, x, y):
        i = (y * w + x) * 3
        return tuple(buf[i:i + 3])
    lit_px = (50, 41)
    away_px = (56, 41)
    graze_px = (73, 41)
    base_lit = px(b, *lit_px)
    base_away = px(b, *away_px)
    base_graze = px(b, *graze_px)
    out_lit = px(l, *lit_px)
    out_away = px(l, *away_px)
    out_graze = px(l, *graze_px)
    print("   sun base", base_lit, base_away, base_graze)
    print("   sun lit ", out_lit, out_away, out_graze)
    if mode == 'probe':
        assert base_lit == base_away == (255, 48, 48) and base_graze == (43, 187, 57), (base_lit, base_away, base_graze)
        assert out_lit == (255, 57, 57), out_lit
        assert out_away == base_away, "away face changed"
        assert out_graze == base_graze, "grazing face changed; dot 0 clamps to zero"
    else:
        assert out_lit == base_lit == (255, 48, 48), (out_lit, base_lit)
elif mode == 'patch':
    p = sys.argv[2]
    s = open(p).read()
    old = 'if (has_sun) sum += sunTerm(hp, n);'
    assert s.count(old) == 1
    s = s.replace(old, 'if (has_sun) sum += 0;', 1)
    open(p, 'w').write(s)
