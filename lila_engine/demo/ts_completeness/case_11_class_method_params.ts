// expect: 23
class M { base: number = 5.0; calc(a: number, b: number): number { return this.base + a * b; } }
let out = 0.0;
function update() { const m = new M(); out = m.calc(6.0, 3.0); }
