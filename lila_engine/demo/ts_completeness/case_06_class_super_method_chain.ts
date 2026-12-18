// expect: 10
class A { m(): number { return 2.0; } }
class B extends A { m(): number { return super.m() + 3.0; } }
class C extends B { m(): number { return super.m() * 2.0; } }
let out = 0.0;
function update() { const c = new C(); out = c.m(); }
