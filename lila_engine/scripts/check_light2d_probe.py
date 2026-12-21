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
    centre = (32, 24)
    outside = (100, 24)
    in_edge = (32, 76)
    out_edge = (32, 82)
    print("   centre", px(off, *centre), "->", px(on, *centre),
          "| outside", px(off, *outside), "->", px(on, *outside))
    print("   in_edge", px(off, *in_edge), "->", px(on, *in_edge),
          "| out_edge", px(off, *out_edge), "->", px(on, *out_edge))
    if mode == 'probe':
        assert px(off, *centre) == (128, 128, 255)
        assert px(on, *centre) == (255, 255, 255), "centre not lit"
        assert px(off, *outside) == px(on, *outside) == (128, 128, 255), "outside changed"
        assert px(off, *in_edge) == (128, 128, 255)
        assert px(on, *in_edge) == (141, 141, 255), "inside edge not lit"
        assert px(off, *out_edge) == px(on, *out_edge) == (128, 128, 255), "outside edge changed"
        assert px(on, *in_edge) != px(on, *out_edge), "no soft edge inside sprite"
    else:
        assert px(on, *centre) == (128, 128, 255), "sabotaged lit sprite != unlit"
        assert px(on, *in_edge) == (128, 128, 255), "sabotaged edge != unlit"
elif mode == 'patch':
    p = sys.argv[2]
    s = open(p).read()
    old = '''pub fn applyLight2D(px: i32, py: i32, rgba: u32) u32 {
    if (comptime !@import("engine_config.zig").LIGHTS_2D) return rgba;
    if (n_lights2d == 0) return rgba;
    const px8: i64 = (@as(i64, px) << 8) + 128;
    const py8: i64 = (@as(i64, py) << 8) + 128;
    var tr: i64 = 0; var tg: i64 = 0; var tb: i64 = 0;
    var i: u32 = 0;
    while (i < n_lights2d) : (i += 1) {
        const L = lights2d[i];
        const dx: i64 = px8 - @as(i64, L.x);
        const dy: i64 = py8 - @as(i64, L.y);
        const r2: i64 = dx * dx + dy * dy;
        const rr: i64 = @as(i64, L.radius) * @as(i64, L.radius);
        if (r2 >= rr) continue;
        const denom_q8: i64 = @max(256, (r2 + 128) >> 8);
        const inten: i64 = @max(0, @as(i64, L.intensity));
        const att_q12: i64 = @divTrunc(inten * 4096, denom_q8);
        tr += (@as(i64, (L.rgba >> 24) & 0xFF) * att_q12) >> 12;
        tg += (@as(i64, (L.rgba >> 16) & 0xFF) * att_q12) >> 18;
        tb += (@as(i64, (L.rgba >> 8) & 0xFF) * att_q12) >> 12;
    }
    const sr: i64 = (rgba >> 24) & 0xFF;
    const sg: i64 = (rgba >> 16) & 0xFF;
    const sb: i64 = (rgba >> 8) & 0xFF;
    const nr: u32 = @intCast(@min(255, sr + ((sr * @min(tr, 255)) >> 8)));
    const ng: u32 = @intCast(@min(255, sg + ((sg * @min(tg, 255)) >> 8)));
    const nb: u32 = @intCast(@min(255, sb + ((sb * @min(tb, 255)) >> 8)));
    return (nr << 24) | (ng << 16) | (nb << 8) | (rgba & 0xFF);
}'''
    # exact body in source (tg shift is >> 12; build old from source slice instead)
    start = s.index('pub fn applyLight2D(px: i32, py: i32, rgba: u32) u32 {')
    end = s.index('\n/// Per-frame reset', start)
    body = s[start:end]
    new = '''pub fn applyLight2D(px: i32, py: i32, rgba: u32) u32 {
    _ = px;
    _ = py;
    return rgba;
}'''
    assert 'att_q12' in body
    open(p, 'w').write(s[:start] + new + s[end:])
