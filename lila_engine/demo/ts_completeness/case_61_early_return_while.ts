// expect: 10
let out = 0.0;
function f(): number { let i = 0.0; while (i < 10.0) { i += 1.0; if (i == 4.0) { return i + 6.0; } } return 0.0; }
function update() { out = f(); }
