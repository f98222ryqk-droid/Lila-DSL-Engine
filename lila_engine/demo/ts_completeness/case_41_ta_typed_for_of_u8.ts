// expect: 6
let out = 0.0;
function update() { const a = new Uint8Array(3.0); a[0] = 1.0; a[1] = 2.0; a[2] = 3.0; for (const v of a) { out = out + v; } }
