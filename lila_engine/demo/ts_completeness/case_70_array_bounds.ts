// expect: 6
let out = 0.0;
function update() { const a = [6.0, 7.0]; a[-1] = 10.0; a[4] = 10.0; out = a[0] + a[-1] + a[4]; }
