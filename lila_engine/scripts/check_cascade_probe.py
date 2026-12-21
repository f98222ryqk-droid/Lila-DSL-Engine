import sys
mode = sys.argv[1]
if mode in ('probe', 'boundary', 'sabotage'):
    def load(p):
        raw = open(p, 'rb').read().split(b'\n', 3)
        w, h = map(int, raw[1].split())
        return w, raw[3]
    w, single = load(sys.argv[2])
    _, casc = load(sys.argv[3])
    def px(buf, x, y):
        i = (y * w + x) * 3
        return tuple(buf[i:i + 3])
    near = (69, 37)
    far = (70, 60)
    lit = (50, 37)
    boundary = (69, 48)
    print("   near", px(single, *near), "->", px(casc, *near),
          "| far", px(single, *far), "->", px(casc, *far),
          "| lit", px(single, *lit), "->", px(casc, *lit),
          "| boundary", px(single, *boundary), "->", px(casc, *boundary))
    if mode == 'probe':
        assert px(single, *near) == px(casc, *near) == (255, 48, 48), "near shadow changed"
        assert px(single, *far) == (255, 56, 56), "far was shadowed before cascades"
        assert px(casc, *far) == (255, 48, 48), "far shadow not added by cascades"
        assert px(single, *lit) == px(casc, *lit) == (255, 68, 68), "lit point changed"
        assert px(single, *boundary) == px(casc, *boundary) == (255, 48, 48), "boundary changed"
    elif mode == 'boundary':
        _, casc9 = load(sys.argv[4])
        print("   boundary cam -10", px(casc, *boundary), "cam -9", px(casc9, *boundary))
        assert px(casc, *boundary) == px(casc9, *boundary) == (255, 48, 48), "boundary flickered"
    else:
        assert px(casc, *far) == (255, 56, 56), "forced cascade 0 did not remove far shadow"
        assert px(casc, *near) == (255, 48, 48), "near shadow lost under sabotage"
        assert px(casc, *lit) == (255, 68, 68), "lit changed under sabotage"
elif mode == 'patch':
    p = sys.argv[2]
    s = open(p).read()
    old = '''fn cascadeFor(hp: V3) u32 {
    const depth_q8: i32 = @intFromFloat((hp.z - sh_camz) * SHADOW_SCALE);
    if (depth_q8 < CASCADE_SPLIT0_Q8) return 0;
    if (depth_q8 < CASCADE_SPLIT1_Q8) return 1;
    return 2;
}'''
    new = '''fn cascadeFor(hp: V3) u32 {
    _ = hp;
    return 0;
}'''
    assert s.count(old) == 1
    s = s.replace(old, new, 1)
    open(p, 'w').write(s)
