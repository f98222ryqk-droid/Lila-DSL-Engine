// expect: 5
class P { x: number = 2.0; y: number = 3.0; sum(): number { return this.x + this.y; } }
let out = 0.0;
function update() { const p = new P(); out = p.sum(); }
