// 360-frame 3-tier differential cart for the general TS lowering (not a
// conformance case). All heap allocations happen once in init(); update()
// mutates only the class instance, arrays and scalar state.
class Counter {
  acc: number = 0.0;
  constructor(a: number) { this.acc = a; }
  tick(x: number): number {
    let s = 0.0;
    for (let i = 0; i < 3; i++) {
      switch ((i + x) % 3.0) {
        case 0.0: s += 1.0; break;
        case 1.0: s += this.acc * 0.25; break;
        default: s += 2.0;
      }
    }
    this.acc = this.acc + x + s;
    return this.acc;
  }
}
let out = 0.0;
const buf = new Float32Array(8.0);
const hist = [1.0, 2.0, 3.0, 4.0];
let counter: Counter = new Counter(1.0);
function update() {
  let v = 0.0;
  counter.tick(1.0);
  for (const h of hist) { v += h * 0.5; }
  buf[0] = counter.acc;
  buf[1] = v;
  let k = 0.0;
  while (k < 2.0) {
    k += 1.0;
    if (k == 1.0) { continue; }
    out = out * 0.5 + buf[0] + buf[1];
  }
}
