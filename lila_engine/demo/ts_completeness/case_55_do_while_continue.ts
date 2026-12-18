// expect: 4
let out = 0.0;
function update() { let i = 0.0; do { i += 1.0; if (i == 2.0) { continue; } out += i; } while (i < 3.0); }
