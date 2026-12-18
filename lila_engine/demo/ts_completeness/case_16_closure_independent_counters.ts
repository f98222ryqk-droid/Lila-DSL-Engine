// expect: 16
let out = 0.0;
function make(start: number) { let n = start; return () => { n = n + 1.0; return n; }; }
function update() { const a = make(1.0); const b = make(10.0); out = a() + a() + b(); }
