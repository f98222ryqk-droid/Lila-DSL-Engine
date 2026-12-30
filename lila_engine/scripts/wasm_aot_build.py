#!/usr/bin/env python3
"""Slice E7/E8: build the browser-JS glreal wasm with the Turbo Rush AOT cart linked in.

Pipeline:
  lilac aot turbo_rush/turbo_rush_html.lila -> lila_aot.c/.h + game.libyte
  patch the C runtime header to inline hot leaf FP/convert helpers
  split the giant straight-line C functions into <=2500-line chunks
  compile all C to wasm32 objects with zig cc -Os -fno-builtin
  link runtime/src/wasm_domjs_aot.zig + cart objects with --gc-sections
  and the E7 ReleaseFast engine flags, then strip every custom section
  (name, producers, target_features, .debug_*) post-link

E8 kept the linked code/data byte-identical to E7: -fstrip/-g0 and a
ReleaseSmall engine link were tried, but ReleaseSmall lost 4-8% per-frame
speed in the A/B tick test, and -g0 altered 1051 B of engine code with a
2.6-3.4% slowdown, so both were rejected. The section stripper removes
4,948,504 B (all 11 custom sections) without changing a code byte.

The result has the same exports/memory/table as wasm_domjs.zig (glreal
profile) plus the generated cart working on the live interpreter state.
Results are cached by hash of all inputs in build/wasm_aot_cache/<key>/ so
repeated gate runs do not recompile the 350k-line C file.
"""
import argparse
import concurrent.futures
import hashlib
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CART_LILA = ROOT / "turbo_rush" / "turbo_rush_html.lila"
CART_LIBYTE = ROOT / "turbo_rush" / "turbo_rush_html.libyte"
PROFILE_BASH = (
    "source scripts/engine_profiles.sh; load_profile custom; "
    "apply_override mem_mb=8; apply_override max_fns=512; "
    "apply_override max_instr=400000; apply_override max_pool=65535; "
    "apply_override domjs_glreal=1; "
)
INLINE_TARGETS = [
    "lila_f32_add", "lila_f32_sub", "lila_f32_mul", "lila_f32_div", "lila_f32_sqrt",
    "lila_f32_eq", "lila_f32_ne", "lila_f32_lt", "lila_f32_gt", "lila_f32_le", "lila_f32_ge",
    "lila_i2f32", "lila_f322i",
    "lila_f64_add", "lila_f64_sub", "lila_f64_mul", "lila_f64_div",
    "lila_f64_eq", "lila_f64_ne", "lila_f64_lt", "lila_f64_gt", "lila_f64_le", "lila_f64_ge",
    "lila_i2f64", "lila_f642i", "lila_f322f64", "lila_f642f32",
]
LABEL_RE = re.compile(r"^L(\d+):")


def sha_file(p: Path) -> str:
    h = hashlib.sha256()
    with open(p, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def cache_key(lilac: Path, zig: Path, fastmath: bool = False, cart_lila: Path | None = None) -> str:
    h = hashlib.sha256()
    h.update(("fastmath=1\n" if fastmath else "fastmath=0\n").encode())
    cart_lila = cart_lila or CART_LILA
    cart_libyte = cart_lila.with_suffix(".libyte") if cart_lila.is_relative_to(ROOT) else CART_LIBYTE
    try:
        h.update(("cart_lila=" + str(cart_lila.relative_to(ROOT)) + "\n").encode())
    except ValueError:
        h.update(("cart_lila=" + str(cart_lila) + "\n").encode())
    for p in [
        Path(__file__).resolve(), cart_lila, cart_libyte, lilac, zig,
        ROOT / "runtime/src/wasm_domjs_aot.zig",
        ROOT / "runtime/src/wasm_domjs.zig",
        ROOT / "runtime/src/lila_aot_wasm_entry.c",
        ROOT / "runtime/src/lila_aot_wasm_inline.h",
        ROOT / "runtime/src/lila_aot_runtime.h",
        ROOT / "runtime/src/aot_wasm_shim/string.h",
    ] + sorted((ROOT / "runtime/src").glob("*.zig")) + sorted((ROOT / "runtime/src").glob("*.c")) + sorted((ROOT / "runtime/src").glob("*.h")):
        try:
            label = str(p.relative_to(ROOT))
        except ValueError:
            # External tool binaries (zig/lilac): hash content only so the
            # same tool reached through a symlink or PATH spelling shares cache.
            label = p.name
        h.update(label.encode())
        h.update(sha_file(p).encode())
    return h.hexdigest()[:20]


def _uleb(data, pos):
    n = 0
    shift = 0
    while True:
        c = data[pos]
        pos += 1
        n |= (c & 0x7F) << shift
        if not (c & 0x80):
            return n, pos
        shift += 7


def _enc_uleb(n):
    out = bytearray()
    while True:
        c = n & 0x7F
        n >>= 7
        if n:
            out.append(c | 0x80)
        else:
            out.append(c)
            return bytes(out)


def strip_custom_sections(src: Path, dst: Path):
    """E8: drop every custom section (id 0) from a linked wasm, byte-for-byte
    keeping all non-custom section payloads (code/data unchanged from E7)."""
    b = Path(src).read_bytes()
    if b[:4] != b"\x00asm":
        raise SystemExit("error: %s is not a wasm file" % src)
    out = bytearray(b[:8])
    i = 8
    removed = []
    while i < len(b):
        sid = b[i]
        i += 1
        n, i = _uleb(b, i)
        payload = b[i:i + n]
        i += n
        if sid == 0:
            name_len, q = _uleb(payload, 0)
            removed.append(payload[q:q + name_len].decode("utf-8", "replace"))
        else:
            out += bytes([sid]) + _enc_uleb(n) + payload
    Path(dst).write_bytes(out)
    return removed


def run(cmd, cwd=None, env=None, quiet=False):
    r = subprocess.run(cmd, cwd=cwd, env=env, text=True,
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    if r.returncode != 0:
        sys.stderr.write("command failed (%d): %s\n%s\n" % (r.returncode, " ".join(map(str, cmd)), r.stdout[-4000:]))
        raise SystemExit(1)
    if not quiet:
        sys.stdout.write(r.stdout)
    return r.stdout


def patch_runtime_header(work: Path):
    text = (ROOT / "runtime/src/lila_aot_runtime.h").read_text()
    out = []
    for line in text.splitlines():
        stripped = line.strip()
        replaced = False
        for name in INLINE_TARGETS:
            if name in stripped and "(" in stripped and stripped.endswith(";") and not stripped.startswith("/*") and not stripped.startswith("//"):
                out.append("/* inlined below: %s */" % stripped)
                replaced = True
                break
        if not replaced:
            out.append(line)
    out.append("")
    out.append('#include "lila_aot_wasm_inline.h"')
    out.append("")
    inc2 = work / "inc2"
    inc2.mkdir(parents=True, exist_ok=True)
    (inc2 / "lila_aot_runtime.h").write_text("\n".join(out))
    shutil.copy(ROOT / "runtime/src/lila_aot_wasm_inline.h", inc2 / "lila_aot_wasm_inline.h")


def split_c(work: Path):
    gen = work / "gen"
    if gen.exists():
        shutil.rmtree(gen)
    (gen / "o").mkdir(parents=True)
    lines = (work / "lila_aot.c").read_text().splitlines()
    tier_idx = next(i for i, l in enumerate(lines) if l.startswith("/* Tier-0 fn:"))
    tail_idx = next(i for i, l in enumerate(lines) if l.startswith("/* AOT dispatch table."))
    header = lines[:tier_idx]
    # Parse the Tier-0 function blocks between header and tail.
    funcs = []
    i = tier_idx
    while i < tail_idx:
        while i < tail_idx and not lines[i].startswith("/* Tier-0 fn:"):
            i += 1
        if i >= tail_idx:
            break
        comment = lines[i]
        sig = lines[i + 1]
        m = re.match(r"void (lila_fn_[A-Za-z0-9_]+)\(LilaState\* st\) \{", sig)
        if not m:
            raise SystemExit("unexpected function signature: %s" % sig)
        name = m.group(1)
        j = i + 2
        while j < tail_idx and lines[j] != "}":
            j += 1
        if j >= tail_idx:
            raise SystemExit("unterminated function %s" % name)
        body = lines[i + 2:j]
        funcs.append((comment, name, body))
        i = j + 1

    sources = []
    # Plain functions grouped into files of about 4000 lines.
    plain_bucket = []
    plain_len = 0
    fnum = 0

    def flush_plain():
        nonlocal plain_bucket, plain_len, fnum
        if not plain_bucket:
            return
        p = gen / ("f%03d.c" % fnum)
        text = list(header) + [""] + plain_bucket
        p.write_text("\n".join(text).rstrip("\n") + "\n")
        sources.append(p)
        fnum += 1
        plain_bucket = []
        plain_len = 0

    wrappers_proto = []
    wrappers_body = []
    snum = 0
    for comment, name, body in funcs:
        if len(body) <= 4000:
            block = [comment, "void %s(LilaState* st) {" % name] + body + ["}"]
            if plain_bucket and plain_len + len(block) > 4000:
                flush_plain()
            plain_bucket.extend(block)
            plain_len += len(block)
            continue
        flush_plain()
        chunk_size = 2500
        chunks = [body[k:k + chunk_size] for k in range(0, len(body), chunk_size)]
        all_labels = set()
        for line in body:
            m = LABEL_RE.match(line)
            if m:
                all_labels.add(int(m.group(1)))
        chunk_labels = []
        for chunk in chunks:
            labs = set()
            for line in chunk:
                m = LABEL_RE.match(line)
                if m:
                    labs.add(int(m.group(1)))
            chunk_labels.append(labs)
        chunk_info = []
        for k, chunk in enumerate(chunks):
            labels = sorted(chunk_labels[k])
            own = chunk_labels[k]
            chunk_name = "%s_c%d" % (name, k)
            wrappers_proto.append("int %s(LilaState*, int);" % chunk_name)
            src = list(header)
            src.append("")
            src.append("int %s(LilaState* st, int entry) {" % chunk_name)
            src.append("  switch (entry) {")
            src.append("    case 0: goto S%d_start;" % k)
            for lab in labels:
                src.append("    case %d: goto L%d;" % (lab, lab))
            src.append("    default: return -1;")
            src.append("  }")
            src.append("S%d_start: ;" % k)
            def rewrite(line):
                line = line.replace("return;", "return -1;")
                # A branch to a label in another chunk returns the label id;
                # the wrapper routes it to the owning chunk's switch case.
                def rep(m):
                    n = int(m.group(1))
                    if n in all_labels and n not in own:
                        return "return %d;" % n
                    return m.group(0)
                return re.sub(r"\bgoto L(\d+);", rep, line)
            for line in chunk:
                src.append(rewrite(line))
            if k < len(chunks) - 1:
                src.append("  return -%d;" % (k + 3))
            else:
                src.append("  return -1;")
            src.append("}")
            p = gen / ("s%03d_%s.c" % (snum, chunk_name))
            p.write_text("\n".join(src) + "\n")
            sources.append(p)
            snum += 1
            chunk_info.append((chunk_name, labels))
        # Wrapper keeps fallthrough across chunks: chunk k returns -(k+3), the
        # loop calls chunk k+1 at entry 0; positive labels route by range.
        wrapper = ["void %s(LilaState* st) {" % name, "  int entry = -2;", "  for (;;) {", "    if (entry <= -2) {"]
        for k, (chunk_name, _labels) in enumerate(chunk_info):
            kw = "if" if k == 0 else "else if"
            wrapper.append("      %s (entry == -%d) entry = %s(st, 0);" % (kw, k + 2, chunk_name))
        wrapper.append("      else return;")
        wrapper.append("      continue;")
        wrapper.append("    }")
        emitted = False
        for k, (chunk_name, labels) in enumerate(chunk_info):
            if not labels:
                continue
            lo, hi = min(labels), max(labels)
            kw = "if" if not emitted else "else if"
            emitted = True
            wrapper.append("    %s (entry >= %d && entry <= %d) entry = %s(st, entry);" % (kw, lo, hi, chunk_name))
        wrapper.append("    else return;")
        wrapper.append("  }")
        wrapper.append("}")
        wrappers_body.extend(wrapper)
        wrappers_body.append("")
    flush_plain()

    wpath = gen / "wrappers.c"
    wpath.write_text("\n".join(list(header) + [""] + wrappers_proto + [""] + wrappers_body) + "\n")
    sources.append(wpath)
    tpath = gen / "tail.c"
    tpath.write_text("\n".join(list(header) + [""] + lines[tail_idx:]) + "\n")
    sources.append(tpath)
    return sources


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--cart-out", default=None, help="also write the generated game.libyte here")
    ap.add_argument("--fastmath", action="store_true", help="compile the runtime fastmath switch and link the E10.4 kernels")
    ap.add_argument("--cart-lila", default="turbo_rush/turbo_rush_html.lila", help="cart .lila input for the AOT link (default: turbo_rush/turbo_rush_html.lila)")
    args = ap.parse_args()
    out = Path(args.out)
    if not out.is_absolute():
        out = (ROOT / out).resolve()
    out.parent.mkdir(parents=True, exist_ok=True)
    cart_out = None
    if args.cart_out:
        cart_out = Path(args.cart_out)
        if not cart_out.is_absolute():
            cart_out = (ROOT / cart_out).resolve()
        cart_out.parent.mkdir(parents=True, exist_ok=True)
    lilac = Path(os.environ.get("LILAC", ROOT / "compiler/target/release/lilac"))
    zig = Path(os.environ.get("ZIG", shutil.which("zig") or (Path.home() / ".local/zig/zig")))
    if not lilac.exists():
        raise SystemExit("error: lilac not found at %s" % lilac)
    if not zig.exists():
        raise SystemExit("error: zig not found at %s" % zig)

    cart_lila = Path(args.cart_lila)
    if not cart_lila.is_absolute():
        cart_lila = (ROOT / cart_lila).resolve()
    if not cart_lila.exists():
        raise SystemExit("error: cart-lila not found at %s" % cart_lila)
    key = cache_key(lilac, zig, args.fastmath, cart_lila)
    cache = ROOT / "build" / "wasm_aot_cache" / key
    cached = cache / "lila_domjs_glreal_aot.wasm"
    if cached.exists():
        shutil.copy(cached, out)
        if cart_out is not None and (cache / "game.libyte").exists():
            shutil.copy(cache / "game.libyte", cart_out)
        print("AOT wasm cache hit %s -> %s (%d B)" % (key, out, out.stat().st_size))
        return

    base = ROOT / "build" / "wasm_aot_build"
    work = base / key
    if work.exists():
        shutil.rmtree(work)
    work.mkdir(parents=True)

    cfg = ROOT / "runtime/src/engine_config.zig"
    cfg_orig = work / "engine_config.orig.zig"
    shutil.copy(cfg, cfg_orig)
    try:
        profile_bash = PROFILE_BASH + ("apply_override fastmath=1; " if args.fastmath else "") + "engine_write_config web_js runtime/src/engine_config.zig"
        run(["bash", "-c", profile_bash], cwd=ROOT)
        # O1 dead-strip knobs: appended to the generated profile (the shared
        # engine_profiles.sh whitelist is left untouched). AOT glreal links one
        # cart, so only its 14 imported bridge helpers stay exported, and the
        # 3D physics/render3d modules the cart never executes are compiled out.
        with open(cfg, "a") as f:
            f.write("\n// O1 AOT glreal dead-strip overrides (wasm_aot_build.py)\n"
                    "pub const AOT_WASM_MIN_BRIDGE: bool = true;\n"
                    "pub const PHYS3D: bool = false;\n"
                    "pub const RENDER3D: bool = false;\n")
        gen_dir = work / "aot"
        gen_dir.mkdir()
        run([str(lilac), "aot", str(cart_lila), "-o", str(gen_dir)], cwd=ROOT)
        if not (gen_dir / "lila_aot.c").exists():
            raise SystemExit("error: lilac aot did not produce lila_aot.c in %s" % gen_dir)
        game = gen_dir / "game.libyte"
        if not game.exists():
            raise SystemExit("error: lilac aot did not produce game.libyte")
        shutil.copy(gen_dir / "lila_aot.c", work / "lila_aot.c")
        shutil.copy(gen_dir / "lila_aot.h", work / "lila_aot.h")
        # Compile-time cart identity (size + FNV-1a-64 of the .libyte just
        # generated by this compiler). A host cart with different bytes (e.g.
        # the older committed cart) uses the module's interpreter fallback
        # instead of jumping into code compiled for another bytecode layout.
        cart_bytes = game.read_bytes()
        committed_cart = cart_lila.with_suffix(".libyte")
        if committed_cart.exists() and cart_bytes != committed_cart.read_bytes():
            print("note: AOT cart is the fresh compiler output (%d B, sha256 %s); "
                  "committed %s differs (%d B)" % (
                      len(cart_bytes), hashlib.sha256(cart_bytes).hexdigest()[:16],
                      committed_cart.relative_to(ROOT), committed_cart.stat().st_size))
        h = 0xcbf29ce484222325
        for b in cart_bytes:
            h ^= b
            h = (h * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF
        meta = (
            "#include <stdint.h>\n"
            "uint32_t lila_aot_cart_len(void) { return %du; }\n"
            "uint32_t lila_aot_cart_hash_lo(void) { return 0x%08xu; }\n"
            "uint32_t lila_aot_cart_hash_hi(void) { return 0x%08xu; }\n"
            % (len(cart_bytes), h & 0xFFFFFFFF, h >> 32)
        )
        meta_c = work / "aot_cart_meta.c"
        meta_c.write_text(meta)
        patch_runtime_header(work)
        sources = split_c(work)

        env = dict(os.environ)
        includes = [
            "-I", str(work),
            "-I", str(work / "inc2"),
            "-I", str(ROOT / "runtime/src/aot_wasm_shim"),
            "-I", str(ROOT / "runtime/src"),
        ]
        # E8: -Os is the smallest level zig cc exposes (it maps -Oz to -Os);
        # keep the E7 compile/link flags so the hot tick code is byte-identical
        # to E7 and strip custom sections after the link instead.
        cc_base = [str(zig), "cc", "-target", "wasm32-freestanding", "-mcpu=generic+simd128",
                   "-Os", "-fno-builtin"] + includes
        jobs = [(s, ["-c", str(s), "-o", str(work / "gen/o" / (s.stem + ".o"))]) for s in sources]
        entry_obj = work / "gen/o/aot_entry.o"
        jobs.append((ROOT / "runtime/src/lila_aot_wasm_entry.c", ["-c", str(ROOT / "runtime/src/lila_aot_wasm_entry.c"), "-o", str(entry_obj)]))
        meta_obj = work / "gen/o/aot_cart_meta.o"
        jobs.append((meta_c, ["-c", str(meta_c), "-o", str(meta_obj)]))

        def compile_one(job):
            src, args = job
            r = subprocess.run(cc_base + args, cwd=ROOT, env=env, text=True,
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            if r.returncode != 0:
                return (src, r.stdout)
            return None

        bad = []
        with concurrent.futures.ThreadPoolExecutor(max_workers=4) as ex:
            for res in ex.map(compile_one, jobs):
                if res:
                    bad.append(res)
        if bad:
            for src, msg in bad[:3]:
                sys.stderr.write("compile failed for %s:\n%s\n" % (src, msg[-3000:]))
            raise SystemExit(1)

        objs = sorted(str(p) for p in (work / "gen/o").glob("*.o"))
        linked = work / "linked.wasm"
        cmd = [str(zig), "build-exe", "src/wasm_domjs_aot.zig"] + objs + [
            "-target", "wasm32-freestanding", "-mcpu=generic+simd128",
            "-fno-entry", "-rdynamic", "--gc-sections",
            "-O", "ReleaseFast", "-femit-bin=" + str(linked),
        ]
        run(cmd, cwd=ROOT / "runtime", env=env)
        removed = strip_custom_sections(linked, out)
        print("stripped custom sections: %s (%d B removed)" % (
            ", ".join(removed), linked.stat().st_size - out.stat().st_size))
    finally:
        shutil.copy(cfg_orig, cfg)

    if not out.exists() or out.stat().st_size == 0:
        raise SystemExit("error: link produced no output: %s" % out)
    cache.mkdir(parents=True, exist_ok=True)
    shutil.copy(out, cached)
    built_cart = work / "aot" / "game.libyte"
    if built_cart.exists():
        shutil.copy(built_cart, cache / "game.libyte")
        if cart_out is not None:
            shutil.copy(built_cart, cart_out)
    print("built AOT glreal wasm %s (%d B, cache %s)" % (out, out.stat().st_size, key))


if __name__ == "__main__":
    main()
