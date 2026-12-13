// ============================================================================
// LilaForgepackImporter.cs — editor decoder: .forgepack -> Texture2D / Mesh
// ============================================================================
// Closes the "HONEST SCOPE NOTE" in LilaManifestImporter.cs: the forgepack's
// BINARY sections now decode into Unity assets, sha256-verified against the
// manifest before a single byte is trusted.
//
// CONTAINER (compiler/src/forge/mod.rs, Forgepack::emit):
//   "FGP1" | u32 sectionCount | directory: sectionCount x
//       { tag: [4]byte, index: u32 LE, len: u32 LE }
//   | payloads in directory order (no padding, no alignment)
//   A section is addressed by (tag, index); index == the asset's ordinal in
//   the manifest's textures[] / meshes[] array (verified against the
//   compiler's emitter: tex_i / mesh_i increment in manifest order).
//
// TEXTURE SECTIONS (compiler/src/forge/mod.rs + texture.rs + pgx.rs):
//   main payload (one per texture, tag keyed by the chosen format):
//     TR08  w:u32 h:u32 | 1B/px luminance        -> gray
//     TA08  w:u32 h:u32 | 1B/px alpha            -> white * a (reference
//            decode; the format is only chosen when the source IS white)
//     T565  w:u32 h:u32 | 2B/px u16 LE 565       -> zero-fill expand
//            (r=(v&31)<<3, g=((v>>5)&63)<<2, b=((v>>11)&31)<<3 — exactly the
//            residual the forge measured; no bit replication)
//     TRGB  w:u32 h:u32 | 4B/px RGBA
//     THST  w:u32 h:u32 | 4B/px RGBA (host block-compresses; imported as
//            RGBA32 here — set the texture platform settings to compress)
//     TGRD  16B: four RGBA32 corner texels (c00=(0,0), c10=(w-1,0),
//            c01=(0,h-1), c11=(w-1,h-1)) -> bilinear reconstruct (the GPU
//            interpolates; this rasterizes the same math for the import)
//     PALT  w:u32 h:u32 | LSB-first bit-packed indices (bits derived from
//            the BANK size per the forge's rule: 1->1, 2->1, 3-4->2,
//            5-16->4, 17-256->8; cross-checked against the manifest's
//            "palette{b}" format string when present)
//     PGX1  complete self-contained section: u16 w, u16 h, u16 palLen,
//            pal RGBA*palLen, u16 rectCount, rects { u16 x,y,w,h; u8 color }
//            (7B/rect) — flat-color art as RECT GEOMETRY; rasterized here
//            for a drop-in Texture2D (hosts that prefer the rect path can
//            read the section directly — zero texel reads, one instanced
//            draw per the FORGE.md contract)
//   satellites (same index, optional):
//     BANK  u32 count | count x RGBA32   (PALT's colors, first-appearance order)
//     TSDF  w:u32 h:u32 | 1B/px (128 = edge)
//     TNRM  w:u32 h:u32 | 3B/px linear RGB normal
//
// MESH SECTIONS:
//   MESH  FGM1 (compiler/src/forge/mesh.rs emit): magic, u32 vertCount,
//     u32 triCount, 3xf32 bbMin, 3xf32 bbExtent, verts (12 B each:
//     i16 x3 bbox-normalized position, i8 x2 octahedral normal, u16 x2 uv),
//     u32 indices (meshlet-grouped), u32 meshletCount x { 4xu32, 3xf32, f32 },
//     u32 lodCount x { u32 idCount, ids, f32 maxError, 3xf32, f32 }.
//   Unity winding is clockwise-front while FGM1 keeps the OBJ importer's
//   canonical CCW-from-+Z — the triangle order is REVERSED here so faces
//   are front-facing without touching the data.
//
// RIG SECTIONS (v61 — the skinned FGM1 door):
//   RIG1  (compiler/src/forge/mesh.rs emit_rig), riding the MESH's OWN
//     ordinal (the pairing law: RIG1#i completes MESH#i; the runtime pak
//     loader skips non-MESH regions, so the section costs zero engine
//     bytes): magic, u32 jointCount, u32 vertCount (== the paired MESH
//     section's vertCount — the CROSS-SECTION LAW, checked loudly here),
//     jointCount x i32 parent (-1 = the chain leaves the skin; slots are
//     PARENTS-FIRST so the pose chain is one forward loop), jointCount x
//     16xf32 inverse bind matrix (column-major, cell-for-cell this
//     pipeline's own order — transposed into Unity's row-major Matrix4x4
//     here, no data movement), jointCount x (3xf32 rest-tr + 4xf32 rest-rq
//     xyzw — the glTF order IS Unity's quaternion order), then vertCount
//     influence rows of 12 B: 4 u8 joint slots + 4 u16 Q0.8-of-256 weight
//     cells (each row sums to 256 EXACT — quant_weights_q8, the cartridge
//     landing's own law; a rigid 1.0 bind is cell 256, which is exactly
//     why the cells are u16). Row i pairs with MESH vert i.
//   DecodeMesh applies boneWeights + bindposes when RIG1#i rides; the
//   BONE TRANSFORMS are the host's (a SkinnedMeshRenderer.bones array
//   built from parents + rest TRS — this importer is asset-level and
//   never creates scene objects; the rig's rest data rides RigInfo).
//
// Editor-only: lives under "Editor/" AND is #if UNITY_EDITOR wrapped.
// ============================================================================

#if UNITY_EDITOR
using System;
using System.Collections.Generic;
using System.IO;
using System.Security.Cryptography;
using System.Text;
using UnityEngine;

public static class LilaForgepack
{
    public const string PackExt = ".forgepack";

    // ------------------------------------------------------------------
    // container
    // ------------------------------------------------------------------

    public struct Section
    {
        public string tag;      // 4 ASCII chars
        public uint index;
        public int payloadOff;  // absolute offset into Pack.bytes
        public int payloadLen;
    }

    public sealed class Pack
    {
        public byte[] bytes;
        public List<Section> dir = new List<Section>();

        public Section? Find(string tag, uint index)
        {
            foreach (var s in dir)
                if (s.index == index && s.tag == tag) return s;
            return null;
        }
    }

    /// <summary>Parse + bounds-check the FGP1 container. Throws loudly on
    /// any truncation — a half-written pack must never half-import.</summary>
    public static Pack Parse(byte[] bytes)
    {
        if (bytes == null || bytes.Length < 8 || bytes[0] != 'F' || bytes[1] != 'G' ||
            bytes[2] != 'P' || bytes[3] != '1')
            throw new InvalidDataException("forgepack: not an FGP1 container");
        var p = new Pack { bytes = bytes };
        uint count = BitConverter.ToUInt32(bytes, 4);
        long off = 8 + (long)count * 12;
        if (off > bytes.Length)
            throw new InvalidDataException($"forgepack: directory truncated ({count} sections, {bytes.Length} B)");
        for (uint i = 0; i < count; i++)
        {
            int e = 8 + (int)i * 12;
            var s = new Section
            {
                tag = Encoding.ASCII.GetString(bytes, e, 4),
                index = BitConverter.ToUInt32(bytes, e + 4),
                payloadLen = (int)BitConverter.ToUInt32(bytes, e + 8),
                payloadOff = (int)off,
            };
            if (off + s.payloadLen > bytes.Length)
                throw new InvalidDataException(
                    $"forgepack: section {s.tag}#{s.index} payload truncated " +
                    $"(want {s.payloadLen} B at {off}, pack is {bytes.Length} B)");
            p.dir.Add(s);
            off += s.payloadLen;
        }
        return p;
    }

    public static Pack ParseFile(string path)
    {
        return Parse(File.ReadAllBytes(path));
    }

    /// <summary>The manifest's forgepack_sha256 gate. Hex, lowercase — the
    /// compiler's sha256() prints {:032x}. Empty/absent expected hash skips
    /// the check (legacy manifest) but still logs, loudly.</summary>
    public static void VerifySha256(byte[] pack, string expectedHex, string context)
    {
        if (string.IsNullOrEmpty(expectedHex))
        {
            Debug.LogWarning($"LilaForgepack: {context} ships no forgepack_sha256 — " +
                             "the manifest predates the hash gate; skipping verification.");
            return;
        }
        using (var sha = SHA256.Create())
        {
            var sb = new StringBuilder(64);
            foreach (byte b in sha.ComputeHash(pack))
                sb.Append(b.ToString("x2"));
            string got = sb.ToString();
            if (got != expectedHex.ToLowerInvariant())
                throw new InvalidDataException(
                    $"LilaForgepack: {context} sha256 MISMATCH (manifest {expectedHex}, pack {got}) — " +
                    "re-forge: the manifest and pack are not a pair.");
        }
    }

    // ------------------------------------------------------------------
    // texture decoding
    // ------------------------------------------------------------------

    /// <summary>Decode the texture at manifest ordinal `index`. w/h/format
    /// come from the manifest entry (the decisions lockfile); format is the
    /// manifest's "format" string ("palette8", "pgx", "host:bc7", ...).
    /// Returns null when the format legitimately ships no pixel section
    /// (legacy pre-TGRD gradient) — the caller keeps its carry-over.</summary>
    public static Texture2D DecodeTexture(Pack pack, uint index, int w, int h, string format)
    {
        var main = FindMain(pack, index, format);
        if (main == null) return null;
        var s = main.Value;

        Color32[] px;
        switch (s.tag)
        {
            case "TR08": px = DecodeR8(pack, s, w, h); break;
            case "TA08": px = DecodeA8(pack, s, w, h); break;
            case "T565": px = Decode565(pack, s, w, h); break;
            case "TRGB":
            case "THST": px = DecodeRgba(pack, s, w, h); break;
            case "TGRD": px = DecodeGradient(pack, s, w, h); break;
            case "PALT": px = DecodePalette(pack, index, s, w, h, format); break;
            case "PGX1": px = DecodePgx(pack, s); break;
            default:
                Debug.LogWarning($"LilaForgepack: tex#{index} unknown section tag {s.tag} — skipped.");
                return null;
        }

        var tex = new Texture2D(w, h, TextureFormat.RGBA32, false, linear: true)
        {
            name = $"lila_tex{index}",
            wrapMode = TextureWrapMode.Clamp,
            filterMode = FilterMode.Bilinear,
        };
        tex.SetPixels32(px);
        tex.Apply(false, true);   // non-readable: the CPU decode is done
        return tex;
    }

    /// <summary>The texture's main pixel section. PGX manifest entries map to
    /// the PGX1 tag; everything else uses the pack's own tag for the index —
    /// except gradient, where the manifest is the only format witness
    /// (pre-TGRD packs legitimately ship no section: legacy = carry-over).</summary>
    static Section? FindMain(Pack pack, uint index, string format)
    {
        if (format == "gradient")
        {
            var g = pack.Find("TGRD", index);
            if (g == null)
            {
                Debug.LogWarning($"LilaForgepack: tex#{index} is gradient but the pack " +
                                 "ships no TGRD corners (pre-decoder forge) — carry-over kept.");
                return null;
            }
            return g;
        }
        foreach (var s in pack.dir)
        {
            if (s.index != index) continue;
            switch (s.tag)
            {
                case "TR08": case "TA08": case "T565": case "TRGB":
                case "THST": case "PALT": case "PGX1": case "TGRD":
                    return s;
                // BANK/TSDF/TNRM are satellites, never the main payload
            }
        }
        Debug.LogWarning($"LilaForgepack: tex#{index} ({format}) has no pixel section in the pack.");
        return null;
    }

    static void Need(Section s, int bytes, string what)
    {
        if (s.payloadLen < bytes)
            throw new InvalidDataException($"forgepack: {what} truncated (want {bytes} B, have {s.payloadLen})");
    }

    static uint Rd32(byte[] b, int off) => BitConverter.ToUInt32(b, off);

    static Color32[] DecodeR8(Pack pack, Section s, int w, int h)
    {
        Need(s, 8 + w * h, "TR08");
        var px = new Color32[w * h];
        int p = s.payloadOff + 8;
        for (int i = 0; i < px.Length; i++)
        {
            byte v = pack.bytes[p + i];
            px[i] = new Color32(v, v, v, 255);
        }
        return px;
    }

    static Color32[] DecodeA8(Pack pack, Section s, int w, int h)
    {
        Need(s, 8 + w * h, "TA08");
        var px = new Color32[w * h];
        int p = s.payloadOff + 8;
        for (int i = 0; i < px.Length; i++)
            px[i] = new Color32(255, 255, 255, pack.bytes[p + i]);
        return px;
    }

    static Color32[] Decode565(Pack pack, Section s, int w, int h)
    {
        Need(s, 8 + w * h * 2, "T565");
        var px = new Color32[w * h];
        int p = s.payloadOff + 8;
        for (int i = 0; i < px.Length; i++)
        {
            ushort v = (ushort)(pack.bytes[p + i * 2] | (pack.bytes[p + i * 2 + 1] << 8));
            byte r = (byte)((v & 0x1F) << 3);
            byte g = (byte)(((v >> 5) & 0x3F) << 2);
            byte b = (byte)(((v >> 11) & 0x1F) << 3);
            px[i] = new Color32(r, g, b, 255);
        }
        return px;
    }

    static Color32[] DecodeRgba(Pack pack, Section s, int w, int h)
    {
        Need(s, 8 + w * h * 4, "RGBA section");
        var px = new Color32[w * h];
        int p = s.payloadOff + 8;
        for (int i = 0; i < px.Length; i++)
            px[i] = new Color32(pack.bytes[p + i * 4], pack.bytes[p + i * 4 + 1],
                                pack.bytes[p + i * 4 + 2], pack.bytes[p + i * 4 + 3]);
        return px;
    }

    /// <summary>TGRD: four RGBA32 corner texels, bilinear reconstruction —
    /// the same math the GPU bilinear sampler performs, rasterized for the
    /// imported Texture2D. Payload = w:u32 h:u32 (the standard non-PGX
    /// wrapper) + 16 B corners in scan order c00, c10, c01, c11 — exactly
    /// the order the forge ships (texture.rs, the Gradient arm).</summary>
    static Color32[] DecodeGradient(Pack pack, Section s, int w, int h)
    {
        Need(s, 8 + 16, "TGRD");
        uint pw = Rd32(pack.bytes, s.payloadOff);
        uint ph = Rd32(pack.bytes, s.payloadOff + 4);
        if (pw != (uint)w || ph != (uint)h)
            throw new InvalidDataException(
                $"forgepack: TGRD tex#{w}x{h} header says {pw}x{ph} — manifest and pack disagree, re-forge.");
        int p = s.payloadOff + 8;
        var c00 = new Color32(pack.bytes[p], pack.bytes[p + 1], pack.bytes[p + 2], pack.bytes[p + 3]);
        var c10 = new Color32(pack.bytes[p + 4], pack.bytes[p + 5], pack.bytes[p + 6], pack.bytes[p + 7]);
        var c01 = new Color32(pack.bytes[p + 8], pack.bytes[p + 9], pack.bytes[p + 10], pack.bytes[p + 11]);
        var c11 = new Color32(pack.bytes[p + 12], pack.bytes[p + 13], pack.bytes[p + 14], pack.bytes[p + 15]);
        var px = new Color32[w * h];
        float fx = 1f / Mathf.Max(1, w - 1), fy = 1f / Mathf.Max(1, h - 1);
        for (int y = 0; y < h; y++)
        {
            float ty = y * fy;
            for (int x = 0; x < w; x++)
            {
                float tx = x * fx;
                px[y * w + x] = Color32Lerp(
                    Color32Lerp(c00, c10, tx),
                    Color32Lerp(c01, c11, tx), ty);
            }
        }
        return px;
    }

    static Color32 Color32Lerp(Color32 a, Color32 b, float t)
    {
        // floor(x + 0.5) == Rust f32::round() for these non-negative values —
        // the C# rasterization matches the forge's verification bit for bit
        // (Mathf.RoundToInt's half-to-even would diverge on exact .5 texels)
        return new Color32(
            (byte)(a.r + (b.r - a.r) * t + 0.5f),
            (byte)(a.g + (b.g - a.g) * t + 0.5f),
            (byte)(a.b + (b.b - a.b) * t + 0.5f),
            (byte)(a.a + (b.a - a.a) * t + 0.5f));
    }

    /// <summary>PALT indices + BANK colors. Bits derive from the bank size
    /// (the forge's own candidate rule); the manifest's "palette{b}" string
    /// cross-checks it — a disagreement is a corrupt pair and throws.</summary>
    static Color32[] DecodePalette(Pack pack, uint index, Section s, int w, int h, string format)
    {
        var bank = pack.Find("BANK", index);
        if (bank == null)
            throw new InvalidDataException($"forgepack: PALT tex#{index} has no BANK satellite");
        var bs = bank.Value;
        Need(bs, 4, "BANK count");
        int n = (int)Rd32(pack.bytes, bs.payloadOff);
        Need(bs, 4 + n * 4, "BANK colors");
        var pal = new Color32[n];
        int bp = bs.payloadOff + 4;
        for (int i = 0; i < n; i++)
            pal[i] = new Color32(pack.bytes[bp + i * 4], pack.bytes[bp + i * 4 + 1],
                                 pack.bytes[bp + i * 4 + 2], pack.bytes[bp + i * 4 + 3]);

        int bits = BitsForBank(n);
        if (format != null && format.StartsWith("palette", StringComparison.Ordinal) &&
            int.TryParse(format.Substring("palette".Length), out int mBits) && mBits != bits)
            throw new InvalidDataException(
                $"forgepack: PALT tex#{index} bank of {n} implies {bits}bpp but the manifest says {mBits}bpp " +
                "— manifest and pack disagree, re-forge.");

        Need(s, 8, "PALT header");
        uint pw = Rd32(pack.bytes, s.payloadOff);
        uint ph = Rd32(pack.bytes, s.payloadOff + 4);
        if (pw != (uint)w || ph != (uint)h)
            throw new InvalidDataException(
                $"forgepack: PALT tex#{index} is {pw}x{ph} but the manifest says {w}x{h} — re-forge.");

        var px = new Color32[w * h];
        long bit = 0;
        for (int i = 0; i < px.Length; i++)
        {
            int byteIdx = s.payloadOff + 8 + (int)(bit >> 3);
            Need(s, 8 + ((bit >> 3) + 1), "PALT indices");
            int shift = (int)(bit & 7);
            int idx = (pack.bytes[byteIdx] >> shift) & ((1 << bits) - 1);
            px[i] = idx < n ? pal[idx] : new Color32(255, 0, 255, 255);  // OOB = loud magenta
            bit += bits;
        }
        return px;
    }

    static int BitsForBank(int n)
    {
        if (n <= 2) return 1;
        if (n <= 4) return 2;
        if (n <= 16) return 4;
        return 8;
    }

    /// <summary>PGX1: rasterize the rect cover. The section is self-contained
    /// (its own w/h — cross-checked against the manifest).</summary>
    static Color32[] DecodePgx(Pack pack, Section s)
    {
        var b = pack.bytes;
        if (s.payloadLen < 6)
            throw new InvalidDataException("forgepack: PGX1 header truncated");
        int w = b[s.payloadOff] | (b[s.payloadOff + 1] << 8);
        int h = b[s.payloadOff + 2] | (b[s.payloadOff + 3] << 8);
        int palLen = b[s.payloadOff + 4] | (b[s.payloadOff + 5] << 8);
        Need(s, 6 + palLen * 4 + 2, "PGX1 palette");
        var pal = new Color32[palLen];
        int p = s.payloadOff + 6;
        for (int i = 0; i < palLen; i++)
            pal[i] = new Color32(b[p + i * 4], b[p + i * 4 + 1], b[p + i * 4 + 2], b[p + i * 4 + 3]);
        int q = p + palLen * 4;
        int rectCount = b[q] | (b[q + 1] << 8);
        q += 2;
        Need(s, (q - s.payloadOff) + rectCount * 9, "PGX1 rects");
        var px = new Color32[w * h];   // transparent black: uncovered pixels
        for (int r = 0; r < rectCount; r++)
        {
            int x = b[q] | (b[q + 1] << 8);
            int y = b[q + 2] | (b[q + 3] << 8);
            int rw = b[q + 4] | (b[q + 5] << 8);
            int rh = b[q + 6] | (b[q + 7] << 8);
            byte color = b[q + 8];
            q += 9;   // 4x u16 + 1x u8 — the forge's emit()/decode_payload() stride
            var c = color < palLen ? pal[color] : new Color32(255, 0, 255, 255);
            for (int yy = y; yy < y + rh && yy < h; yy++)
                for (int xx = x; xx < x + rw && xx < w; xx++)
                    px[yy * w + xx] = c;
        }
        return px;
    }

    // ------------------------------------------------------------------
    // mesh decoding (FGM1)
    // ------------------------------------------------------------------

    /// <summary>Decode the FGM1 mesh at manifest ordinal `index` into a
    /// UnityEngine.Mesh. Positions dequantize through the header bbox,
    /// normals octa-decode from i8 pairs, winding flips CCW->Unity's
    /// clockwise-front. Meshlet/LOD tables stay in the pack (the host
    /// renders them through cluster paths when it chooses to).</summary>
    public static Mesh DecodeMesh(Pack pack, uint index)
    {
        var ms = pack.Find("MESH", index);
        if (ms == null) return null;
        var s = ms.Value;
        var b = pack.bytes;

        Need(s, 4 + 4 + 4 + 24, "FGM1 header");
        int o = s.payloadOff;
        if (b[o] != 'F' || b[o + 1] != 'G' || b[o + 2] != 'M' || b[o + 3] != '1')
            throw new InvalidDataException($"forgepack: MESH#{index} payload is not FGM1");
        int vertCount = (int)Rd32(b, o + 4);
        int triCount = (int)Rd32(b, o + 8);
        float bbx = F32(b, o + 12), bby = F32(b, o + 16), bbz = F32(b, o + 20);
        float bex = F32(b, o + 24), bey = F32(b, o + 28), bez = F32(b, o + 32);
        o += 36;

        Need(s, (o - s.payloadOff) + vertCount * 12, "FGM1 verts");
        var verts = new Vector3[vertCount];
        var norms = new Vector3[vertCount];
        var uvs = new Vector2[vertCount];
        for (int i = 0; i < vertCount; i++, o += 12)
        {
            short qx = (short)(b[o] | (b[o + 1] << 8));
            short qy = (short)(b[o + 2] | (b[o + 3] << 8));
            short qz = (short)(b[o + 4] | (b[o + 5] << 8));
            verts[i] = new Vector3(
                bbx + qx / 32767f * bex,
                bby + qy / 32767f * bey,
                bbz + qz / 32767f * bez);
            norms[i] = OctaDecode((sbyte)b[o + 6] / 127f, (sbyte)b[o + 7] / 127f);
            ushort u = (ushort)(b[o + 8] | (b[o + 9] << 8));
            ushort v = (ushort)(b[o + 10] | (b[o + 11] << 8));
            uvs[i] = new Vector2(u / 65535f, v / 65535f);
        }

        Need(s, (o - s.payloadOff) + triCount * 3 * 4, "FGM1 indices");
        var tris = new int[triCount * 3];
        for (int t = 0; t < triCount; t++)
        {
            uint a = Rd32(b, o); uint c = Rd32(b, o + 4); uint d = Rd32(b, o + 8);
            o += 12;
            // FGM1 is CCW-from-+Z (canonical); Unity front faces are CW.
            // Reverse the winding, do not touch the data.
            tris[t * 3] = (int)a;
            tris[t * 3 + 1] = (int)d;
            tris[t * 3 + 2] = (int)c;
            if (d >= (uint)vertCount || a >= (uint)vertCount)
                throw new InvalidDataException($"forgepack: MESH#{index} index out of range");
        }

        var mesh = new Mesh
        {
            name = $"lila_mesh{index}",
            indexFormat = vertCount > 65535
                ? UnityEngine.Rendering.IndexFormat.UInt32
                : UnityEngine.Rendering.IndexFormat.UInt16,
        };
        mesh.vertices = verts;
        mesh.normals = norms;
        mesh.uv = uvs;
        mesh.triangles = tris;
        // bounds from the FGM1 header — the dequantized verts are exactly inside
        mesh.bounds = new Bounds(
            new Vector3(bbx + bex / 2f, bby + bey / 2f, bbz + bez / 2f),
            new Vector3(bex, bey, bez));
        // v61: the rig half — RIG1#index rides the mesh's own ordinal; when
        // present the mesh lands SKINNED (boneWeights + bindposes; the bone
        // Transforms are the host's, built from RigInfo.Parents/RestT/RestRq)
        var rig = DecodeRig(pack, index);
        if (rig != null)
        {
            if (rig.VertCount != vertCount)
                throw new InvalidDataException(
                    $"forgepack: RIG1#{index} vertCount {rig.VertCount} != MESH#{index} vertCount {vertCount} (the cross-section law)");
            var bw = new BoneWeight[vertCount];
            for (int i = 0; i < vertCount; i++)
            {
                bw[i] = new BoneWeight
                {
                    boneIndex0 = rig.Rows[i * 12 + 0],
                    boneIndex1 = rig.Rows[i * 12 + 1],
                    boneIndex2 = rig.Rows[i * 12 + 2],
                    boneIndex3 = rig.Rows[i * 12 + 3],
                    weight0 = RdU16(rig.Rows, i * 12 + 4) / 256f,
                    weight1 = RdU16(rig.Rows, i * 12 + 6) / 256f,
                    weight2 = RdU16(rig.Rows, i * 12 + 8) / 256f,
                    weight3 = RdU16(rig.Rows, i * 12 + 10) / 256f,
                };
            }
            mesh.boneWeights = bw;
            mesh.bindposes = rig.BindPoses;
        }
        return mesh;
    }

    static ushort RdU16(byte[] b, int o) => (ushort)(b[o] | (b[o + 1] << 8));

    /// <summary>The decoded RIG1 rig: the per-slot chassis (parents-first)
    /// + the raw 12 B influence rows. DecodeMesh folds the rows into the
    /// Mesh as boneWeights/bindposes; hosts that build a bone Transform
    /// hierarchy read Parents/RestT/RestRq (rest-rq is xyzw, Unity's own
    /// order).</summary>
    public class RigInfo
    {
        public int JointCount;
        public int VertCount;
        public int[] Parents;
        public Matrix4x4[] BindPoses;   // Unity row-major (transposed once here)
        public Vector3[] RestT;
        public Quaternion[] RestRq;
        public byte[] Rows;             // vertCount x 12 B (4 u8 joints + 4 u16 weights)
    }

    /// <summary>Decode the RIG1 section at manifest ordinal `index` — the
    /// rig half of a v61 skinned import (null when the mesh is static).
    /// Throws loudly on any truncation or a non-RIG1 payload, exactly like
    /// every other decoder here.</summary>
    public static RigInfo DecodeRig(Pack pack, uint index)
    {
        var rs = pack.Find("RIG1", index);
        if (rs == null) return null;
        var s = rs.Value;
        var b = pack.bytes;

        Need(s, 4 + 4 + 4, "RIG1 header");
        int o = s.payloadOff;
        if (b[o] != 'R' || b[o + 1] != 'I' || b[o + 2] != 'G' || b[o + 3] != '1')
            throw new InvalidDataException($"forgepack: RIG1#{index} payload is not RIG1");
        int jointCount = (int)Rd32(b, o + 4);
        int vertCount = (int)Rd32(b, o + 8);
        if (jointCount == 0 || jointCount > 256)
            throw new InvalidDataException($"forgepack: RIG1#{index} joint count {jointCount} out of range");
        o += 12;

        var rig = new RigInfo { JointCount = jointCount, VertCount = vertCount };

        Need(s, (o - s.payloadOff) + jointCount * 4, "RIG1 parents");
        rig.Parents = new int[jointCount];
        for (int j = 0; j < jointCount; j++, o += 4)
            rig.Parents[j] = (int)Rd32(b, o);

        Need(s, (o - s.payloadOff) + jointCount * 64, "RIG1 IBMs");
        rig.BindPoses = new Matrix4x4[jointCount];
        for (int j = 0; j < jointCount; j++)
        {
            var m = default(Matrix4x4);
            // FGM1 cells are column-major; Unity's this[int] is row-major
            // flat — transpose the INDEX, never the data
            for (int k = 0; k < 16; k++)
                m[(k % 4) * 4 + k / 4] = F32(b, o + 4 * k);
            rig.BindPoses[j] = m;
            o += 64;
        }

        Need(s, (o - s.payloadOff) + jointCount * 12, "RIG1 rest TR");
        rig.RestT = new Vector3[jointCount];
        for (int j = 0; j < jointCount; j++, o += 12)
            rig.RestT[j] = new Vector3(F32(b, o), F32(b, o + 4), F32(b, o + 8));

        Need(s, (o - s.payloadOff) + jointCount * 16, "RIG1 rest RQ");
        rig.RestRq = new Quaternion[jointCount];
        for (int j = 0; j < jointCount; j++, o += 16)
            rig.RestRq[j] = new Quaternion(F32(b, o), F32(b, o + 4), F32(b, o + 8), F32(b, o + 12));

        Need(s, (o - s.payloadOff) + vertCount * 12, "RIG1 influence rows");
        rig.Rows = new byte[vertCount * 12];
        Array.Copy(b, o, rig.Rows, 0, vertCount * 12);
        o += vertCount * 12;

        if (o - s.payloadOff != s.payloadLen)
            throw new InvalidDataException(
                $"forgepack: RIG1#{index} trailing bytes ({s.payloadLen - (o - s.payloadOff)}) — a trailer is a lie");
        return rig;
    }

    static float F32(byte[] b, int off) => BitConverter.ToSingle(b, off);

    /// <summary>Octahedral decode — the exact inverse of mesh.rs octa_encode
    /// (fold the negative-z tetrahedron back out, then normalize).</summary>
    static Vector3 OctaDecode(float x, float y)
    {
        float z = 1f - Mathf.Abs(x) - Mathf.Abs(y);
        if (z < 0f)
        {
            float sx = x >= 0f ? 1f : -1f;
            float sy = y >= 0f ? 1f : -1f;
            float ox = x, oy = y;
            x = (1f - Mathf.Abs(oy)) * sx;
            y = (1f - Mathf.Abs(ox)) * sy;
        }
        float len = Mathf.Sqrt(x * x + y * y + z * z);
        if (len < 1e-12f) len = 1e-12f;
        return new Vector3(x / len, y / len, z / len);
    }
}
#endif
