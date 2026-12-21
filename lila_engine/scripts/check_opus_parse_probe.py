#!/usr/bin/env python3
"""Slice 14d-1 Opus parse gate anti-vacuous source patches.

Each patch replaces one exact source line and adds a marker that the gate
must find before the sabotaged probe is compiled. The patched source must
then break the baseline expectation checked by the gate.
"""
import sys


def replace_once(path, old, new):
    s = open(path).read()
    if old not in s:
        raise SystemExit(f"FAIL: patch target not found in {path}: {old!r}")
    if s.replace(old, new, 1) == s:
        raise SystemExit(f"FAIL: patch did not change {path}")
    open(path, "w").write(s.replace(old, new, 1))


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: check_opus_parse_probe.py patch_toc|patch_preskip|patch_crc <source>")
    cmd, path = sys.argv[1], sys.argv[2]
    if cmd == "patch_toc":
        old = "if (payload.len < 2 or (payload.len % 2) != 0) return error.BadPacket;"
        new = "if (payload.len < 2) return error.BadPacket; // SABOTAGE_TOC_LEN_LANDED"
    elif cmd == "patch_preskip":
        old = "const pre_skip = rd16(p, 10);"
        new = "const pre_skip: u16 = 0; // SABOTAGE_PRESKIP_ZERO_LANDED"
    elif cmd == "patch_crc":
        old = "const crc_enable: bool = true; // OGG_CRC_ENABLE"
        new = "const crc_enable: bool = false; // OGG_CRC_ENABLE // SABOTAGE_OPUS_CRC_OK_LANDED"
    else:
        raise SystemExit(f"unknown patch command: {cmd}")
    replace_once(path, old, new)


if __name__ == "__main__":
    main()
