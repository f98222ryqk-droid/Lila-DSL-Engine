// expect: 5
let out = 0.0;
function update() { let i = 0.0; do { i += 1.0; if (i == 3.0) { out += 3.0; break; } out += 1.0; } while (i < 10.0); }
