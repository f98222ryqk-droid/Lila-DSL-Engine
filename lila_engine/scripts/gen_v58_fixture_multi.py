#!/usr/bin/env python3
"""gen_v58_fixture_multi — sha256 fixture pin validator (see fixture_pins.py)."""
import fixture_pins

PINS = {
    'ship.gltf': 'c955aa73719bbb4be5cd2ca4bf6f9b61ed567422fccfabe270d6d168cb4c934d',
    'ship.glb': '5bdb3cbbdb3912fc3747b2a61496f396cbe61f1b55b01a98ae2b4a5f5a9ff04c',
    'wing_alone.gltf': 'aceb9202ec12beb444bd56b533621a6f8c7588d2b3db8fdb8482fce6f7858e4c',
    'multi_sel.lila': 'cc2842d5cb76385b6fa2eb99f55f0ac076c24dd8d58e1a73d9fea71e53f5c00f',
}

if __name__ == "__main__":
    raise SystemExit(fixture_pins.run('gen_v58_fixture_multi', 'demo/forge_multi', PINS))
