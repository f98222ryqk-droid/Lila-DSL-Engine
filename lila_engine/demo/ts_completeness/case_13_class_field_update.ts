// expect: 16
class Acc { n: number = 1.0; add(x: number): number { this.n = this.n + x; return this.n; } }
let out = 0.0;
function update() { const a = new Acc(); a.add(2.0); a.add(3.0); out = a.add(10.0); }
