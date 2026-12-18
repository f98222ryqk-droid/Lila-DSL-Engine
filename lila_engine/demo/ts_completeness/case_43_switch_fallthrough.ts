// expect: 30
let out = 0.0;
function update() { const d = 1.0; switch (d) { case 1.0: out += 10.0; case 2.0: out += 20.0; break; default: out += 100.0; } }
