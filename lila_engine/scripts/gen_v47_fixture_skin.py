#!/usr/bin/env python3
"""gen_v47_fixture_skin — sha256 fixture pin validator (see fixture_pins.py)."""
import fixture_pins

PINS = {
    'skin_strip.gltf': '1bba547a9856d9f5f02ed415407edf5d06f40195462be72759433bdc518027fa',
    'skin_strip.glb': 'daa591d60a05609462c707b7bbcc8c3c725790c7c05773b35751b09c230bac6e',
    'skin_blend.lila': '903efc31ccadbaffe984820ff7f24744b115395ec2ec7e62408d3dc71d66fb93',
}

if __name__ == "__main__":
    raise SystemExit(fixture_pins.run('gen_v47_fixture_skin', 'demo/forge_skin', PINS))
