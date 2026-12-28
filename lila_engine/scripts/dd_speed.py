#!/usr/bin/env python3
"""F3 dd vs f64 cost benchmark (interleaved pairs on this noisy VM).

Builds 8 tiny carts (dd_add/dd_mul/dd_div/dd_sqrt and f64_add/mul/div/sqrt),
each running the same tight loop with one operation per iteration. Runs the
same runner binary alternately (dd then f64, reversed on odd pairs) so drift
affects both sides equally; reports median ns/op for each and dd/f64 ratios.
"""
import argparse, os, statistics, subprocess, sys, time

CART = '''game {{ title: "DDSPEED"  width: 128  height: 128  wrap: false }}
global {{ checksum: f64 = 0.0d }}
fn init() {{
    let a = {a};
    let s = {s};
    let i = 0;
    while (i < {n}) {{
        {body}
        i += 1;
    }}
    {keep}
}}
fn update() {{ }}
fn draw() {{ }}
'''

def carts(n):
    out = {}
    ops = ["add", "mul", "div", "sqrt"]
    dds = {
        "add": ("3.141592653589793238462643383279dd", "0.0dd", "s = s + a;"),
        "mul": ("1.000000000000000222044604925031dd", "1.000000000000000222044604925031dd", "s = s * a;"),
        "div": ("1.000000000000000222044604925031dd", "1.0dd", "s = s / a;"),
        "sqrt": ("1.000000000000000222044604925031dd", "1.0dd", "s = sqrt(a);"),
    }
    f64s = {
        "add": ("3.141592653589793d", "0.0d", "s = s + a;"),
        "mul": ("1.0000000000000002d", "1.0000000000000002d", "s = s * a;"),
        "div": ("1.0000000000000002d", "1.0d", "s = s / a;"),
        "sqrt": ("1.0000000000000002d", "1.0d", "s = sqrt(a);"),
    }
    for op in ops:
        a, s, body = dds[op]
        keep = "if (s == 0.0dd) { print(s); }"
        out["dd_" + op] = CART.format(a=a, s=s, body=body, n=n, keep=keep)
        a, s, body = f64s[op]
        out["f64_" + op] = CART.format(a=a, s=s, body=body, n=n, keep="checksum = s;")
    return out

def run_one(runner, cart, iters):
    t0 = time.perf_counter()
    r = subprocess.run([runner, cart, "--frames", "1"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    dt = time.perf_counter() - t0
    if r.returncode != 0:
        raise RuntimeError(f"runner failed rc={r.returncode} cart={cart}")
    return dt

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runner", required=True)
    ap.add_argument("--lilac", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--iters", type=int, default=1000000)
    ap.add_argument("--pairs", type=int, default=5)
    args = ap.parse_args()
    os.makedirs(args.work, exist_ok=True)
    paths = {}
    for name, src in carts(args.iters).items():
        lp = os.path.join(args.work, name + ".lila")
        bp = os.path.join(args.work, name + ".libyte")
        open(lp, "w").write(src)
        r = subprocess.run([args.lilac, "build", lp, "-o", bp], capture_output=True, text=True)
        if r.returncode != 0:
            print("BUILD_FAIL", name, r.stdout, r.stderr)
            return 1
        paths[name] = bp
    ops = ["add", "mul", "div", "sqrt"]
    samples = {("dd", op): [] for op in ops}
    samples.update({("f64", op): [] for op in ops})
    # interleaved pairs per op: dd/f64 order alternates
    for op in ops:
        for k in range(args.pairs):
            order = [("dd", op), ("f64", op)] if k % 2 == 0 else [("f64", op), ("dd", op)]
            for kind, o in order:
                dt = run_one(args.runner, paths[f"{kind}_{o}"], args.iters)
                samples[(kind, o)].append(dt)
    print(f"iters={args.iters} pairs={args.pairs} (interleaved dd/f64 order alternating)")
    bad = False
    for op in ops:
        dd_med = statistics.median(samples[("dd", op)])
        f64_med = statistics.median(samples[("f64", op)])
        dd_ns = dd_med / args.iters * 1e9
        f64_ns = f64_med / args.iters * 1e9
        ratio = dd_med / f64_med if f64_med > 0 else float("inf")
        print(f"{op:4s}: dd {dd_ns:8.2f} ns/op   f64 {f64_ns:8.2f} ns/op   dd/f64 = {ratio:5.2f}x   (medians: dd {dd_med*1000:.2f} ms, f64 {f64_med*1000:.2f} ms)")
        if dd_med <= 0 or f64_med <= 0:
            bad = True
    print("DD_SPEED_OK" if not bad else "DD_SPEED_FAIL")
    return 1 if bad else 0

if __name__ == "__main__":
    sys.exit(main())
