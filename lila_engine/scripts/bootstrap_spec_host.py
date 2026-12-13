#!/usr/bin/env python3
"""
bootstrap_spec_host.py — ONE-TIME migration of the public host ABI (the
`lila_*` C exports of runtime/src/lila_c.zig) into spec/render_spec.toml
(the Table-Driven Synthesis Pipeline's host-intrinsic expansion).

Harvests the CURRENT truth from the handwritten sources and APPENDS one
[[host_intrinsic]] block per export:

  lila_c.zig   `pub export fn` signatures        -> name, zig (the EXACT
                                                   @typeName pin string,
                                                   harvested by the probe:
                                                   scripts/probe_lila_c_typenames.zig)
  lila_c.zig   banner comments ------------------ -> group
  lila_c.zig   /// doc lines above the export    -> doc
  hosting/include/lila.h   the declared surface  -> public
  hosting/unity/LilaBridge.cs the P/Invoke set   -> cs

The `zig` field is the ground-truth `@typeName(@TypeOf(lila_c.<name>))`
string, verbatim — the generator pins it comptime, so an export signature
can never drift from the manifest silently.

After this migration the spec is the source of truth: build.rs stamps
runtime/src/gen_host_abi.zig (the registry + 184 comptime signature pins +
the lila.h / LilaBridge.cs coverage gates) from it. Re-running this script
is refused once the section exists (idempotence guard).
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SPEC = ROOT / "spec" / "render_spec.toml"
LILA_C = ROOT / "runtime" / "src" / "lila_c.zig"
LILA_H = ROOT / "hosting" / "include" / "lila.h"
BRIDGE_CS = ROOT / "hosting" / "unity" / "LilaBridge.cs"
TYPENAMES = Path("/tmp/typenames.txt")  # the probe dump (name \t pin string)


def toml_escape(s: str) -> str:
    out = []
    for ch in s:
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        else:
            out.append(ch)
    return "".join(out)


def slugify(banner: str) -> str:
    s = banner.strip().strip("-").strip()
    s = re.sub(r"[^a-z0-9]+", "_", s.lower())
    return s.strip("_") or "misc"


def main() -> None:
    spec_src = SPEC.read_text()
    if "[[host_intrinsic]]" in spec_src:
        sys.exit("refusing: spec/render_spec.toml already carries [[host_intrinsic]] blocks")

    # ---- ground-truth pins (the probe dump) ----
    pins: dict[str, str] = {}
    for ln in TYPENAMES.read_text().splitlines():
        if "\t" not in ln:
            continue
        name, sig = ln.split("\t", 1)
        pins[name.strip()] = sig.strip()

    # ---- the public + cs sets ----
    h_names = set(re.findall(r"\blila_[a-z0-9_]+\s*\(", LILA_H.read_text()))
    h_names = {n.rstrip("( \t") for n in h_names}
    cs_names = set(re.findall(r"\blila_[a-z0-9_]+\s*\(", BRIDGE_CS.read_text()))
    cs_names = {n.rstrip("( \t") for n in cs_names}

    # ---- walk lila_c.zig: groups + docs + export names ----
    entries: list[dict] = []
    group = "misc"
    pending_doc: list[str] = []
    for raw in LILA_C.read_text().splitlines():
        stripped = raw.strip()
        m_banner = re.match(r"^// -+ (.*?) -+$", stripped)
        if m_banner:
            group = slugify(m_banner.group(1))
            pending_doc = []
            continue
        if stripped.startswith("///"):
            pending_doc.append(stripped[3:].strip())
            continue
        m_fn = re.match(r"^pub export fn (lila_[a-z0-9_]+)\s*\(", stripped)
        if m_fn:
            name = m_fn.group(1)
            if name not in pins:
                sys.exit(f"export {name} has no probe pin (re-run the typename probe)")
            entries.append({
                "name": name,
                "zig": pins[name],
                "public": name in h_names,
                "cs": name in cs_names,
                "group": group,
                "doc": " ".join(pending_doc) if pending_doc else "",
                "line": None,
            })
        elif not stripped.startswith("//"):
            pending_doc = []

    if len(entries) != len(pins):
        sys.exit(f"harvest mismatch: {len(entries)} exports walked vs {len(pins)} probe pins")

    # ---- emit the spec section ----
    lines: list[str] = []
    lines.append("")
    lines.append("# ===========================================================================")
    lines.append("# [[host_intrinsic]] — THE HOST ABI (lila_c.zig's `lila_*` C exports).")
    lines.append("#")
    lines.append("# `zig` is the EXACT @typeName pin string of the export (param names are")
    lines.append("# dropped by the language; the C calling convention is part of the type).")
    lines.append("# The generator comptime-pins every one against lila_c.zig, so an export")
    lines.append("# can never drift from the manifest silently.")
    lines.append("#")
    lines.append("#   public = true -> declared in hosting/include/lila.h (the documented")
    lines.append("#                   surface; SPEC-10 pins the header against this table)")
    lines.append("#   cs     = true -> P/Invoked in hosting/unity/LilaBridge.cs (SPEC-11)")
    lines.append("#")
    lines.append("# Adding a host intrinsic: ONE block here + the `pub export fn` body in")
    lines.append("# lila_c.zig (the math). The registry, the signature pins and the mirror")
    lines.append("# coverage gates stamp out automatically on `cargo build`.")
    lines.append("# ===========================================================================")
    for e in entries:
        lines.append("")
        lines.append("[[host_intrinsic]]")
        lines.append(f'name   = "{e["name"]}"')
        lines.append(f'zig    = "{toml_escape(e["zig"])}"')
        lines.append(f'public = {"true" if e["public"] else "false"}')
        if e["cs"]:
            lines.append('cs     = true')
        if e["group"] != "misc":
            lines.append(f'group  = "{e["group"]}"')
        if e["doc"]:
            lines.append(f'doc    = "{toml_escape(e["doc"])}"')

    with open(SPEC, "a") as f:
        f.write("\n".join(lines) + "\n")
    pub = sum(1 for e in entries if e["public"])
    cs = sum(1 for e in entries if e["cs"])
    print(f"appended {len(entries)} [[host_intrinsic]] blocks "
          f"({pub} public / {cs} cs-mirrored) to spec/render_spec.toml")


if __name__ == "__main__":
    main()
