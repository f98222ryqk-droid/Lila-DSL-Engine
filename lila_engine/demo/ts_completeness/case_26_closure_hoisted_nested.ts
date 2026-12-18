// expect: 13
let out = 0.0;
function outer(n: number) { return inner(n) + 1.0; function inner(k: number) { return k * 3.0; } }
function update() { out = outer(4.0); }
