// expect: 10
class Item { v: number = 0.0; constructor(v: number) { this.v = v; } }
let out = 0.0;
function update() { const pool = []; for (let i = 0; i < 4; i++) { pool.push(new Item(i + 2.0)); } const x = pool.pop(); const y = pool[0]; out = x.v + y.v + pool.length; }
