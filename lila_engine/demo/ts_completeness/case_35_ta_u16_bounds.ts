// expect: 7
let out = 0.0;
function update() { const a = new Uint16Array(2.0); a[1] = 7.0; a[4] = 100.0; a[-2] = 3.0; out = a[1] + a[4] + a[-2]; }
