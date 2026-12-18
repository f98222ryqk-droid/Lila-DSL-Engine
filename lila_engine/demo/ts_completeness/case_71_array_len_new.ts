// expect: 12
let out = 0.0;
function update() { const a = new Array(5.0); a[1] = 5.0; a[4] = 5.0; out = a.length + a[1] + a[4] - 3.0; }
