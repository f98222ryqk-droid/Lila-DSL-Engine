// expect: 42
let out = 0.0;
function update() { const a = []; for (let i = 0; i < 20; i++) { a.push(i); } out = a.length + a[3] + a[19]; }
