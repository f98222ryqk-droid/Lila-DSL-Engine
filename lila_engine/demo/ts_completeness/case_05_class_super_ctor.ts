// expect: 9
class Base { x: number = 0.0; constructor(x: number) { this.x = x; } }
class Sub extends Base { y: number = 0.0; constructor(x: number) { super(x); this.y = this.x + 2.0; } total(): number { return this.x + this.y; } }
let out = 0.0;
function update() { const s = new Sub(3.5); out = s.total(); }
