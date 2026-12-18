// expect: 24
let out = 0.0;
function a(x: number) { let y = 2.0; function b(z: number) { let w = 3.0; function c(q: number) { return x + y + z + w + q; } return c(z + 1.0); } return b(4.0); }
function update() { out = a(10.0); }
