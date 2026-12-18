// expect: 7
let out = 0.0;
function outer(n: number) { let base = 1.0; function fact(k: number): number { if (k <= 1.0) { return base; } return k * fact(k - 1.0); } function plus(k: number) { return fact(k) + base; } return plus(n); }
function update() { out = outer(3.0); }
