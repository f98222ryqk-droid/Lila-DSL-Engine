// demo/ssa_ctx/opt_bench.ts — Slice 3 transpiled-cart benchmark.
// General TS -> verified LILA-SSA -> optimized bytecode. The loop body keeps
// dead pure computations and foldable literal chains; the optimizer-OFF
// build executes them on every iteration.
let acc: number = 1.0;
let out: number = 0.0;

function update() {
  let i = 0;
  while (i < 10000) {
    let a = 2.0 * 3.0 + 4.0;
    let b = 0.5 + 0.25 * 8.0;
    let c = a * 1.0 + b;
    let d = c * 2.0 + 1.0;
    let e = d * 1.0 + 0.0;
    let dead1 = acc * 3.0 + out;
    let dead2 = dead1 * 5.0 + acc;
    let dead3 = dead2 * 7.0 + out;
    out = out + c + d + e;
    acc = acc * 1.0 + 0.0;
    i = i + 1;
  }
}
