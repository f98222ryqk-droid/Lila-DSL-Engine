// expect: 24
let out = 0.0;
function outer(a: number) { let b = 2.0; function inner(y: number) { b = b + 1.0; return a + b + y; } return inner(3.0) + inner(4.0); }
function update() { out = outer(5.0); }
