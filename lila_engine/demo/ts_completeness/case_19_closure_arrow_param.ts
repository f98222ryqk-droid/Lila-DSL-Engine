// expect: 14
let out = 0.0;
function make(k: number) { return (x: number) => x * k; }
function update() { const f = make(3.0); out = f(2.0) + f(3.0) - 1.0; }
