// expect: 5
class A { val(): number { return 1.0; } }
class B extends A { val(): number { return 5.0; } }
let out = 0.0;
function call(o: A): number { return o.val(); }
function update() { const o: A = new B(); out = call(o); }
