// expect: 4
let out = 0.0;
function update() { const a = new Float32Array(3.0); a[0] = 4.0; a[-1] = 99.0; a[5] = 99.0; out = a[0] + a[-1] + a[5]; }
