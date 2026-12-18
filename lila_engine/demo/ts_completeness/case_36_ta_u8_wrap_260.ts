// expect: 4
let out = 0.0;
function update() { const a = new Uint8Array(1.0); a[0] = 260.0; out = a[0]; }
