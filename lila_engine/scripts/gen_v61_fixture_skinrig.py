#!/usr/bin/env python3
"""gen_v61_fixture_skinrig — sha256 fixture pin validator (see fixture_pins.py)."""
import fixture_pins

PINS = {
    'rigstrip.gltf': 'bda287d13fc1ce7fdb38ab9a76812310cd11784542b25876aa317cb67c583db6',
    'rigstrip.glb': 'e44ba2cb7163d6040a8b54f9dbca49da0bbe6a40cf0e0a811b42e5d132a2b2f2',
    'assets.lilaforge': '156f8eb594ecbf8df1c5eb3c2c055996beaf5cb1bbb39aa7ccb3c13359151632',
    'rigskin.lila': '4872043fba41027c7acb6f85361a475033b6d6b81ce0045a0c341b7397e628e6',
    'game.forgepack': 'fde88a8a5e2529a930779b607fc49e55e22e693b4f4a2c6ea963e673b951c696',
    'game.lilapak': 'ce73fb62f34094c3670085bf981d4966397a1d9b6459ef31be637cc8b3076e72',
    'game.lilamanifest': '2f136be324fbd7c4028f22a065918f2d3132b98507fe9924f19c970d26508fb3',
    'game.minelist': 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
}

if __name__ == "__main__":
    raise SystemExit(fixture_pins.run('gen_v61_fixture_skinrig', 'demo/forge_skinrig', PINS))
