// expect: 10
let out = 0.0;
function f(a: number[]): number { for (const v of a) { if (v > 5.0) { return v + 2.0; } } return 0.0; }
function update() { out = f([1.0, 3.0, 5.0, 8.0]); }
