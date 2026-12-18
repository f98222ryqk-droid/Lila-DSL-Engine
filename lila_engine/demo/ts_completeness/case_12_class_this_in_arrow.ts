// expect: 12
class T { v: number = 7.0; constructor(v: number) { this.v = v; } run(): number { const f = (x: number) => this.v + x; return f(5.0); } }
let out = 0.0;
function update() { out = new T(7.0).run(); }
