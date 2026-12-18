// expect: 12
let out = 0.0;
function update() { const n = 2.0; const a = new Uint16Array(n + 3.0); a[4] = 12.0; out = a[4]; }
