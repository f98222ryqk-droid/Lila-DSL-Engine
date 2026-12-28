#!/usr/bin/env python3
"""F2a speed gate: interleaved F2_KERNELS on/off pair timing.

Runs the same bench cart (demo/bench_fmathex.lila) under two runners built
from the same source tree in ReleaseSafe mode (F2_KERNELS=true vs false /
std.math fallback), alternating the order each pair. Reports medians, the
interleaved pair delta, the measured on/off ratio, and fails when the ratio
is worse than --fail-ratio (default 4.0x; target is <= 3.0x).
"""
import argparse
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time


def run_once(runner, cart, frames, cwd):
    t0 = time.perf_counter()
    subprocess.run(
        [runner, cart, "--frames", str(frames)],
        cwd=cwd,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=True,
    )
    return (time.perf_counter() - t0) * 1000.0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--on-runner", required=True)
    ap.add_argument("--off-runner", required=True)
    ap.add_argument("--cart", required=True)
    ap.add_argument("--frames", type=int, default=200)
    ap.add_argument("--pairs", type=int, default=7)
    ap.add_argument("--warmup", type=int, default=20)
    ap.add_argument("--target-ratio", type=float, default=3.0)
    ap.add_argument("--fail-ratio", type=float, default=4.0)
    args = ap.parse_args()

    on_runner = os.path.abspath(args.on_runner)
    off_runner = os.path.abspath(args.off_runner)
    cart = os.path.abspath(args.cart)
    cwd = tempfile.mkdtemp(prefix="lila_fmathex_speed_")
    try:
        for r in (on_runner, off_runner):
            run_once(r, cart, args.warmup, cwd)
        on_ms = []
        off_ms = []
        for pair in range(args.pairs):
            order = [("on", on_runner), ("off", off_runner)]
            if pair % 2 == 1:
                order.reverse()
            for name, r in order:
                ms = run_once(r, cart, args.frames, cwd)
                (on_ms if name == "on" else off_ms).append(ms)
        on_med = statistics.median(on_ms)
        off_med = statistics.median(off_ms)
        deltas = [a - b for a, b in zip(on_ms, off_ms)]
        delta_med = statistics.median(deltas)
        ratio = on_med / off_med if off_med > 0 else float("inf")
        print(f"runner=ReleaseSafe frames={args.frames} pairs={args.pairs} cart={os.path.basename(cart)}")
        print(f"F2 on   median {on_med:.1f} ms (min {min(on_ms):.1f}, max {max(on_ms):.1f})")
        print(f"F2 off  median {off_med:.1f} ms (min {min(off_ms):.1f}, max {max(off_ms):.1f})  [std.math fallback]")
        print(f"interleaved pair delta median {delta_med:+.1f} ms")
        print(f"measured speed ratio on/off = {ratio:.2f}x  (target <= {args.target_ratio:.2f}x, fail bar > {args.fail_ratio:.2f}x)")
        if ratio > args.target_ratio:
            print(f"TARGET_NOTE: measured {ratio:.2f}x is above the {args.target_ratio:.2f}x target")
        if ratio > args.fail_ratio:
            print(f"SPEED_GATE_FAIL: {ratio:.2f}x > {args.fail_ratio:.2f}x")
            return 1
        print("SPEED_GATE_OK")
        return 0
    finally:
        shutil.rmtree(cwd, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
