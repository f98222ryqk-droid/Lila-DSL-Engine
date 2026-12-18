// expect: 1
let out = 0.0;
function f(n: number): number { let s = 0.0; for (let i = 0; i < n; i++) { if (i == 2.0) { return s; } s += i; } return 99.0; }
function update() { out = f(5.0); }
