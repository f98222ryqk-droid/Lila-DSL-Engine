// expect: 65535
let out = 0.0;
function update() { const a = new Uint16Array(1.0); a[0] = -1.0; out = a[0]; }
