#!/usr/bin/env python3
"""gen_v48_fixture_clips — sha256 fixture pin validator (see fixture_pins.py)."""
import fixture_pins

PINS = {
    'clip_walk.gltf': '607c65d55e88e5a3d256c553a06967df94c93ace802ecff5536cf5f3145c077c',
    'clip_walk.glb': '8a12bfe969b155bcb27eafc41011eecdd847ebb9140e27aa8ff850da1718d786',
    'clip_walk.lila': '2d90b01900e60a733d9f83c63ef5a57e5295a78ec9ba70f658f1cbe54f6753ae',
}

if __name__ == "__main__":
    raise SystemExit(fixture_pins.run('gen_v48_fixture_clips', 'demo/forge_clips', PINS))
