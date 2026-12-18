// expect: 12
let out = 0.0;
function make(base: number) { return function(x: number) { return x + base; }; }
function update() { const f = make(5.0); out = f(7.0); }
