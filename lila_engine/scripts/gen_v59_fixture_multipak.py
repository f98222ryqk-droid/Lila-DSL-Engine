#!/usr/bin/env python3
"""gen_v59_fixture_multipak — sha256 fixture pin validator (see fixture_pins.py)."""
import fixture_pins

PINS = {
    'crate.gltf': 'd209e24022510567a944d87efad9973825241b83baa81b8d6622836c05694549',
    'crate.glb': '77c6f7423d62efe1b3f06bed9f003adcb735d5c840b05ce9335eae3fd11353dd',
    'lid_alone.gltf': '3af0f822e6ecd57fd1d2d64a130c494feb459f40a49836697bfb2f123f6950da',
    'assets.lilaforge': 'efd57377b7fe19608e85e15995e1f70bb383e495d5800f8e18c02b5aa12ff812',
    'tex8.ppm': '93ba3601885d40283df0e7dc38ee45082cfb86f5fb30cc5785c5c926b137a1b3',
    'multipak.lila': 'a0f727604a54c9c55e013937309b0e0c3d7308a0d9e869870dfb4b588c24e192',
    'game.forgepack': '2017163934f82edaf17aa0b5252e013d6c047fa5ebd69a34b85b2f1f67bfd99f',
    'game.lilapak': '8ae4191b6658932747a9db8f81fc57e0b6da0ad6abf1f831e67d5eb2eeec5d2f',
    'game.lilamanifest': '786c8aae99abaf84e259c460a9fecdcf1c4eb1ac98b444d99ce3cef2f3071274',
    'game.minelist': 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
}

if __name__ == "__main__":
    raise SystemExit(fixture_pins.run('gen_v59_fixture_multipak', 'demo/forge_multipak', PINS))
