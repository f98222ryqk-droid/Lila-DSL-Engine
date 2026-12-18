// expect: 8
let out = 0.0;
function update() { let i = 0.0; outer: while (i < 5.0) { i += 1.0; let j = 0.0; while (j < 3.0) { j += 1.0; if (j == 2.0) { continue outer; } out += 1.0; } } out += 3.0; }
