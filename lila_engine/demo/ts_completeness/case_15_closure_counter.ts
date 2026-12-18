// expect: 36
let out = 0.0;
function make(start: number) { let n = start; return () => { n = n + 1.0; return n; }; }
function update() { const c = make(10.0); out = c() + c() + c(); }
