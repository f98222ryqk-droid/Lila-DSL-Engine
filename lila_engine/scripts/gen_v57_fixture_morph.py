#!/usr/bin/env python3
"""gen_v57_fixture_morph — sha256 fixture pin validator (see fixture_pins.py)."""
import fixture_pins

PINS = {
    'banner.gltf': '6e1d93dd294aad39153657de90c06f6f516d0b34191fe96a954a212d79605f52',
    'banner.glb': '8ad5df847e1f3c1daad3df7e00e1cd6d794e19dbcfa78ef08a3dc48c725d9579',
    'morph_blend.lila': '92cdbab53294fc0888fe11eaefb3bf45ac42a7fff524e986fede5360c744f162',
}

if __name__ == "__main__":
    raise SystemExit(fixture_pins.run('gen_v57_fixture_morph', 'demo/forge_morph', PINS))
