// expect: 35
class P { a: number = 5.0; b: number = 10.0; c: number = 20.0; }
let out = 0.0;
function update() { const p = new P(); for (const k in p) { out += p[k]; } }
