// expect: 11
class P { x: number = 0.0; y: number = 0.0; constructor(a: number, b: number) { this.x = a; this.y = b; } total(): number { return this.x * 2.0 + this.y; } }
let out = 0.0;
function update() { const p = new P(4.0, 3.0); out = p.total(); }
