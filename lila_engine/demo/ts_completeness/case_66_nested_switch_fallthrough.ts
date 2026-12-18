// expect: 27
let out = 0.0;
function update() { const a = 1.0; switch (a) { case 1.0: out += 10.0; switch (a + 1.0) { case 2.0: out += 7.0; case 3.0: out += 8.0; break; default: out += 100.0; } case 2.0: out += 2.0; break; default: out += 50.0; } }
