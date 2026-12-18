// expect: 7
class C { a: number = 2.0 * 3.0; b: number = 1.0; constructor() { this.b = this.a - 5.0; } get(): number { return this.a + this.b; } }
let out = 0.0;
function update() { const c = new C(); out = c.get(); }
