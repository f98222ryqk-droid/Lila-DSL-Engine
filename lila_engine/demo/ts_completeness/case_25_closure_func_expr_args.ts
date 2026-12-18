// expect: 15
let out = 0.0;
function update() { const f = function(a: number, b: number) { return a * 2.0 + b; }; out = f(5.0, 5.0); }
