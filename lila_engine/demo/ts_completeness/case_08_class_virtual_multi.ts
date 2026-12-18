// expect: 15
class A { tag(): number { return 2.0; } }
class B extends A { tag(): number { return 4.0; } }
class C extends B { tag(): number { return 9.0; } }
let out = 0.0;
function call(o: A): number { return o.tag(); }
function update() { out = call(new A()) + call(new B()) + call(new C()); }
