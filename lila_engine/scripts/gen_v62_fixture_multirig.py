#!/usr/bin/env python3
"""gen_v62_fixture_multirig — sha256 fixture pin validator (see fixture_pins.py)."""
import fixture_pins

PINS = {
    'multirig.gltf': 'aa31b1a8f66446b72e3f47fb0d530be531a082ea2cfaa0955b19fb156ba4a935',
    'multirig.glb': '984f0989d3ded85a508ccc8b0e76de1d2459038d0739785b3100625b25f71398',
    'arm_alone.gltf': '8f901ee5754b8632970d78654f38b975a3667f2986818cae11cda72872982a76',
    'multirig.bin': 'b1e61fa15895bc3d764cecec6a6f3f8f36c48e700179220a1add124293e4f5ec',
    'assets.lilaforge': '7cf68e315c74743feb6cb3b54f781c85a141c02b503a65091619cdb5a4b3fdaa',
    'multirigpak.lila': 'e4d47110eb46cddd7f320c175921a244b2e3ec45b85c930bdedca91a3cfc9add',
    'game.forgepack': '2b0f319d56897516729436e80ce5ac5f7786a1bc78d8d0ab03448e94b6017fac',
    'game.lilapak': 'f30ca7ee31a6ae9d90c27008a3822d1d80410b31cd679baf4a65e00edc12f301',
    'game.lilamanifest': '497a868561df5221e745a9cc9b7a972be4651b584620cd89e61b1fc217adf9e5',
    'game.minelist': 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
}

if __name__ == "__main__":
    raise SystemExit(fixture_pins.run('gen_v62_fixture_multirig', 'demo/forge_multirig', PINS))
