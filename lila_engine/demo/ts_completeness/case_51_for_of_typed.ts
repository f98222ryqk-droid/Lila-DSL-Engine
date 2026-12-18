// expect: 12
let out = 0.0;
function update() { const a = new Uint16Array(3.0); a[0] = 3.0; a[1] = 4.0; a[2] = 5.0; for (const v of a) { out += v; } }
