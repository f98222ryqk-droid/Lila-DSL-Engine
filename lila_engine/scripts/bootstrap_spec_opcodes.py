#!/usr/bin/env python3
"""
bootstrap_spec_opcodes.py — ONE-TIME migration of the full VM opcode table
into spec/render_spec.toml (the Table-Driven Synthesis Pipeline's opcode
expansion, docs/OPT_RENDER.md section 13).

Harvests the CURRENT truth from the handwritten sources and rewrites the
manifest's [[opcode]] section with one block per wire opcode:

  codegen.rs   the OP_* constants (name, wire byte)     -> name, code
  codegen.rs   sig() arms (operand kinds)               -> form
  disasm.rs    the opname closure (short mnemonics)     -> disasm (only where
                                                          it differs from the
                                                          const name)
  cbackend.rs / llvm_backend.rs  inline-arm references  -> tier
                "all"    both AOT backends compile it inline
                "c"      only the C backend inlines it
                "llvm"   only the LLVM backend inlines it
                "bridge" neither inlines it — both AOT tiers fall back to
                         the bridge snippet path (snippet_effect / the
                         llvm bridge call), the interpreter owns it

The DRAWQ pilot's extra keys (wire_min_ver, stack_pop, stack_push,
aot_strategy, zig_handler) are preserved verbatim.

After this migration the spec is the source of truth: build.rs regenerates
the constants (gen_opcodes.rs), the sig table, the mnemonics and the gates
from it. Re-running this script is idempotent ONLY against a pristine
pre-migration tree; it refuses to run twice.
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPEC = ROOT / "spec" / "render_spec.toml"

OPK_SET = {"None", "U8", "U16", "S16", "S8", "PoolU16"}


def strip_comments(src: str) -> str:
    """Remove // line comments and /* */ block comments (naive but correct
    for these files: no string literals contain '//' or '/*' in the regions
    we parse)."""
    out = []
    i = 0
    n = len(src)
    while i < n:
        if src.startswith("//", i):
            j = src.find("\n", i)
            i = n if j < 0 else j
        elif src.startswith("/*", i):
            j = src.find("*/", i + 2)
            i = n if j < 0 else j + 2
        else:
            out.append(src[i])
            i += 1
    return "".join(out)


def harvest_consts(codegen: str) -> dict:
    """OP_NAME -> code (int)."""
    consts = {}
    for m in re.finditer(
        r"pub const (OP_[A-Z0-9_]+)\s*:\s*u8\s*=\s*(0x[0-9A-Fa-f]+|\d+)\s*;", codegen
    ):
        name, code = m.group(1), int(m.group(2), 0)
        if code in consts.values():
            sys.exit(f"FATAL: duplicate code {code:#x} in codegen.rs constants")
        consts[name] = code
    return consts


def harvest_sig(codegen: str, consts: dict) -> dict:
    """OP_NAME -> (k, k, k) from codegen::sig's match arms. Ops not listed
    fall to the default arm (None, None, None)."""
    m = re.search(r"pub fn sig\(op: u8\)\s*->\s*\(OpK, OpK, OpK\)\s*\{(.*)\n\}", codegen, re.S)
    if not m:
        sys.exit("FATAL: codegen::sig not found")
    body = strip_comments(m.group(1))
    sig = {}
    default = ("None", "None", "None")
    for arm in re.finditer(r"((?:OP_[A-Z0-9_]+\s*\|?\s*)+)=>\s*\((\w+)\s*,\s*(\w+)\s*,\s*(\w+)\)", body):
        names = re.findall(r"OP_[A-Z0-9_]+", arm.group(1))
        triple = (arm.group(2), arm.group(3), arm.group(4))
        for part in triple:
            if part not in OPK_SET:
                sys.exit(f"FATAL: sig arm {names} has unknown OpK {part}")
        for n in names:
            if n not in consts:
                sys.exit(f"FATAL: sig references {n} which has no const")
            sig[n] = triple
        if triple == ("None", "None", "None"):
            default = triple  # explicit default arm recorded (same value)
    return {n: sig.get(n, ("None", "None", "None")) for n in consts}


def harvest_mnemonics(disasm: str) -> dict:
    """code (int) -> mnemonic, from the opname closure."""
    m = re.search(r"let opname = \|op: u8\| -> &'static str \{(.*)\n    \};", disasm, re.S)
    if not m:
        sys.exit("FATAL: disasm.rs opname closure not found")
    body = strip_comments(m.group(1))
    mn = {}
    for arm in re.finditer(r"(0x[0-9A-Fa-f]{2})\s*=>\s*\"([A-Z0-9_?]+)\"", body):
        mn[int(arm.group(1), 16)] = arm.group(2)
    return mn


def harvest_coverage(cbackend: str, llvm: str, consts: dict) -> dict:
    tier = {}
    for n in consts:
        c = n in cbackend
        l = n in llvm
        tier[n] = "all" if (c and l) else "c" if c else "llvm" if l else "bridge"
    return tier


def main():
    codegen = (ROOT / "compiler/src/codegen.rs").read_text()
    disasm = (ROOT / "compiler/src/disasm.rs").read_text()
    cbackend = (ROOT / "compiler/src/opt/cbackend.rs").read_text()
    llvm = (ROOT / "compiler/src/opt/llvm_backend.rs").read_text()

    consts = harvest_consts(codegen)
    sig = harvest_sig(codegen, consts)
    mn = harvest_mnemonics(disasm)
    tier = harvest_coverage(cbackend, llvm, consts)

    # NOP: a real wire symbol (the huffman 0 symbol; the VM decodes and
    # no-ops it) with a Zig const but NO Rust const. The migration carries
    # it as a first-class manifest entry (the generated Rust constant makes
    # codegen::OP_NOP real — documentation of the wire vocabulary).
    if "OP_NOP" not in consts and 0x00 not in mn:
        sys.exit("FATAL: expected NOP 0x00 in the disasm table")
    entries = dict(consts)
    if "OP_NOP" not in entries:
        entries["OP_NOP"] = 0x00

    # cross-check: every const with a disasm mnemonic must agree on the code
    by_code = {}
    for n, c in entries.items():
        if c in by_code:
            sys.exit(f"FATAL: code collision {c:#x}: {by_code[c]} vs {n}")
        by_code[c] = n
    for c, mname in mn.items():
        if c not in by_code:
            sys.exit(f"FATAL: disasm mnemonic {mname} ({c:#x}) has no const")
        expect = by_code[c].removeprefix("OP_")
        if mname not in (expect,):
            pass  # a short form (LD_L etc.) — carried as the disasm key

    # the DRAWQ pilot's preserved keys
    spec = SPEC.read_text()
    drawq_extra = {}
    m = re.search(r"\[\[opcode\]\]\nname\s*=\s*\"DRAWQ\"\n(.*?)\n\n", spec + "\n", re.S)
    if m:
        for line in m.group(1).splitlines():
            km = re.match(r"(\w+)\s*=\s*(.*)$", line.strip())
            if not km:
                continue
            key, raw = km.group(1), km.group(2).strip()
            if key in ("name", "code", "wire_min_ver", "tier", "stack_pop",
                       "stack_push", "aot_strategy", "zig_handler"):
                drawq_extra[key] = raw
    if "OP_DRAWQ" not in consts:
        sys.exit("FATAL: DRAWQ const missing — wrong tree?")

    # ---- emit the new [[opcode]] section, sorted by wire byte ----
    lines = []
    lines.append("# ---------------------------------------------------------------------------")
    lines.append("# [[opcode]] — THE VM OPCODE TABLE (the full wire vocabulary, migrated")
    lines.append("# v81: one block per wire byte). `code` is the ABI byte: it MUST equal")
    lines.append("# codegen.rs's OP_* constant (the generator OWNS the constants now —")
    lines.append("# compiler/src/gen_opcodes.rs, glob-re-exported as codegen::OP_*; the")
    lines.append("# gates re-pin every entry) and the Zig side's core.zig OP_* constant")
    lines.append("# (comptime cross-pins in runtime/src/gen_spec_registry.zig).")
    lines.append("#")
    lines.append("#   form          sig()'s operand kinds (a, b, c) — the wire's immediate")
    lines.append("#                 shape; unlisted ops are [\"none\", \"none\", \"none\"]")
    lines.append("#   tier          the AOT posture: \"all\" (both backends inline it),")
    lines.append("#                 \"c\" / \"llvm\" (one backend inlines it), \"bridge\" (both")
    lines.append("#                 fall back to the bridge snippet — the interpreter owns")
    lines.append("#                 the semantics through the one leaf)")
    lines.append("#   disasm        the mnemonic when it differs from the const name (the")
    lines.append("#                 six legacy short forms)")
    lines.append("#   wire_min_ver  declare ONLY where a cart containing the op forces a")
    lines.append("#                 wire bump (libyte.rs's per-op version gate — the DRAWQ")
    lines.append("#                 law; the gates pin the exact needle)")
    lines.append("#")
    lines.append("# Adding an opcode: ONE block here + the arms (the math body) — the")
    lines.append("# codegen emit arm, the interpreter arm (vm.zig), and, when tier says")
    lines.append("# so, the backend arms. The generator stamps the constant, the sig row,")
    lines.append("# the mnemonic, the registries and the gates; the coverage gates name")
    lines.append("# any arm you forgot. 0x7E (SIGNAL) is the one RESERVED slot — kept so")
    lines.append("# the numbering stays fixed; never emitted, no Zig const.")
    lines.append("# ---------------------------------------------------------------------------")

    for code in sorted(entries.values()):
        name = by_code[code]
        base = name.removeprefix("OP_")
        sig_t = sig.get(name, ("None", "None", "None"))
        form = "[" + ", ".join(f"\"{k.lower()}\"" for k in sig_t) + "]"
        t = tier.get(name, "bridge")
        mnem = mn.get(code, base)
        disasm_line = "" if mnem == base else f'  disasm = "{mnem}"'
        lines.append("")
        lines.append("[[opcode]]")
        lines.append(f'name  = "{base}"')
        lines.append(f"code  = 0x{code:02X}")
        lines.append(f"form  = {form}")
        if code == 0x7E:
            lines.append('tier  = "bridge"   # RESERVED — signals compile to CALL_FN chains;')
            lines.append("                  # the slot is kept so the numbering stays fixed")
        else:
            lines.append(f'tier  = "{t}"')
        if disasm_line:
            lines.append(disasm_line)
        if base == "DRAWQ":
            for k in ("wire_min_ver", "stack_pop", "stack_push", "aot_strategy", "zig_handler"):
                if k in drawq_extra:
                    lines.append(f"{k} = {drawq_extra[k]}")

    section = "\n".join(lines) + "\n"

    # ---- rewrite the spec: replace the old [[opcode]] section ----
    new_spec = re.sub(
        r"# -{20,}\n# \[\[opcode\]\].*?(?=# -{20,}\n# \[\[primitive\]\])",
        section + "\n",
        spec,
        flags=re.S,
    )
    if new_spec == spec:
        sys.exit("FATAL: spec rewrite failed (pattern not found)")
    SPEC.write_text(new_spec)

    n_all = sum(1 for n in entries if tier.get(n) == "all")
    n_c = sum(1 for n in entries if tier.get(n) == "c")
    n_l = sum(1 for n in entries if tier.get(n) == "llvm")
    n_b = sum(1 for n in entries if tier.get(n, "bridge") == "bridge")
    short = [mn[c] for c in mn if by_code.get(c, "").removeprefix("OP_") != mn[c]]
    print(f"OK: wrote {len(entries)} [[opcode]] blocks to spec/render_spec.toml")
    print(f"    tier buckets: all={n_all} c={n_c} llvm={n_l} bridge={n_b}")
    print(f"    short-form mnemonics preserved: {short}")
    print(f"    sig-listed ops: {len({n for n in sig if sig[n] != ('None', 'None', 'None')})}")


if __name__ == "__main__":
    main()
