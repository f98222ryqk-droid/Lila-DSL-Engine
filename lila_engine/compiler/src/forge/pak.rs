//! ============================================================================
//! FORGE — SUBSYSTEM PAK (v49, P26.1): the .lilapak pack layer
//! ============================================================================
//!
//! THE RUNG'S NAMED SCOPE: "region manifests + FGM1's runtime consumer,
//! sha256-locked like the manifest discipline." Until v49 the forge's
//! sidecars shipped as TWO LOOSE FILES (game.forgepack + game.lilamanifest)
//! whose integrity lived in a JSON field hosts were trusted to check, and
//! the only FGM1 readers were the Unity/Unreal importers — each host
//! re-implementing the section walk. The .lilapak closes both halves at
//! once: ONE sealed, self-describing container whose every region is
//! digest-locked, and ONE runtime consumer (runtime/src/pak.zig, exported
//! through the lila_pak_* C ABI) that verifies and serves the regions —
//! the wgpu host and the editor ask the ENGINE, and never parse a byte.
//!
//! THE CONTAINER (LPAK1, little-endian):
//!
//!     0:   "LPAK"          magic
//!     4:   u16 version     1
//!     6:   u16 flags       0 (reserved — v1 consumers must reject nonzero)
//!     8:   u32 n_regions
//!     12:  u32 toc_off     48 (fixed for v1; lets a future version grow
//!                          the header without inventing a new magic)
//!     16:  u8[32]          toc_sha256 — sha256 over the TOC bytes only
//!     48:  TOC — n_regions × 48-byte region manifest rows:
//!              +0   tag[4]      the forgepack section tag ("LMAN",
//!                               "MESH", "ATL1", "ATLS", "TBL1", ...)
//!              +4   u32 index   the per-tag ordinal (u32::MAX = the
//!                               reserved page marker, as in FGP1)
//!              +8   u32 offset  file-relative, 16-byte aligned
//!              +12  u32 len
//!              +16  u8[32]      sha256 of the region's payload bytes
//!     48 + 48n:  the region payloads, 16-byte aligned, zero padding
//!                between them.
//!
//! REGION 0 IS ALWAYS "LMAN" — the JSON manifest itself as a region (the
//! decisions lockfile rides INSIDE the pack, digest-locked like everything
//! else; its own `libyte_sha256` + `forgepack_sha256` fields bind the pak
//! to the cartridge and to the FGP1 bytes the Unity/Unreal importers still
//! read). Regions 1..n are the forgepack's sections IN DIRECTORY ORDER,
//! byte-identical payloads — one forge, one set of section bytes, two
//! container doors (the v46 two-door doctrine applied to containers: the
//! downstream has never seen a filename).
//!
//! THE LOCK CHAIN, three links, every one a named fire at load:
//!     TOC bytes      <- toc_sha256 in the header
//!     region bytes   <- each region's sha256 in the TOC
//!     decisions JSON <- the LMAN region's sha256 (it pins libyte +
//!                        forgepack digests in turn)
//! Tamper any byte anywhere and the load refuses, by name.
//!
//! The alignment law: region offsets are 16-byte aligned so a host can
//! hand the whole file to a GPU uploader (or mmap it) and slice regions
//! without copies; the engine's zero-copy FGM1 views lean on it too
//! (every FGM1 field is 4-byte sized, so 16-alignment of the region keeps
//! the vert/index/meshlet tables naturally aligned for pointer casts).

use super::{Forgepack, sha256_hex_of_raw};

/// Raw (binary) SHA-256 — the digest form the TOC stores. Same compression
/// function as the manifest's hex sha256 (mod.rs); kept as ONE
/// implementation: mod.rs's sha256() delegates here.
pub fn sha256_raw(bytes: &[u8]) -> [u8; 32] {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];
    let mut h: [u32; 8] = [
        0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
        0x5be0cd19,
    ];
    let bitlen = (bytes.len() as u64).wrapping_mul(8);
    let mut msg = bytes.to_vec();
    msg.push(0x80);
    while msg.len() % 64 != 56 {
        msg.push(0);
    }
    msg.extend_from_slice(&bitlen.to_be_bytes());
    for chunk in msg.chunks(64) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                chunk[i * 4],
                chunk[i * 4 + 1],
                chunk[i * 4 + 2],
                chunk[i * 4 + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let (mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut hh) =
            (h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7]);
        for i in 0..64 {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let t1 = hh
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(K[i])
                .wrapping_add(w[i]);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let t2 = s0.wrapping_add(maj);
            hh = g;
            g = f;
            f = e;
            e = d.wrapping_add(t1);
            d = c;
            c = b;
            b = a;
            a = t1.wrapping_add(t2);
        }
        h[0] = h[0].wrapping_add(a);
        h[1] = h[1].wrapping_add(b);
        h[2] = h[2].wrapping_add(c);
        h[3] = h[3].wrapping_add(d);
        h[4] = h[4].wrapping_add(e);
        h[5] = h[5].wrapping_add(f);
        h[6] = h[6].wrapping_add(g);
        h[7] = h[7].wrapping_add(hh);
    }
    let mut out = [0u8; 32];
    for (i, v) in h.iter().enumerate() {
        out[i * 4..i * 4 + 4].copy_from_slice(&v.to_be_bytes());
    }
    out
}

/// The manifest region's tag — always region 0, always index 0.
pub const MANIFEST_TAG: [u8; 4] = *b"LMAN";

/// Round up to the region alignment.
fn align16(v: usize) -> usize {
    (v + 15) & !15
}

/// Assemble the .lilapak: the manifest JSON as region 0, then every
/// forgepack section as a region (directory order, byte-identical
/// payloads). Panics only on the internal Forgepack invariant (dir lens
/// must sum to data.len()) — the sole producer is Forgepack::push.
pub fn build(manifest_json: &str, pack: &Forgepack) -> Vec<u8> {
    // ---- the region list: LMAN first, then the pack's sections ----
    let n_pack = pack.dir.len();
    let mut tags: Vec<[u8; 4]> = Vec::with_capacity(1 + n_pack);
    let mut idxs: Vec<u32> = Vec::with_capacity(1 + n_pack);
    let mut payloads: Vec<&[u8]> = Vec::with_capacity(1 + n_pack);
    tags.push(MANIFEST_TAG);
    idxs.push(0);
    payloads.push(manifest_json.as_bytes());
    let mut off = 0usize;
    for s in &pack.dir {
        let end = off + s.len as usize;
        // the internal invariant: the directory IS the data's shape
        assert!(
            end <= pack.data.len(),
            "internal: forgepack directory outruns its data (dir len {} at section {})",
            s.len,
            tags.len()
        );
        payloads.push(&pack.data[off..end]);
        tags.push(s.tag);
        idxs.push(s.index);
        off = end;
    }
    assert_eq!(
        off,
        pack.data.len(),
        "internal: forgepack directory does not tile its data"
    );

    // ---- offsets: TOC first, then payloads at 16-byte alignment ----
    let n_regions = payloads.len();
    let toc_off = 48usize;
    let toc_len = 48 * n_regions;
    let mut cursor = align16(toc_off + toc_len);
    let mut offsets: Vec<u32> = Vec::with_capacity(n_regions);
    for p in &payloads {
        offsets.push(cursor as u32);
        cursor = align16(cursor + p.len());
    }

    // ---- the TOC rows (tag, index, offset, len, sha256) ----
    let mut toc: Vec<u8> = Vec::with_capacity(toc_len);
    for i in 0..n_regions {
        toc.extend_from_slice(&tags[i]);
        toc.extend_from_slice(&idxs[i].to_le_bytes());
        toc.extend_from_slice(&offsets[i].to_le_bytes());
        toc.extend_from_slice(&(payloads[i].len() as u32).to_le_bytes());
        toc.extend_from_slice(&sha256_raw(payloads[i]));
    }
    let toc_digest = sha256_raw(&toc);

    // ---- the file: header + TOC + payloads (zero padding between) ----
    let mut out = Vec::with_capacity(cursor);
    out.extend_from_slice(b"LPAK");
    out.extend_from_slice(&1u16.to_le_bytes()); // version
    out.extend_from_slice(&0u16.to_le_bytes()); // flags (reserved)
    out.extend_from_slice(&(n_regions as u32).to_le_bytes());
    out.extend_from_slice(&(toc_off as u32).to_le_bytes());
    out.extend_from_slice(&toc_digest);
    debug_assert_eq!(out.len(), toc_off);
    out.extend_from_slice(&toc);
    let mut prev_end = toc_off + toc_len;
    for i in 0..n_regions {
        let start = offsets[i] as usize;
        debug_assert!(start >= prev_end); // alignment only ever pads forward
        out.resize(start, 0);
        out.extend_from_slice(payloads[i]);
        prev_end = start + payloads[i].len();
    }
    out
}

/// The report line's digest prefix (hex, 16 chars) — the identity stamp
/// `lilac forge` prints so a sealed build can be cross-checked by eye.
pub fn fingerprint(pak: &[u8]) -> String {
    let d = sha256_raw(pak);
    sha256_hex_of_raw(&d[..8])
}

// ---------------- tests ----------------

#[cfg(test)]
mod tests {
    use super::*;

    /// A minimal FGP1 forgepack: two sections, known bytes.
    fn toy_pack() -> Forgepack {
        let mut p = Forgepack::default();
        p.push(b"MESH", 0, &[0xAA; 25]);
        p.push(b"ATL1", u32::MAX, &[1, 2, 3, 4, 5, 6, 7]);
        p
    }

    fn u32le(b: &[u8], o: usize) -> u32 {
        u32::from_le_bytes([b[o], b[o + 1], b[o + 2], b[o + 3]])
    }
    fn u16le(b: &[u8], o: usize) -> u16 {
        u16::from_le_bytes([b[o], b[o + 1]])
    }

    #[test]
    fn sha256_raw_known_vectors() {
        // FIPS 180-4 vectors — the same constants mod.rs's hex sha256 pins
        let hex = |d: &[u8]| d.iter().map(|b| format!("{:02x}", b)).collect::<String>();
        assert_eq!(hex(&sha256_raw(b"")), "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
        assert_eq!(hex(&sha256_raw(b"abc")), "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad");
        assert_eq!(
            hex(&sha256_raw(b"The quick brown fox jumps over the lazy dog")),
            "d7a8fbb307d7809469ca9abcb0082e4f8d5651e46d3cdb762d02d0bf37c9e592"
        );
        // one block boundary + a partial second block (padding paths)
        assert_eq!(
            hex(&sha256_raw(&[b'x'; 55])),
            "d5e285683cd4efc02d021a5c62014694958901005d6f71e89e0989fac77e4072"
        );
        assert_eq!(
            hex(&sha256_raw(&[b'x'; 64])),
            "7ce100971f64e7001e8fe5a51973ecdfe1ced42befe7ee8d5fd6219506b5393c"
        );
    }

    #[test]
    fn pak_layout_pins() {
        let pak = build("{\"a\":1}", &toy_pack());
        assert_eq!(&pak[0..4], b"LPAK");
        assert_eq!(u16le(&pak, 4), 1); // version
        assert_eq!(u16le(&pak, 6), 0); // flags
        assert_eq!(u32le(&pak, 8), 3); // LMAN + MESH + ATL1
        assert_eq!(u32le(&pak, 12), 48); // toc_off
        // region 0 is LMAN, index 0, 16-aligned
        assert_eq!(&pak[48..52], b"LMAN");
        assert_eq!(u32le(&pak, 52), 0);
        let o0 = u32le(&pak, 56) as usize;
        assert_eq!(o0 % 16, 0);
        let l0 = u32le(&pak, 60) as usize;
        assert_eq!(&pak[o0..o0 + l0], b"{\"a\":1}");
        // sections follow in directory order with their tags/indices
        assert_eq!(&pak[48 + 48..48 + 52], b"MESH");
        assert_eq!(u32le(&pak, 48 + 52), 0);
        assert_eq!(&pak[48 + 96..48 + 100], b"ATL1");
        assert_eq!(u32le(&pak, 48 + 100), u32::MAX);
        // every region offset is 16-aligned
        for i in 0..3 {
            assert_eq!(u32le(&pak, 48 + i * 48 + 8) % 16, 0, "region {}", i);
        }
    }

    #[test]
    fn pak_region_payloads_byte_identical() {
        // THE TWO-DOOR CLAIM, at container scale: every .lilapak region is
        // the forgepack's section payload, byte for byte, at the TOC's
        // (offset, len) — one forge, one set of section bytes, two doors.
        let pack = toy_pack();
        let fgp = pack.emit();
        let pak = build("{}", &pack);
        // walk the FGP1 directory independently and find each payload in
        // the pak at exactly the LPAK TOC's slice
        let n = u32le(&fgp, 4) as usize;
        let mut fgp_off = 8 + n * 12;
        for s in 0..n {
            let to = 8 + s * 12;
            let tag = &fgp[to..to + 4];
            let len = u32le(&fgp, to + 8) as usize;
            let payload = &fgp[fgp_off..fgp_off + len];
            // find the pak's matching region row (region s+1: after LMAN)
            let po = 48 + (s + 1) * 48;
            assert_eq!(&pak[po..po + 4], tag, "region {} tag", s + 1);
            let off = u32le(&pak, po + 8) as usize;
            let plen = u32le(&pak, po + 12) as usize;
            assert_eq!(plen, len);
            assert_eq!(&pak[off..off + plen], payload, "region {} bytes", s + 1);
            fgp_off += len;
        }
    }

    /// The test-local verifier — the Rust mirror of runtime/src/pak.zig's
    /// load-time checks, used by the tamper tests to prove the lock chain
    /// fires (the runtime's own suite carries the authoritative copy).
    fn verify_structure(pak: &[u8]) -> Result<(), &'static str> {
        if pak.len() < 48 || &pak[0..4] != b"LPAK" {
            return Err("bad magic");
        }
        if u16le(pak, 4) != 1 || u16le(pak, 6) != 0 {
            return Err("version/flags");
        }
        let n = u32le(pak, 8) as usize;
        let toc_off = u32le(pak, 12) as usize;
        if toc_off != 48 {
            return Err("toc_off");
        }
        if pak.len() < toc_off + 48 * n {
            return Err("toc truncated");
        }
        let toc = &pak[toc_off..toc_off + 48 * n];
        if sha256_raw(toc) != pak[16..48] {
            return Err("TOC digest mismatch");
        }
        for i in 0..n {
            let e = toc_off + i * 48;
            let off = u32le(pak, e + 8) as usize;
            let len = u32le(pak, e + 12) as usize;
            if off % 16 != 0 {
                return Err("region not aligned");
            }
            if off.checked_add(len).map_or(true, |end| end > pak.len()) {
                return Err("region out of bounds");
            }
            if sha256_raw(&pak[off..off + len]) != pak[e + 16..e + 48] {
                return Err("region digest mismatch");
            }
        }
        Ok(())
    }

    #[test]
    fn pak_lock_chain_fires() {
        let pak = build("{\"sealed\":true}", &toy_pack());
        assert!(verify_structure(&pak).is_ok());

        // (a) tamper a PAYLOAD byte -> that region's digest fires
        let mut t = pak.clone();
        let o0 = u32le(&pak, 56) as usize; // LMAN offset
        t[o0] ^= 0xFF;
        assert_eq!(verify_structure(&t), Err("region digest mismatch"));

        // (b) tamper a TOC byte (an offset) -> the header's TOC digest fires
        let mut t = pak.clone();
        t[48 + 48 + 8] ^= 1; // region 1's offset low byte
        assert_eq!(verify_structure(&t), Err("TOC digest mismatch"));

        // (c) truncate the file -> structure fire (never a panic, never a
        // silent short read: the runtime bounds-checks with checked_add)
        let t = &pak[..pak.len() - 3];
        assert!(verify_structure(t).is_err());

        // (d) empty-file / bad-magic classes
        assert!(verify_structure(b"").is_err());
        assert!(verify_structure(b"XPAK............").is_err());
    }

    #[test]
    fn pak_fingerprint_is_stable() {
        let pak = build("{}", &toy_pack());
        let f1 = fingerprint(&pak);
        let f2 = fingerprint(&build("{}", &toy_pack()));
        assert_eq!(f1, f2);
        assert_eq!(f1.len(), 16);
    }
}
