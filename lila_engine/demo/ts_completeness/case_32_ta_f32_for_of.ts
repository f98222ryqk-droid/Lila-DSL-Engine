// expect: 10
let out = 0.0;
function update() { const a = new Float32Array(4.0); a[0] = 1.0; a[1] = 2.0; a[2] = 3.0; a[3] = 4.0; for (const v of a) { out += v; } }
