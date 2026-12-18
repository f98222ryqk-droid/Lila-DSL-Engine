// expect: 10
let out = 0.0;
function update() { const a = new Float32Array(5.0); for (let i = 0; i < 5; i++) { a[i] = i; } for (let i = 0; i < 5; i++) { out += a[i]; } }
