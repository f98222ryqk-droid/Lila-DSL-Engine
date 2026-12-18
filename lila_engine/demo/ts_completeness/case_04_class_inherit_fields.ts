// expect: 6
class Base { a: number = 1.0; b: number = 2.0; sum(): number { return this.a + this.b; } }
class Sub extends Base { c: number = 3.0; }
let out = 0.0;
function update() { const s = new Sub(); out = s.a + s.b + s.c; }
