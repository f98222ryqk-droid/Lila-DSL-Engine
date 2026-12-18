// expect: 12
class Base { x: number = 4.0; scale(v: number): number { return this.x * v; } }
class Sub extends Base { }
let out = 0.0;
function update() { const s = new Sub(); out = s.scale(3.0); }
