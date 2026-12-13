// demo/front/ts_switch.ts — switch, flat-record destructuring, Math.hypot.
//
//   switch (x) { case 1: ... break; default: ... }
//       lowers to an if / else-if chain on the discriminant. Every case
//       MUST end in break: a fallthrough is a named rejection.
//   const { x: ax, y: ay } = aim;
//       one plain local per field of a flat record (`aim` is a record
//       literal at module level; its fields are LILA globals).
//   Math.hypot(a, b) -> fixed(fsqrt(f32(a*a + b*b)))

let hp = 10.0;
let mode = 2;
const aim = { x: 3.0, y: 4.0 };

function update() {
    const { x: ax, y: ay } = aim;

    switch (mode) {
        case 0:
            hp += 1.0;
            break;
        case 1:
            hp -= 1.0;
            break;
        default:
            hp += Math.hypot(ax, ay);
            break;
    }

    if (hp > 40.0) {
        hp = 40.0;
    }
}
