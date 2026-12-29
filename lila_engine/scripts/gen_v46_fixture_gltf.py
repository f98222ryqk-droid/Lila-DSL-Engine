#!/usr/bin/env python3
"""gen_v46_fixture_gltf — sha256 fixture pin validator (see fixture_pins.py)."""
import fixture_pins

PINS = {
    'lattice.obj': '4ed56a7d0e9af21078ee684b7ea965970ab29d8f6d5b07f470c52d682618d26c',
    'lattice.gltf': '2fe3abe051efdc69b48711b24b13cf9bfb51a7e222f9630f3be2e2689b6dc2bd',
    'lattice.glb': '1f196d88064f4ef6d304ef617a34252ac7a22db1df93f30d89df5afbad466149',
    'lattice.bin': 'd67df7dd13207259fec78ce91c33384e93efae71efe9144ecfe93556c3d010d2',
    'v46_mesh.lila': '7cac4d25e6f645a0f75be6a65dba2b9406376d2cbb6165d457d2febb441584f2',
    'assets.lilaforge': '8d392a1fe6438618f4c158f00d7667a95ec39076777629e9947ce15f6d0813c4',
}

if __name__ == "__main__":
    raise SystemExit(fixture_pins.run('gen_v46_fixture_gltf', 'demo/forge_mesh', PINS))
