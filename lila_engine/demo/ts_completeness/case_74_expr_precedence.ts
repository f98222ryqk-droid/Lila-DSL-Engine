// expect: 39
let out = 0.0;
function update() { const a = 2.0; const b = 3.0; const c = 4.0; out = a + b * c * 2.0 + (a + b) * 2.0 + 3.0; }
