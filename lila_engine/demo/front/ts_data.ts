// demo/front/ts_data.ts — module-level let/const, whole numbers, bools,
// for/while loops, `j++`, `+=`, `===` and an if/else chain.
//
// `const SIZE = 4;` becomes a LILA global with the width the literal
// implies (a whole number fits u16). LILA has no const: the value lives in
// the cart's flat state and update() may write it.

const SIZE = 4;
let score = 0;
let alive = true;

function update() {
    for (let i = 0; i < SIZE; i++) {
        score += i;
    }
    let j = 0;
    while (j < 3) {
        j++;
        score += 1;
    }
    if (score > 1000 && alive === true) {
        alive = false;
    } else if (score < 0) {
        score = 0;
    }
}
