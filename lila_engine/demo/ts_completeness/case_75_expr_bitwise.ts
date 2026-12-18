// expect: 40
let out = 0.0;
function update() { const a = 12.0; const b = 10.0; out = (a & b) + (a | b) + (a ^ b) + (1.0 << 3.0) + (16.0 >> 2.0); }
