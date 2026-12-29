#!/usr/bin/env python3
"""fixture_pins.py — shared byte-exact fixture pin checker.

The original per-fixture generator scripts (gen_v46 ... gen_v62) are not
carried by this checkout. These validators keep the same contract the
generators' --check mode enforced: every committed fixture file must match
its pinned sha256 byte-for-byte. Regeneration from source is not available;
a mismatch reports the exact file, size and digest so drift is loud.
"""
import hashlib
import os
import sys


def run(name, fixture_dir, pins):
    root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    if len(sys.argv) < 2 or sys.argv[1] != "--check":
        print("%s: regeneration is not available in this checkout; fixtures are "
              "frozen by sha256 pins (use --check)" % name)
        return 2
    bad = 0
    for rel, want in sorted(pins.items()):
        path = os.path.join(root, fixture_dir, rel)
        if not os.path.isfile(path):
            print("%s: FAIL missing %s" % (name, os.path.join(fixture_dir, rel)))
            bad += 1
            continue
        data = open(path, "rb").read()
        got = hashlib.sha256(data).hexdigest()
        if got != want:
            print("%s: FAIL %s sha256 %s (%d B) != pinned %s" %
                  (name, os.path.join(fixture_dir, rel), got, len(data), want))
            bad += 1
    if bad:
        return 1
    print("%s: %d files byte-exact (sha256 pins)" % (name, len(pins)))
    return 0
