// expect: 21
let out = 0.0;
function f(): number { let i = 0.0; do { i += 3.0; if (i >= 15.0) { return i + 6.0; } } while (i < 30.0); return 0.0; }
function update() { out = f(); }
