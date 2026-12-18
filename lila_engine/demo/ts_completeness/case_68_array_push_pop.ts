// expect: 11
let out = 0.0;
function update() { const a = [1.0, 2.0]; a.push(4.0); a.push(7.0); out = a.pop() + a.pop() - 0.0; }
