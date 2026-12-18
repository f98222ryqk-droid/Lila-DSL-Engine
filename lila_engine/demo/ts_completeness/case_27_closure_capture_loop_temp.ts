// expect: 16
let out = 0.0;
function sumWith(f: (x: number) => number, n: number) { let s = 0.0; for (let i = 0; i < n; i++) { s = s + f(i); } return s; }
function update() { const k = 2.0; const f = (x: number) => x * k + 1.0; out = sumWith(f, 4.0); }
