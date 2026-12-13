// demo/front/ts_math.ts — Math calls, loops, and console.log as a no-op.
//
//   Math.sqrt(x) -> fixed(fsqrt(f32(x)))   the engine's exact software root
//   Math.pow(x, 3) -> x * x * x            the optimizer folds it
//   Math.sin(x) / Math.cos(x) -> sin(ang(x)) / cos(ang(x))   the LUT takes ang
//   Math.abs/min/max/floor/ceil/round -> the LILA intrinsics
//   Math.min(a, b, c) / Math.max(a, b, c) -> min(min(a, b), c)  (LILA's are binary)
//   mixed widths compare and mix freely: `fixed` against `u16`, ints in a sum
//   Math.hypot(a, b[, c]) -> fixed(fsqrt(f32(a*a + b*b [+ c*c])))
//   Math.atan2(y, x) -> atan2(y, x)          the engine's CORDIC opcode
//                  The result is an ANGLE (4096 units per turn, 0 = up,
//                  clockwise), not a radian number. A plain number needs
//                  the conversion: Lila.rad(angle) -> radians.
//   console.log(...) -> dropped, and the arguments are never evaluated

let x = 16.0;
let y = 16.0;
const N = 8;

function update() {
    for (let i = 0; i < N; i++) {
        x += 1.0;
    }

    let j = 0;
    while (j < 4) {
        y += 2.0;
        j++;
    }

    const d = Math.sqrt(x * x + y * y);
    const p = Math.pow(2, 3);
    const a = Math.abs(d - p);
    const s = Math.sin(x);
    const c = Math.cos(y);
    const lo = Math.min(d, p);
    const hi = Math.max(d, p);
    const lo3 = Math.min(d, p, y);
    const hi3 = Math.max(d, p, N);
    const fl = Math.floor(d);
    const ce = Math.ceil(d);
    const ro = Math.round(d);
    // aim: the engine angle of the vector (x-48, y-32); Lila.rad turns it
    // into a plain radians number, so ordinary math below is safe
    const aim = Math.atan2(y - 32.0, x - 48.0);
    const aimRad = Lila.rad(aim);
    if (aimRad > 0.5 && Math.hypot(x - 48.0, y - 32.0) > 4.0) {
        y += aimRad * 0.25;
    }
    if (d > N && y < 64) {
        x = x + (fl + ce + ro) * 0.5;
    }

    console.log("pos", x, y, d, p, a, s, c, lo, hi);
    console.log(`at ${x},${y}`);
}
