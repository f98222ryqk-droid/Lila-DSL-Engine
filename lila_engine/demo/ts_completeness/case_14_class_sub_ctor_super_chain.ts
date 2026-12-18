// expect: 18
class A { x: number = 0.0; constructor(x: number) { this.x = x; } }
class B extends A { y: number = 0.0; constructor(x: number) { super(x + 1.0); this.y = this.x * 2.0; } }
class C extends B { constructor(x: number) { super(x); this.x = this.x + 3.0; } }
let out = 0.0;
function update() { const c = new C(4.0); out = c.x + c.y; }
