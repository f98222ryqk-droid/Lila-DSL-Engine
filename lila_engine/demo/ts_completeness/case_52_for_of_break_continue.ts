// expect: 8
let out = 0.0;
function update() { const a = [1.0, 2.0, 3.0, 4.0, 5.0]; for (const v of a) { if (v == 2.0) { continue; } if (v == 5.0) { break; } out += v; } }
