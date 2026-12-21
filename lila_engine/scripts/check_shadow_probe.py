import sys
mode = sys.argv[1]
if mode in ('probe', 'sabotage'):
    def load(p):
        raw = open(p, 'rb').read().split(b'\n', 3)
        w, h = map(int, raw[1].split())
        return w, raw[3]
    w, off = load(sys.argv[2])
    _, on = load(sys.argv[3])
    def px(buf, x, y):
        i = (y * w + x) * 3
        return tuple(buf[i:i + 3])
    shadowed = (69, 41)
    lit = (50, 41)
    unlit = (77, 41)
    print("   shadow off", px(off, *shadowed), px(off, *lit), px(off, *unlit))
    print("   shadow on ", px(on, *shadowed), px(on, *lit), px(on, *unlit))
    if mode == 'probe':
        assert px(off, *shadowed) == (255, 68, 68)
        assert px(on, *shadowed) == (255, 48, 48), "shadowed face did not go unlit"
        assert px(on, *lit) == px(off, *lit) == (255, 68, 68), "lit point changed"
        assert px(on, *unlit) == px(off, *unlit) == (255, 48, 48), "unlit point changed"
    else:
        assert px(on, *shadowed) == px(on, *lit) == (255, 68, 68), "sabotaged shadow pixel != lit pixel"
elif mode == 'patch':
    p = sys.argv[2]
    s = open(p).read()
    old = 'return dep > @as(i32, shadow_depth[idx]) + SHADOW_BIAS;'
    assert s.count(old) == 1
    s = s.replace(old, 'return dep < 0 and idx < 0;', 1)
    open(p, 'w').write(s)
