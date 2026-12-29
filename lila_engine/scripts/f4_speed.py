#!/usr/bin/env python3
"""F4 before/after speed pairs: i64 and dd on the pre-F4 vs F4 runners.

Compiles the same cart sources with each compiler, then runs old/new runners
in alternating order per pair (old/new, new/old, ...), reporting medians in
ns/op and every pair's delta (old ms -> new ms). No numbers are estimated.
"""
import argparse, os, statistics, subprocess, sys, time

I64_CART = '''game {{ title: "F4SPEED"  width: 128  height: 128  wrap: false }}
global {{ checksum: i64 }}
fn init() {{
    let a = 1234567890123456789i64;
    let b = 987654321098765432i64;
    let s = 1i64;
    let i = 0;
    while (i < {n}) {{
        s = s * a + b;
        s = s ^ (a >> 7i64);
        i += 1;
    }}
    checksum = s;
}}
fn update() {{ }}
fn draw() {{ }}
'''

DD_CART = '''game {{ title: "F4DDSPEED"  width: 128  height: 128  wrap: false }}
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
    out = {"i64_mix": I64_CART.format(n=n)}
    dds = {
        "dd_add": ("3.141592653589793238462643383279dd", "0.0dd", "s = s + a;"),
        "dd_mul": ("1.000000000000000222044604925031dd", "1.000000000000000222044604925031dd", "s = s * a;"),
        "dd_div": ("1.000000000000000222044604925031dd", "1.0dd", "s = s / a;"),
        "dd_sqrt": ("1.000000000000000222044604925031dd", "1.0dd", "s = sqrt(a);"),
    }
    for name, (a, s, body) in dds.items():
        out[name] = DD_CART.format(a=a, s=s, body=body, n=n,
                                   keep="if (s == 0.0dd) { print(s); }")
    return out

def run_one(runner, cart):
    t0 = time.perf_counter()
    r = subprocess.run([runner, cart, "--frames", "1"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    dt = time.perf_counter() - t0
    if r.returncode != 0:
        raise RuntimeError(f"runner failed rc={r.returncode} cart={cart}")
    return dt

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--old-runner", required=True)
    ap.add_argument("--old-lilac", required=True)
    ap.add_argument("--new-runner", required=True)
    ap.add_argument("--new-lilac", required=True)
    ap.add_argument("--work", required=True)
    ap.add_argument("--iters", type=int, default=400000)
    ap.add_argument("--pairs", type=int, default=5)
    args = ap.parse_args()
    os.makedirs(args.work, exist_ok=True)
    paths = {}
    for name, src in carts(args.iters).items():
        lp = os.path.join(args.work, name + ".lila")
        open(lp, "w").write(src)
        for tag, lilac in (("old", args.old_lilac), ("new", args.new_lilac)):
            bp = os.path.join(args.work, f"{name}.{tag}.libyte")
            r = subprocess.run([lilac, "build", lp, "-o", bp],
                               capture_output=True, text=True)
            if r.returncode != 0:
                print("BUILD_FAIL", name, tag, r.stdout, r.stderr)
                return 1
            paths[(name, tag)] = bp
    samples = {name: {"old": [], "new": []} for name in carts(1)}
    for name in samples:
        for k in range(args.pairs):
            order = ["old", "new"] if k % 2 == 0 else ["new", "old"]
            for tag in order:
                dt = run_one(args.old_runner if tag == "old" else args.new_runner,
                             paths[(name, tag)])
                samples[name][tag].append(dt)
    print(f"iters={args.iters} pairs={args.pairs} (interleaved old/new order alternating)")
    bad = False
    for name in ("i64_mix", "dd_add", "dd_mul", "dd_div", "dd_sqrt"):
        old = samples[name]["old"]
        new = samples[name]["new"]
        om = statistics.median(old); nm = statistics.median(new)
        ons = om / args.iters * 1e9; nns = nm / args.iters * 1e9
        pd = [f"{o*1000:.1f}->{n*1000:.1f}ms ({(n/o-1)*100:+.1f}%)"
              for o, n in zip(old, new)]
        print(f"{name:8s}: old {ons:8.2f} ns/op  new {nns:8.2f} ns/op  "
              f"new/old = {nm/om:5.3f}x  delta_pct = {(nm/om-1)*100:+.1f}%")
        print(f"          pair-deltas: " + "; ".join(pd))
        if om <= 0 or nm <= 0:
            bad = True
    print("F4_SPEED_OK" if not bad else "F4_SPEED_FAIL")
    return 1 if bad else 0

if __name__ == "__main__":
    sys.exit(main())
