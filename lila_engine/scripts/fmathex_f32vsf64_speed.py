#!/usr/bin/env python3
"""F2b speed gate: interleaved f32-vs-f64 per-op pair timing.

Builds ten tiny benchmark carts (five ops x two widths) with the same loop
shape as demo/bench_fmathex.lila, runs them under one ReleaseSafe runner in
five interleaved pairs per op (order alternates), and prints every pair delta
plus medians/ratio. Fails when an op's median f32/f64 ratio exceeds
--fail-ratio (default 4.0x).
"""
import argparse
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

OPS = ["sin", "cos", "exp", "log", "pow"]

CART = '''game {{ title: "F32F64BENCH"  width: 128  height: 128  wrap: false }}

global {{
  arr {wt}[128] px
  checksum: {wt} = 0.0{sfx}
}}

fn init() {{
  for (i: 0..128) {{
    px[i] = {wt}(i) * 0.03125{sfx} + 0.5{sfx};
  }}
}}

fn update() {{
  let s = 0.0{sfx};
  let k = 0;
  while (k < 4) {{
    for (i: 0..128) {{
      let x = px[i];
      s = s + {expr};
    }}
    k += 1;
  }}
  checksum = s;
}}

fn draw() {{ }}
'''


def expr_for(op, sfx):
    if op == "sin":
        return "fsin(x)"
    if op == "cos":
        return "fcos(x)"
    if op == "exp":
        return f"fexp(x * 0.5{sfx})"
    if op == "log":
        return "flog(x)"
    return f"fpow(x, 0.5{sfx})"


def build_carts(lilac, root, work):
    carts = {}
    for op in OPS:
        for width, wt, sfx in (("f64", "f64", "d"), ("f32", "f32", "f")):
            src = os.path.join(work, f"bench_{op}_{width}.lila")
            cart = os.path.join(work, f"bench_{op}_{width}.libyte")
            with open(src, "w") as f:
                f.write(CART.format(wt=wt, sfx=sfx, expr=expr_for(op, sfx)))
            subprocess.run([lilac, "build", src, "-o", cart], cwd=root,
                           stdout=subprocess.DEVNULL, stderr=subprocess.PIPE,
                           check=True)
            carts[(op, width)] = cart
    return carts


def run_once(runner, cart, frames, cwd):
    t0 = time.perf_counter()
    subprocess.run([runner, cart, "--frames", str(frames)], cwd=cwd,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                   check=True)
    return (time.perf_counter() - t0) * 1000.0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runner", required=True)
    ap.add_argument("--lilac", required=True)
    ap.add_argument("--root", required=True)
    ap.add_argument("--frames", type=int, default=200)
    ap.add_argument("--pairs", type=int, default=5)
    ap.add_argument("--warmup", type=int, default=20)
    ap.add_argument("--target-ratio", type=float, default=3.0)
    ap.add_argument("--fail-ratio", type=float, default=4.0)
    args = ap.parse_args()
    runner = os.path.abspath(args.runner)
    work = tempfile.mkdtemp(prefix="lila_f32f64_speed_")
    cwd = os.path.join(work, "cwd")
    os.makedirs(cwd)
    try:
        carts = build_carts(os.path.abspath(args.lilac), os.path.abspath(args.root), work)
        for op in OPS:
            c64 = carts[(op, "f64")]
            c32 = carts[(op, "f32")]
            run_once(runner, c64, args.warmup, cwd)
            run_once(runner, c32, args.warmup, cwd)
            t64 = []
            t32 = []
            for pair in range(args.pairs):
                order = [("f64", c64), ("f32", c32)]
                if pair % 2 == 1:
                    order.reverse()
                for name, cart in order:
                    ms = run_once(runner, cart, args.frames, cwd)
                    (t64 if name == "f64" else t32).append(ms)
            deltas = [a - b for a, b in zip(t32, t64)]
            med64 = statistics.median(t64)
            med32 = statistics.median(t32)
            ratio = med32 / med64 if med64 > 0 else float("inf")
            pairs_txt = " ".join(f"{d:+.2f}" for d in deltas)
            print(f"op={op:3s} f64_med={med64:.2f}ms f32_med={med32:.2f}ms ratio_f32_over_f64={ratio:.2f}x "
                  f"pair_deltas_ms=[{pairs_txt}] (f32-f64; all {args.pairs} pairs)")
            if ratio > args.fail_ratio:
                print(f"F32F64_SPEED_FAIL op={op} ratio={ratio:.2f}x > {args.fail_ratio:.2f}x")
                return 1
        print("F32F64_SPEED_OK")
        return 0
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
