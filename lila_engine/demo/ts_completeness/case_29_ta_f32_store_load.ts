// expect: 7.5
let out = 0.0;
function update() { const a = new Float32Array(4.0); a[0] = 1.5; a[2] = 6.0; out = a[0] + a[2]; }
