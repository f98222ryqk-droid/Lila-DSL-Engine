// demo/front/ts_arrays.ts — array literals, cell reads/writes, push, length.
//
// A module-level array literal becomes a fixed LILA array plus a counter:
//   const shots = [0.0, 0.0, 0.0, 0.0];
//   ->  global { arr fixed[4] shots   shots_n: u16 = 0 }
// The literal cells are written once from init(). `push` stores at the
// counter and steps it, and stops at the capacity (LILA never grows).
// `.length` reads the counter.

const shots = [0.0, 0.0, 0.0, 0.0];
const speeds: number[] = [1, 2, 3];

let total = 0.0;

function update() {
    shots.push(1.5);

    let n = shots.length;
    if (n >= 4) {
        shots[0] = 0.0;
    }

    for (let i = 0; i < 3; i++) {
        total += speeds[i];
    }
}
