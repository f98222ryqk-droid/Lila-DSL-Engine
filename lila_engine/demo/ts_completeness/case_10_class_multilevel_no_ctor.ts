// expect: 15
class A { a: number = 0.0; constructor(a: number) { this.a = a; } }
class B extends A { b: number = 2.0; }
class C extends B { c: number = 3.0; }
let out = 0.0;
function update() { const c = new C(5.0); out = c.a * 2.0 + c.b + c.c; }
