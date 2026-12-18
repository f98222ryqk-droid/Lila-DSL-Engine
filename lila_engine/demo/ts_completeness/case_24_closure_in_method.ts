// expect: 18
class Box { v: number = 6.0; calc(): number { const f = () => this.v * 3.0; return f(); } }
let out = 0.0;
function update() { out = new Box().calc(); }
