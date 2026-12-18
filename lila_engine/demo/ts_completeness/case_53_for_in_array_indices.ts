// expect: 10
let out = 0.0;
function update() { const a = [4.0, 5.0, 6.0, 7.0, 8.0]; for (const k in a) { out += k; } }
