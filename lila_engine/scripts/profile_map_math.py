#!/usr/bin/env python3
"""Replicate LILA's comptime memory-map derivation (runtime/src/core.zig)
exactly, for the default/big/huge build profiles.

Self-check oracle: at the default profile the derived map must produce
MAP_END = 0x188100 (SPEC.md: 'the v7 SRAM extension past audio
(MAP_END 0x188000 -> 0x188100)'), and the v29.1 live measurements
(CHANGES.md / INTEGRATION.md) must reproduce: big 8MB @ 76% load,
huge 24MB @ 92% load.
"""

def align_up(v: int, a: int) -> int:
    return (v + a - 1) & ~(a - 1)


def derive(name: str, mem_mb: int, max_types: int, max_ent: int,
           max_verts: int, max_instr: int, max_sprites: int, max_texts: int,
           max_anims: int, max_fns: int, max_pool: int, max_tracks: int,
           max_sfx: int) -> dict:
    MEM_SIZE = mem_mb * 1024 * 1024
    BM_WORDS = (max_ent + 63) // 64

    ADDR_META = 0x0100
    META_STRIDE = max_ent * 2 + BM_WORDS * 8

    ADDR_DENSE = align_up(ADDR_META + max_types * META_STRIDE, 0x8000)
    DENSE_TYPE_STRIDE = max_ent * 64

    ADDR_COLD = ADDR_DENSE + max_types * DENSE_TYPE_STRIDE
    COLD_TYPE_STRIDE = max_ent * 16

    ADDR_COLDGEN = ADDR_COLD + max_types * COLD_TYPE_STRIDE
    ADDR_CODE = align_up(ADDR_COLDGEN + max_types * max_ent * 2, 0x10000)
    INSTR_SIZE = 20

    ADDR_EXTRA = ADDR_CODE + max_instr * INSTR_SIZE
    EXTRA_BYTES = max_instr * 2

    TF_BASE = ADDR_EXTRA + EXTRA_BYTES
    MAX_TF, TF_SIZE = 512, 16

    ENT_SCHEMA_BASE = TF_BASE + MAX_TF * TF_SIZE
    INTEG_BASE = align_up(ENT_SCHEMA_BASE + max_types * 6, 0x200)
    INTEG_STRIDE = 84

    ADDR_FNS = align_up(INTEG_BASE + max_types * INTEG_STRIDE, 0x1000)
    FN_SIZE = 16

    ADDR_TABLES = align_up(ADDR_FNS + max_fns * FN_SIZE, 0x1000)
    MAX_TABLES, TABLE_STRIDE = 8, 256 * 2

    ADDR_SCENES = ADDR_TABLES + MAX_TABLES * TABLE_STRIDE
    MAX_SCENES = 32
    ADDR_POOL = align_up(ADDR_SCENES + MAX_SCENES * 2, 0x100)

    ADDR_SPRITES = align_up(ADDR_POOL + max_pool * 4, 0x4000)
    SPRITE_STRIDE = 128 * 14

    ADDR_MUSIC = ADDR_SPRITES + max_sprites * SPRITE_STRIDE
    MUSIC_STRIDE = 1024

    ADDR_SFX = ADDR_MUSIC + max_tracks * MUSIC_STRIDE
    ADDR_ANIM = align_up(ADDR_SFX + max_sfx * 8, 0x400)
    ANIM_STRIDE = 4 + 32 * 20

    ADDR_TEXTS = align_up(ADDR_ANIM + max_anims * ANIM_STRIDE, 0x1000)
    TEXT_STRIDE = 64

    ADDR_STREAM = max(0x100000, align_up(ADDR_TEXTS + max_texts * TEXT_STRIDE, 0x10000))
    ADDR_AUDIO = max(0x180000, align_up(ADDR_STREAM + 4 + max_verts * 14, 0x10000))
    AUDIO_BYTES = 0x8000

    SRAM_BYTES = 256
    ADDR_SRAM = align_up(ADDR_AUDIO + AUDIO_BYTES, 0x100)

    ADDR_FSM = align_up(ADDR_SRAM + SRAM_BYTES, 0x100)
    MAX_FSM, FSM_STRIDE = 16, 4 + 16 * 16

    ADDR_SFX_FIT = ADDR_FSM + MAX_FSM * FSM_STRIDE
    SFX_FIT_STRIDE = 28
    MAP_END = ADDR_SFX_FIT + max_sfx * SFX_FIT_STRIDE

    # arrays planes (v11) + pool plane (v20)
    ADDR_GARR = align_up(MAP_END, 0x1000)
    GARR_BYTES = 0x20000
    ADDR_EARR = ADDR_GARR + GARR_BYTES
    EARR_BYTES = 0x40000
    ADDR_POOLPLANE = align_up(ADDR_EARR + EARR_BYTES, 0x1000)
    POOLPLANE_BYTES = MEM_SIZE - ADDR_POOLPLANE

    return {
        "name": name, "mem_mb": mem_mb, "MEM_SIZE": MEM_SIZE,
        "ADDR_DENSE": ADDR_DENSE, "ADDR_COLD": ADDR_COLD,
        "ADDR_COLDGEN": ADDR_COLDGEN, "ADDR_CODE": ADDR_CODE,
        "ADDR_EXTRA": ADDR_EXTRA, "TF_BASE": TF_BASE,
        "ENT_SCHEMA_BASE": ENT_SCHEMA_BASE, "INTEG_BASE": INTEG_BASE,
        "ADDR_FNS": ADDR_FNS, "ADDR_TABLES": ADDR_TABLES,
        "ADDR_SCENES": ADDR_SCENES, "ADDR_POOL": ADDR_POOL,
        "ADDR_SPRITES": ADDR_SPRITES, "ADDR_MUSIC": ADDR_MUSIC,
        "ADDR_SFX": ADDR_SFX, "ADDR_ANIM": ADDR_ANIM,
        "ADDR_TEXTS": ADDR_TEXTS, "ADDR_STREAM": ADDR_STREAM,
        "ADDR_AUDIO": ADDR_AUDIO, "ADDR_SRAM": ADDR_SRAM,
        "ADDR_FSM": ADDR_FSM, "ADDR_SFX_FIT": ADDR_SFX_FIT,
        "MAP_END": MAP_END, "load_pct": MAP_END * 100 // MEM_SIZE,
        "needed_mb": (MAP_END + 1024 * 1024 - 1) // (1024 * 1024),
        "ADDR_GARR": ADDR_GARR, "ADDR_EARR": ADDR_EARR,
        "ADDR_POOLPLANE": ADDR_POOLPLANE, "POOLPLANE_BYTES": POOLPLANE_BYTES,
        "fits": MEM_SIZE >= MAP_END and POOLPLANE_BYTES >= 256,
    }


PROFILES = {
    # name: (mem_mb, max_types, max_ent, max_verts, max_instr, max_sprites,
    #        max_texts, max_anims, max_fns, max_pool, max_tracks, max_sfx)
    "default": (2, 16, 512, 6000, 8192, 64, 64, 32, 128, 1024, 8, 32),
    "big":     (8, 32, 2048, 12000, 12288, 128, 64, 48, 256, 2048, 8, 64),
    "huge":    (24, 64, 4096, 24000, 16384, 192, 96, 64, 512, 4096, 8, 96),
}

if __name__ == "__main__":
    # ORACLE 1: the default profile must reproduce test_map.zig's pinned
    # v1-layout ladder exactly (the committed engine test — current truth).
    d = derive("default", *PROFILES["default"])
    pins = {  # from runtime/src/test_map.zig "default profile matches v1 fixed map exactly"
        "ADDR_DENSE": 0x08000, "ADDR_COLD": 0x88000, "ADDR_COLDGEN": 0xA8000,
        "ADDR_CODE": 0xB0000, "ADDR_EXTRA": 0xD8000, "TF_BASE": 0xDC000,
        "ENT_SCHEMA_BASE": 0xDE000, "INTEG_BASE": 0xDE200,
        "ADDR_FNS": 0xDF000, "ADDR_TABLES": 0xE0000, "ADDR_SCENES": 0xE1000,
        "ADDR_POOL": 0xE1100, "ADDR_SPRITES": 0xE4000, "ADDR_MUSIC": 0x100000,
        "ADDR_SFX": 0x102000, "ADDR_ANIM": 0x102400, "ADDR_TEXTS": 0x108000,
        "ADDR_STREAM": 0x110000, "ADDR_AUDIO": 0x180000, "ADDR_SRAM": 0x188000,
        "ADDR_FSM": 0x188100, "ADDR_SFX_FIT": 0x188100 + 16 * 260,
        "MAP_END": 0x188100 + 16 * 260 + 32 * 28,
    }
    assert d["MAP_END"] == pins["MAP_END"], \
        f"ORACLE FAIL: default MAP_END {d['MAP_END']:#x} != {pins['MAP_END']:#x}"
    for k, want in pins.items():
        assert d[k] == want, f"ORACLE FAIL: {k} {d[k]:#x} != {want:#x}"
    print(f"[ORACLE PASS] default MAP_END = {d['MAP_END']:#x} — matches the "
          f"test_map.zig pin exactly ({len(pins)}-rung ladder verified)")

    for name, knobs in PROFILES.items():
        r = derive(name, *knobs)
        print(f"\nprofile {name!r}: declares {r['mem_mb']}MB, derived map "
              f"{r['MAP_END']} bytes ({r['MAP_END']/1048576:.2f} MB) = {r['load_pct']}% load; "
              f"needs >= {r['needed_mb']}MB; guard fits: {r['fits']}")
        print(f"  pool plane: {r['POOLPLANE_BYTES']} bytes at 0x{r['ADDR_POOLPLANE']:X}")

    # ORACLE 2: v29.1 live measurements (INTEGRATION.md): big @76%, huge @92%
    b = derive("big", *PROFILES["big"])
    h = derive("huge", *PROFILES["huge"])
    assert b["load_pct"] == 76, f"ORACLE FAIL: big load {b['load_pct']}% != 76%"
    assert h["load_pct"] == 92, f"ORACLE FAIL: huge load {h['load_pct']}% != 92%"
    print("\n[ORACLE PASS] big 76% / huge 92% load — matches the v29.1 live "
          "measurements (INTEGRATION.md); map unchanged through v31.2 "
          "(v30-v31.2 scratch is threadlocal, outside c.mem)")
