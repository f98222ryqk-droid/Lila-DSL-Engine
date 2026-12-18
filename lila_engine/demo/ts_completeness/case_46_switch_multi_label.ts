// expect: 11
let out = 0.0;
function update() { const d = 2.0; switch (d) { case 1.0: case 2.0: out = 11.0; break; default: out = 3.0; } }
