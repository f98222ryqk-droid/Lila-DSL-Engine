// expect: 4464
let out = 0.0;
function update() { const a = new Uint16Array(2.0); a[0] = 70000.0; out = a[0]; }
