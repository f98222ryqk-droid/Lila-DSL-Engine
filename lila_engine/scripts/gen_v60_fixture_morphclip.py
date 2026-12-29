#!/usr/bin/env python3
"""gen_v60_fixture_morphclip — sha256 fixture pin validator (see fixture_pins.py)."""
import fixture_pins

PINS = {
    'wobble.gltf': '8b35ee80f78555787d508301f508e371d97f0fac113e5b389bf2585e28fe74b5',
    'wobble.glb': '395c67a09817fb500400b82e1665e1c612750dc1a9a75f6357d71bca51d62a90',
    'morphclip.lila': '8772bd2c491f3f0d17cfc4e6c7e9462b466b1403357ee00e6d40bca3e0fc9122',
}

if __name__ == "__main__":
    raise SystemExit(fixture_pins.run('gen_v60_fixture_morphclip', 'demo/forge_morphclip', PINS))
