// expect: 20
let out = 0.0;
function update() { const d = 8.0; switch (d) { case 1.0: out = 1.0; break; default: out += 5.0; case 2.0: out += 15.0; break; } }
