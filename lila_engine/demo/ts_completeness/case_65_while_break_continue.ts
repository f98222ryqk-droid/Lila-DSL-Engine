// expect: 10
let out = 0.0;
function update() { let i = 0.0; while (i < 10.0) { i += 1.0; if (i == 3.0) { continue; } if (i == 6.0) { break; } out += 1.0; } out += 6.0; }
