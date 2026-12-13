#!/usr/bin/env python3
"""sync_game_sample.py — v23.13: mirror demo/voidrunner.lila into the
browser editor's sample list.

The editor is a single self-contained page (no server, no fs), so the
Stage 3 game rides INSIDE editor.html as the 4th sample. This script
injects the cart source at the @@GAME@@ marker (first run) and re-syncs
the embedded copy on later runs (idempotent).
scripts/editor_flow_test.mjs asserts the embedded copy is byte-identical
to demo/voidrunner.lila, so the two can never drift silently.

Usage: python3 scripts/sync_game_sample.py   (from the repo root)
"""
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
GAME = ROOT / "demo" / "voidrunner.lila"
ED = ROOT / "web" / "editor.html"
MARK = "@@GAME@@"
# the sample slot: from the sync comment to the closing backtick-comma
SLOT = re.compile(
    r'(\n  // The Stage 3 game[\s\S]*?\n  "voidrunner \(the game\)": `)[\s\S]*?(`,\n\};)',
)

src = GAME.read_text()
if "`" in src:
    sys.exit("voidrunner.lila contains a backtick — the JS template literal would break; escape handling needed")
html = ED.read_text()

if MARK in html:
    assert html.count(MARK) == 1, "expected exactly one @@GAME@@ marker"
    html = html.replace(MARK, src)
    ED.write_text(html)
    print(f"injected {len(src)} bytes of voidrunner.lila into web/editor.html")
elif SLOT.search(html):
    html = SLOT.sub(lambda m: m.group(1) + src + m.group(2), html, count=1)
    ED.write_text(html)
    print(f"re-synced {len(src)} bytes of voidrunner.lila in web/editor.html")
    if src not in ED.read_text():
        sys.exit("internal error: post-write verification failed")
else:
    sys.exit("editor.html has no @@GAME@@ marker and no sample slot — was the sample removed?")
