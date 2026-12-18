// expect: 7
let out = 0.0;
function update() { const a = new Float32Array(5.0); a[4] = 2.0; out = a.length + a[4]; }
