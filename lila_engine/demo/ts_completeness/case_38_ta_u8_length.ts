// expect: 8
let out = 0.0;
function update() { const a = new Uint8Array(3.0); a[2] = 5.0; out = a.length + a[2]; }
