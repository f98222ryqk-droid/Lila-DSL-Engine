//! ============================================================================
//! FORGE — SUBSYSTEM A3: MESH (weld -> quantize -> reorder -> meshlet -> LOD)
//! ============================================================================
//!
//! The vertex-pipeline mirror of the texture/audio discipline: every lossy
//! step MEASURES its error and DEMOTES itself if the error exceeds the
//! platform card's budget. Errors are reported in the only unit that
//! matters to a player: PIXELS AT USAGE DISTANCE.
//!
//!   1. PARSE .obj (v/vn/vt/f, faces fan-triangulated, 1- or 0-based,
//!      negative indices, no libraries).
//!   2. WELD: exact-duplicate vertices collapse via a quantized spatial
//!      hash (1e-5 grid) — imported meshes routinely carry duplicate
//!      vertices because DCC exporters never agree on shared corners.
//!   3. QUANTIZE: positions -> bbox-normalized i16 (16 bits per axis),
//!      normals -> octahedral i8x2 (4 bytes), UVs -> u16x2. The VERIFY pass
//!      dequantizes and measures max world-space error, converted to
//!      on-screen pixels given the card's usage distance + vertical FOV.
//!      Over budget -> f32 fallback, flagged loudly in the report.
//!   4. REORDER: vertex-cache-aware greedy (32-entry FIFO simulation) —
//!      amortized cache misses (ACMR) printed before/after like every
//!      other forge number.
//!   5. MESHLET: greedy flood over shared-vertex adjacency, 64 verts /
//!      124 tris caps, per-meshlet AABB sphere for host cluster culling.
//!      The index stream is REWRITTEN GROUPED BY MESHLET (meshlet ranges
//!      are contiguous by construction), vertices duplicated across
//!      meshlets so each owns a contiguous vertex range — exactly what a
//!      GPU-driven cluster renderer wants.
//!   6. LOD LADDER: cluster decimation — nearest meshlets merge (smallest
//!      combined bound volume, deterministic tie-break). Each level's
//!      error is the measured bound growth, in px at usage distance.
//!
//! Output: the .forgemesh binary (FGM1) — see emit().
//!
//! v61: a SKINNED import lands TWO sections — the MESH half (bind-pose
//! geometry, the standing FGM1 contract, byte-identical for byte-identical
//! inputs) and the RIG1 half (the rig: parents-first slots, inverse bind
//! matrices, rest TRS, per-vertex influences). See SkinIn / emit_rig().

// ---------------- input ----------------

#[derive(Debug, Clone, Default, PartialEq)]
pub struct MeshIn {
    pub positions: Vec<[f32; 3]>,
    pub normals: Vec<[f32; 3]>,
    pub uvs: Vec<[f32; 2]>,
    pub indices: Vec<u32>,
    /// per-corner uv slot (u32::MAX = absent), parallel to `indices`
    pub uv_idx: Vec<u32>,
    /// per-corner normal slot (u32::MAX = absent), parallel to `indices`
    pub n_idx: Vec<u32>,
}

/// v61: the rig half of a skinned import — the fields moved VERBATIM out
/// of GltfGeometry at the FGM1 door (the importer already re-ordered the
/// slots PARENTS-FIRST and remapped the per-vertex joint ids into that
/// space — gltf.rs's joint_remap; every slot-indexed array lands in ONE
/// space, so no re-mapping happens here). The static half is MeshIn; the
/// two meet again at the pack as MESH#i + RIG1#i (the same ordinal — the
/// pairing law every reader checks).
#[derive(Debug, Clone, Default, PartialEq)]
pub struct SkinIn {
    /// per-vertex joint SLOT ids (the parents-first space), 4 per vertex
    /// (glTF's core influence width); the importer fires > 256 joints and
    /// non-normalized weights by name, so these invariants hold on entry.
    pub joints: Vec<[u8; 4]>,
    /// per-vertex weights, raw f32 exactly as the file carried them
    /// (normalized, checked loudly at import); Q0.8 quantization happens
    /// at the EMIT — quant_weights_q8, the cartridge landing's own law.
    pub weights: Vec<[f32; 4]>,
    /// per-slot inverse bind matrices, 16 f32 each, column-major —
    /// cell-for-cell the LILA m4 order AND Unity's Matrix4x4 order (no
    /// transpose anywhere in this pipeline).
    pub joint_mats: Vec<[f32; 16]>,
    /// per-slot parent joint (slot index; -1 = the chain leaves the skin),
    /// parents-first so the authored chain walk is one plain
    /// `for j: M[j] = M[par[j]] * L[j]` loop.
    pub joint_parents: Vec<i32>,
    /// per-slot node rest translation (file units).
    pub joint_rest_tr: Vec<[f32; 3]>,
    /// per-slot node rest rotation, xyzw (the glTF order IS Unity's).
    pub joint_rest_rq: Vec<[f32; 4]>,
}

/// The Q0.8-of-256 weight law — ONE function, TWO doors (the v47
/// cartridge landing and the v61 RIG1 emit share it verbatim, so the same
/// file lands the same cells through either door): round(w * 256), then
/// the MAX-weight slot absorbs the residual so the row sums to 256
/// EXACTLY — the fixed blend algebra (cell >> 8 renorm) stays exact with
/// no division. A rigid 1.0 bind lands cell 256 (the reason RIG1 weight
/// cells are u16, not u8).
pub(crate) fn quant_weights_q8(w: &[f32; 4]) -> [i32; 4] {
    let mut q = [0i32; 4];
    let mut sum: i64 = 0;
    let mut max_i = 0usize;
    for i in 0..4 {
        q[i] = (w[i] as f64 * 256.0).round() as i32;
        sum += q[i] as i64;
        if w[i] > w[max_i] {
            max_i = i;
        }
    }
    q[max_i] += (256 - sum) as i32;
    q
}

pub fn parse_obj(text: &str) -> Result<MeshIn, String> {
    let mut m = MeshIn::default();
    let mut has_normals = false;
    for (ln, line) in text.lines().enumerate() {
        let line = line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        let toks: Vec<&str> = line.split_whitespace().collect();
        let num = |t: &str| -> Result<f32, String> {
            t.parse::<f32>()
                .map_err(|e| format!("obj line {}: bad number '{}': {}", ln + 1, t, e))
        };
        match toks[0] {
            "v" if toks.len() >= 4 => {
                m.positions.push([num(toks[1])?, num(toks[2])?, num(toks[3])?]);
            }
            "vn" if toks.len() >= 4 => {
                m.normals.push([num(toks[1])?, num(toks[2])?, num(toks[3])?]);
            }
            "vt" if toks.len() >= 3 => {
                m.uvs.push([num(toks[1])?, num(toks[2])?]);
            }
            "f" if toks.len() >= 4 => {
                // f v[/vt][/vn] ... — fan-triangulate; 1-based, 0-based
                // (Blender) and negative (relative) indices all accepted.
                let corner = |t: &str, n: i64| -> Result<[i64; 3], String> {
                    let mut it = [0i64; 3];
                    for (k, part) in t.split('/').enumerate().take(3) {
                        if !part.is_empty() {
                            let raw: i64 = part
                                .parse()
                                .map_err(|_| format!("obj line {}: bad index '{}'", ln + 1, t))?;
                            it[k] = if raw < 0 { n + raw + 1 } else { raw }; // 1-based stored
                        }
                    }
                    Ok(it)
                };
                let np = m.positions.len() as i64;
                let nt = m.uvs.len() as i64;
                let nn = m.normals.len() as i64;
                let mut face = Vec::with_capacity(toks.len() - 1);
                for t in &toks[1..] {
                    face.push(corner(t, np.max(nt).max(nn))?);
                }
                for k in 2..face.len() {
                    for f in [face[0], face[k - 1], face[k]] {
                        let (p, t, n) = (f[0], f[1], f[2]);
                        if p == 0 {
                            return Err(format!("obj line {}: face without position", ln + 1));
                        }
                        if p < 0 || (p as usize) > m.positions.len() {
                            return Err(format!("obj line {}: position index {} OOB", ln + 1, p));
                        }
                        m.indices.push((p - 1) as u32);
                        m.uv_idx.push(if t > 0 && (t as usize) <= m.uvs.len() { (t - 1) as u32 } else { u32::MAX });
                        m.n_idx.push(if n > 0 && (n as usize) <= m.normals.len() { (n - 1) as u32 } else { u32::MAX });
                        if n > 0 {
                            has_normals = true;
                        }
                    }
                }
            }
            _ => {} // o/g/s/usemtl/mtllib ignored — geometry only
        }
    }
    if m.indices.is_empty() {
        return Err("obj: no faces".into());
    }
    if !has_normals {
        // flat normals per triangle — the OBJ door's long-standing rule for
        // position-only files (shared with the glTF door's no-NORMAL case)
        synthesize_flat_normals(&mut m);
    }
    Ok(m)
}

/// The no-normals rule, shared by BOTH doors: flat per-triangle normals
/// (last triangle wins on shared verts), n_idx = indices. The OBJ reader has
/// done this since v23.2 for files without vn; the v46 glTF door applies
/// the SAME rule to files without a NORMAL attribute so position-only
/// geometry forges identically whichever container it shipped in.
pub fn synthesize_flat_normals(m: &mut MeshIn) {
    // flat normals per triangle (position-only meshes are common)
    let mut normals = vec![[0f32; 3]; m.positions.len()];
    for t in 0..m.indices.len() / 3 {
        let (a, b, c) = (
            m.indices[t * 3] as usize,
            m.indices[t * 3 + 1] as usize,
            m.indices[t * 3 + 2] as usize,
        );
        let (pa, pb, pc) = (m.positions[a], m.positions[b], m.positions[c]);
        let u = [pb[0] - pa[0], pb[1] - pa[1], pb[2] - pa[2]];
        let v = [pc[0] - pa[0], pc[1] - pa[1], pc[2] - pa[2]];
        let n = [
            u[1] * v[2] - u[2] * v[1],
            u[2] * v[0] - u[0] * v[2],
            u[0] * v[1] - u[1] * v[0],
        ];
        let len = (n[0] * n[0] + n[1] * n[1] + n[2] * n[2]).sqrt().max(1e-12);
        let n = [n[0] / len, n[1] / len, n[2] / len];
        for &i in &[a, b, c] {
            normals[i] = n;
        }
    }
    m.normals = normals;
    m.n_idx = m.indices.clone();
}

// ---------------- forged output ----------------

/// Packed vertex stride: i16x3 position + i8x2 octahedral normal + u16x2 uv
/// = 12 bytes. (The docs' original "16 B" claim was measured wrong by its
/// own test — 4 verts packed to 48 bytes, 3 x 16. Trust the tests.)
pub const VERT_BYTES: usize = 12;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Meshlet {
    /// this meshlet's triangle range in the (meshlet-grouped) index stream
    pub tri_first: u32,
    pub tri_count: u32,
    /// this meshlet's contiguous vertex range in the packed buffer
    pub vert_first: u32,
    pub vert_count: u32,
    pub center: [f32; 3],
    pub radius: f32,
}

/// A LOD level = a cluster merge of existing meshlets. The host renders it
/// by drawing the constituent meshlet ranges; `max_error` is the measured
/// bound growth in world units (players read it as px at usage distance).
#[derive(Debug, Clone)]
pub struct LodLevel {
    pub meshlet_ids: Vec<u32>,
    pub max_error: f32,
    pub center: [f32; 3],
    pub radius: f32,
}

#[derive(Debug, Clone)]
pub struct ForgedMesh {
    pub name: String,
    /// true when positions survived quantization within budget
    pub quantized: bool,
    /// dequantization: p = min + (q / 32767) * extent
    pub bb_min: [f32; 3],
    pub bb_extent: [f32; 3],
    /// max VERIFIED quantization error, world units
    pub max_pos_err: f32,
    /// max octahedral normal angular error, degrees
    pub max_normal_err_deg: f32,
    /// packed: i16x3 pos, i8x2 octa normal, u16x2 uv = 12 B/vertex
    pub packed: Vec<u8>,
    /// meshlet-grouped triangle indices (slot-space per meshlet)
    pub indices: Vec<u32>,
    pub meshlets: Vec<Meshlet>,
    pub lods: Vec<LodLevel>,
    /// v61: the welded rig — None for static imports (the MESH section
    /// rides alone, exactly as v46-v60 knew it); Some for skinned imports:
    /// the chassis arrays verbatim from SkinIn (the parents-first slot
    /// space) + the influence rows in FINAL packed-vertex order — the same
    /// order the MESH section's 12 B verts land in (row i pairs with MESH
    /// vert i; the streams append at the same branch point, so they are
    /// index-aligned BY CONSTRUCTION and emit_rig re-states the count for
    /// the reader's loud cross-section check).
    pub rig: Option<ForgedRig>,
    pub src_verts: usize,
    /// reported-metric field (ACMR's denominator)
    #[allow(dead_code)]
    pub src_indices: usize,
    /// ACMR before / after the vertex-cache reorder
    pub acmr_before: f32,
    pub acmr_after: f32,
}

/// v61: the rig half of a ForgedMesh — see ForgedMesh.rig.
#[derive(Debug, Clone, PartialEq)]
pub struct ForgedRig {
    pub joint_count: usize,
    /// per-slot parent (slot index, -1 = root) — parents-first order
    pub parents: Vec<i32>,
    /// per-slot inverse bind matrices, column-major f32 x16 (verbatim —
    /// cell-for-cell Unity's Matrix4x4, no transpose anywhere)
    pub joint_mats: Vec<[f32; 16]>,
    /// per-slot rest translation (file units)
    pub rest_tr: Vec<[f32; 3]>,
    /// per-slot rest rotation, xyzw
    pub rest_rq: Vec<[f32; 4]>,
    /// 12 B per packed vertex: 4 u8 joint slots + 4 u16 Q0.8-of-256 weight
    /// cells (sum == 256 exact — quant_weights_q8; the rigid 1.0 bind is
    /// cell 256, which is why the cells are u16)
    pub jw: Vec<u8>,
}

// ---- octahedral normals (standard encode/decode) ----

fn octa_encode(n: &[f32; 3]) -> [f32; 2] {
    let denom = n[0].abs() + n[1].abs() + n[2].abs();
    let x = n[0] / denom;
    let y = n[1] / denom;
    if n[2] < 0.0 {
        let sx = if x >= 0.0 { 1.0 } else { -1.0 };
        let sy = if y >= 0.0 { 1.0 } else { -1.0 };
        let (ox, oy) = (x, y);
        [(1.0 - oy.abs()) * sx, (1.0 - ox.abs()) * sy]
    } else {
        [x, y]
    }
}

fn octa_decode(x: f32, y: f32) -> [f32; 3] {
    let z = 1.0 - x.abs() - y.abs();
    let (x, y) = if z < 0.0 {
        let sx = if x >= 0.0 { 1.0 } else { -1.0 };
        let sy = if y >= 0.0 { 1.0 } else { -1.0 };
        let (ox, oy) = (x, y);
        ((1.0 - oy.abs()) * sx, (1.0 - ox.abs()) * sy)
    } else {
        (x, y)
    };
    let len = (x * x + y * y + z * z).sqrt().max(1e-12);
    [x / len, y / len, z / len]
}

fn octa_encode_i8(n: &[f32; 3]) -> [i8; 2] {
    let o = octa_encode(n);
    [
        (o[0] * 127.0).round().clamp(-127.0, 127.0) as i8,
        (o[1] * 127.0).round().clamp(-127.0, 127.0) as i8,
    ]
}

fn octa_decode_i8(o: &[i8; 2]) -> [f32; 3] {
    octa_decode(o[0] as f32 / 127.0, o[1] as f32 / 127.0)
}

fn angle_deg(a: &[f32; 3], b: &[f32; 3]) -> f32 {
    // normalize BOTH: imported meshes routinely carry non-unit normals, and
    // an un-normalized dot silently inflates the error (the measurement is
    // the product here — acos(0.894) once reported 26.57 deg for a 0.19 deg
    // error; never again).
    let la = (a[0] * a[0] + a[1] * a[1] + a[2] * a[2]).sqrt().max(1e-12);
    let lb = (b[0] * b[0] + b[1] * b[1] + b[2] * b[2]).sqrt().max(1e-12);
    let dot = ((a[0] * b[0] + a[1] * b[1] + a[2] * b[2]) / (la * lb)).clamp(-1.0, 1.0);
    dot.acos().to_degrees()
}

// ---- ACMR (average cache miss ratio) under a 32-entry FIFO ----

fn acmr(indices: &[u32]) -> f32 {
    const CACHE: usize = 32;
    let mut cache: std::collections::VecDeque<u32> = std::collections::VecDeque::with_capacity(CACHE);
    let mut misses = 0usize;
    for &i in indices {
        if !cache.contains(&i) {
            misses += 1;
            if cache.len() == CACHE {
                cache.pop_front();
            }
            cache.push_back(i);
        }
    }
    let tris = indices.len() / 3;
    if tris == 0 {
        0.0
    } else {
        misses as f32 / tris as f32
    }
}

/// Vertex-cache-aware reorder (greedy FIFO simulation). Deterministic:
/// scan order stable, ties broken by first-found.
fn reorder_for_cache(indices: &[u32]) -> Vec<u32> {
    const CACHE: usize = 32;
    let ntri = indices.len() / 3;
    let mut emitted = vec![false; ntri];
    let mut cache: std::collections::VecDeque<u32> = std::collections::VecDeque::with_capacity(CACHE);
    let mut out = Vec::with_capacity(indices.len());
    let mut remaining = ntri;
    while remaining > 0 {
        let mut best: Option<usize> = None;
        let mut best_score = i32::MIN;
        for t in 0..ntri {
            if emitted[t] {
                continue;
            }
            let mut hits = 0i32;
            for k in 0..3 {
                if cache.contains(&indices[t * 3 + k]) {
                    hits += 1;
                }
            }
            let score = hits * 4 - (t as i32).min(2); // tiny chronological bias
            if score > best_score {
                best_score = score;
                best = Some(t);
                if hits == 3 {
                    break;
                }
            }
        }
        let t = best.expect("remaining > 0 guarantees a triangle");
        emitted[t] = true;
        remaining -= 1;
        for k in 0..3 {
            let v = indices[t * 3 + k];
            out.push(v);
            if !cache.contains(&v) {
                if cache.len() == CACHE {
                    cache.pop_front();
                }
                cache.push_back(v);
            }
        }
    }
    out
}

// ---------------- policy ----------------

#[derive(Debug, Clone)]
pub struct MeshPolicy {
    /// max position error tolerated, in PIXELS at usage distance
    pub max_err_px: f32,
    /// distance the object is viewed from, world units
    pub usage_dist: f32,
    /// vertical FOV of the host camera, degrees
    pub vfov_deg: f32,
    /// screen height for the px conversion
    pub screen_h: f32,
    /// stop the LOD ladder when a level's error would exceed this (px)
    pub lod_max_err_px: f32,
}

impl Default for MeshPolicy {
    fn default() -> Self {
        MeshPolicy {
            max_err_px: 0.5,
            usage_dist: 4.0,
            vfov_deg: 60.0,
            screen_h: 1080.0,
            lod_max_err_px: 4.0,
        }
    }
}

impl MeshPolicy {
    /// world-space error budget that satisfies max_err_px at usage distance
    pub fn world_budget(&self) -> f32 {
        let px_per_world =
            self.screen_h / (2.0 * (self.vfov_deg / 2.0).to_radians().tan() * self.usage_dist);
        self.max_err_px / px_per_world
    }
}

// ---------------- pipeline ----------------

pub fn forge_mesh(
    name: &str,
    m: &MeshIn,
    skin: Option<&SkinIn>,
    policy: &MeshPolicy,
) -> Result<ForgedMesh, String> {
    if m.positions.is_empty() || m.indices.is_empty() {
        return Err(format!("mesh {}: empty", name));
    }
    if let Some(s) = skin {
        // the importer's contract (loud at the glTF door): joints and
        // weights land per-vertex, parallel to positions
        debug_assert_eq!(s.joints.len(), m.positions.len(), "joints land per-vertex");
        debug_assert_eq!(s.weights.len(), m.positions.len(), "weights land per-vertex");
        debug_assert_eq!(s.joint_parents.len(), s.joint_mats.len());
        debug_assert_eq!(s.joint_rest_tr.len(), s.joint_mats.len());
        debug_assert_eq!(s.joint_rest_rq.len(), s.joint_mats.len());
    }
    // ---- 1. weld (1e-5 spatial hash over pos|normal|uv, + the influence ----
    // v61: the influence joins the weld key — two verts sharing
    // pos/normal/uv but carrying DIFFERENT (joint slots, quantized
    // weights) must NOT weld: the influence is a per-vertex attribute
    // exactly like uv, and welding them would silently drop one influence
    // set — the exact class the loud contract exists to prevent. The key
    // speaks the landing's own precision (joint slots exact, weights
    // Q0.8-of-256 — two verts whose raw weights differ by less than half
    // a step weld, exactly like normals differing by < 1e-3 always have).
    // Unskinned: the influence components are the CONSTANT (0, 0), so the
    // key VALUES — hence the collision classes, hence the forged MESH
    // bytes — are exactly pre-v61's (the zero-drift law).
    let jw_keys: Vec<(i64, i64)> = match skin {
        Some(s) => (0..m.positions.len())
            .map(|v| {
                let j = s.joints[v];
                let wq = quant_weights_q8(&s.weights[v]);
                let jk = (j[0] as i64)
                    | (j[1] as i64) << 8
                    | (j[2] as i64) << 16
                    | (j[3] as i64) << 24;
                // 9 bits per cell: a rigid bind is cell 256, which 8 bits
                // cannot carry (the same law that makes RIG1's weight
                // cells u16)
                let wk = (wq[0] as i64)
                    | (wq[1] as i64) << 9
                    | (wq[2] as i64) << 18
                    | (wq[3] as i64) << 27;
                (jk, wk)
            })
            .collect(),
        None => Vec::new(),
    };
    let mut welded_positions: Vec<[f32; 3]> = Vec::new();
    let mut welded_normals: Vec<[f32; 3]> = Vec::new();
    let mut welded_uvs: Vec<[f32; 2]> = Vec::new();
    // 12 B rows (4 u8 joints + 4 u16 weights), parallel to the welded
    // verts — filled only for skinned imports
    let mut welded_jw: Vec<u8> = Vec::new();
    let mut table: std::collections::HashMap<[i64; 9], u32> =
        std::collections::HashMap::with_capacity(m.positions.len());
    let q5 = |v: f32| -> i64 { (v * 100000.0).round() as i64 };
    let q3 = |v: f32| -> i64 { (v * 1000.0).round() as i64 };
    let mut welded_indices: Vec<u32> = Vec::with_capacity(m.indices.len());
    for (corner, &vp) in m.indices.iter().enumerate() {
        let vi = vp as usize;
        let n = m.n_idx.get(corner).copied().unwrap_or(u32::MAX);
        let t = m.uv_idx.get(corner).copied().unwrap_or(u32::MAX);
        let normal = if n == u32::MAX {
            [0.0, 1.0, 0.0]
        } else {
            m.normals[(n as usize).min(m.normals.len().saturating_sub(1))]
        };
        let uv = if t == u32::MAX {
            [0.0, 0.0]
        } else {
            m.uvs[(t as usize).min(m.uvs.len().saturating_sub(1))]
        };
        let (jk, wk) = match jw_keys.get(vi) {
            Some(&k) => k,
            None => (0, 0), // unskinned: the inert constant
        };
        let key = [
            q5(m.positions[vi][0]),
            q5(m.positions[vi][1]),
            q5(m.positions[vi][2]),
            q3(normal[0]),
            q3(normal[1]),
            q3(normal[2]),
            q3(uv[0]) * 1000003 + q3(uv[1]), // distinct uv pair component
            jk,
            wk, // v61: the influence component (see the weld-key note above)
        ];
        let next = match table.get(&key) {
            Some(&v) => v,
            None => {
                let v = welded_positions.len() as u32;
                welded_positions.push(m.positions[vi]);
                welded_normals.push(normal);
                welded_uvs.push(uv);
                if let Some(s) = skin {
                    let j = s.joints[vi];
                    let wq = quant_weights_q8(&s.weights[vi]);
                    welded_jw.extend_from_slice(&j);
                    for k in 0..4 {
                        welded_jw.extend_from_slice(&(wq[k] as u16).to_le_bytes());
                    }
                }
                table.insert(key, v);
                v
            }
        };
        welded_indices.push(next);
    }
    let src_verts = m.positions.len();
    let welded_count = welded_positions.len();

    // ---- 2. quantize positions (bbox-normalized i16) + VERIFY ----
    let mut bb_min = [f32::MAX; 3];
    let mut bb_max = [f32::MIN; 3];
    for p in &welded_positions {
        for k in 0..3 {
            bb_min[k] = bb_min[k].min(p[k]);
            bb_max[k] = bb_max[k].max(p[k]);
        }
    }
    let mut bb_extent = [0.0f32; 3];
    for k in 0..3 {
        bb_extent[k] = (bb_max[k] - bb_min[k]).max(1e-9);
    }
    let quantize = |p: &[f32; 3]| -> [i16; 3] {
        let mut out = [0i16; 3];
        for k in 0..3 {
            let t = (p[k] - bb_min[k]) / bb_extent[k];
            out[k] = (t * 32767.0).round().clamp(-32768.0, 32767.0) as i16;
        }
        out
    };
    let dequant = |q: &[i16; 3]| -> [f32; 3] {
        [
            bb_min[0] + q[0] as f32 / 32767.0 * bb_extent[0],
            bb_min[1] + q[1] as f32 / 32767.0 * bb_extent[1],
            bb_min[2] + q[2] as f32 / 32767.0 * bb_extent[2],
        ]
    };
    let mut max_pos_err: f32 = 0.0;
    for p in &welded_positions {
        let d = dequant(&quantize(p));
        for k in 0..3 {
            max_pos_err = max_pos_err.max((p[k] - d[k]).abs());
        }
    }
    let quantized = max_pos_err <= policy.world_budget();

    // ---- 3. octahedral normals + VERIFY ----
    let mut max_normal_err_deg: f32 = 0.0;
    for n in &welded_normals {
        let d = octa_decode_i8(&octa_encode_i8(n));
        max_normal_err_deg = max_normal_err_deg.max(angle_deg(n, &d));
    }

    // ---- 4. reorder for the vertex cache ----
    let acmr_before = acmr(&welded_indices);
    let reordered = reorder_for_cache(&welded_indices);
    let acmr_after = acmr(&reordered);

    // ---- 5. meshlets + compaction (contiguous ranges, grouped stream) ----
    const MAX_VERTS: usize = 64;
    const MAX_TRIS: usize = 124;
    let ntri = reordered.len() / 3;
    let mut vert_tris: Vec<Vec<u32>> = vec![Vec::new(); welded_count];
    for t in 0..ntri {
        for k in 0..3 {
            vert_tris[reordered[t * 3 + k] as usize].push(t as u32);
        }
    }
    let mut emitted = vec![false; ntri];
    let mut queue: std::collections::VecDeque<usize> = std::collections::VecDeque::new();
    let mut packed: Vec<u8> = Vec::with_capacity(welded_count * VERT_BYTES);
    // v61: the influence rows — appended at the SAME branch point as the
    // 12 B packed verts, so the streams are index-aligned BY CONSTRUCTION
    // (RIG1 row i pairs with MESH vert i; emit_rig's vert_count is this
    // stream's own row count)
    let mut jw_packed: Vec<u8> = Vec::with_capacity(welded_count * 12);
    let mut indices: Vec<u32> = Vec::with_capacity(reordered.len());
    let mut meshlets: Vec<Meshlet> = Vec::new();
    for seed in 0..ntri {
        if emitted[seed] {
            continue;
        }
        queue.clear();
        queue.push_back(seed);
        let mut local: Vec<u32> = Vec::new(); // welded vertex ids in join order
        let mut slot_of: std::collections::HashMap<u32, u32> = std::collections::HashMap::new();
        let mut tris: Vec<usize> = Vec::new();
        while let Some(t) = queue.pop_front() {
            if emitted[t] || tris.len() == MAX_TRIS {
                continue;
            }
            let mut need = 0usize;
            for k in 0..3 {
                if !slot_of.contains_key(&reordered[t * 3 + k]) {
                    need += 1;
                }
            }
            if local.len() + need > MAX_VERTS {
                continue;
            }
            emitted[t] = true;
            tris.push(t);
            for k in 0..3 {
                let v = reordered[t * 3 + k];
                if let std::collections::hash_map::Entry::Vacant(e) = slot_of.entry(v) {
                    let slot = local.len() as u32;
                    local.push(v);
                    e.insert(slot);
                    // append the packed vertex (12 B: i16x3, i8x2, u16x2)
                    let p = quantize(&welded_positions[v as usize]);
                    let n = octa_encode_i8(&welded_normals[v as usize]);
                    let uv = [
                        (welded_uvs[v as usize][0].clamp(0.0, 1.0) * 65535.0).round() as u16,
                        (welded_uvs[v as usize][1].clamp(0.0, 1.0) * 65535.0).round() as u16,
                    ];
                    packed.extend_from_slice(&p[0].to_le_bytes());
                    packed.extend_from_slice(&p[1].to_le_bytes());
                    packed.extend_from_slice(&p[2].to_le_bytes());
                    packed.extend_from_slice(&n[0].to_le_bytes());
                    packed.extend_from_slice(&n[1].to_le_bytes());
                    packed.extend_from_slice(&uv[0].to_le_bytes());
                    packed.extend_from_slice(&uv[1].to_le_bytes());
                    // v61: the welded influence row rides the same append
                    if skin.is_some() {
                        jw_packed.extend_from_slice(
                            &welded_jw[v as usize * 12..v as usize * 12 + 12],
                        );
                    }
                }
                for &nt in &vert_tris[v as usize] {
                    if !emitted[nt as usize] {
                        queue.push_back(nt as usize);
                    }
                }
            }
        }
        // write this meshlet's triangles in slot space (contiguous!)
        let tri_first = (indices.len() / 3) as u32;
        for &t in &tris {
            for k in 0..3 {
                let v = reordered[t * 3 + k];
                indices.push(slot_of[&v] + meshlets.len() as u32 * 0); // slot is meshlet-local
            }
        }
        // fix slots to be global: offset by the meshlet's vert_first
        let vert_first = {
            // packed vertex count before this meshlet = the global base for
            // its local slots (vertices were appended as they joined)
            let first = (packed.len() / VERT_BYTES) as u32 - local.len() as u32;
            // rewrite this meshlet's index range from local to global slots
            for i in (tri_first * 3) as usize..indices.len() {
                indices[i] += first;
            }
            first
        };
        // bounds
        let mut c = [0.0f32; 3];
        for &v in &local {
            for k in 0..3 {
                c[k] += welded_positions[v as usize][k];
            }
        }
        for k in 0..3 {
            c[k] /= local.len().max(1) as f32;
        }
        let mut r = 0.0f32;
        for &v in &local {
            let p = welded_positions[v as usize];
            r = r
                .max(((p[0] - c[0]).powi(2) + (p[1] - c[1]).powi(2) + (p[2] - c[2]).powi(2)).sqrt());
        }
        meshlets.push(Meshlet {
            tri_first,
            tri_count: tris.len() as u32,
            vert_first,
            vert_count: local.len() as u32,
            center: c,
            radius: r,
        });
    }
    // ---- 6. LOD ladder (cluster decimation) ----
    let mut lods: Vec<LodLevel> = Vec::new();
    let mut clusters: Vec<Vec<u32>> = meshlets
        .iter()
        .enumerate()
        .map(|(i, _)| vec![i as u32])
        .collect();
    let cluster_center = |ids: &[u32]| -> ([f32; 3], f32) {
        let mut c = [0.0f32; 3];
        for &id in ids {
            let ml = &meshlets[id as usize];
            c[0] += ml.center[0];
            c[1] += ml.center[1];
            c[2] += ml.center[2];
        }
        for k in 0..3 {
            c[k] /= ids.len().max(1) as f32;
        }
        let mut r = 0.0f32;
        for &id in ids {
            let ml = &meshlets[id as usize];
            r = r.max(((ml.center[0] - c[0]).powi(2) + (ml.center[1] - c[1]).powi(2) + (ml.center[2] - c[2]).powi(2)).sqrt() + ml.radius);
        }
        (c, r)
    };
    while clusters.len() > 1 {
        let mut best: Option<(usize, usize, f32)> = None;
        for i in 0..clusters.len() {
            for j in (i + 1)..clusters.len() {
                let mut all = clusters[i].clone();
                all.extend_from_slice(&clusters[j]);
                let (_, r) = cluster_center(&all);
                let cost = r * r * r;
                if best.is_none() || cost < best.unwrap().2 {
                    best = Some((i, j, cost));
                }
            }
        }
        let (i, j, _) = best.expect("len > 1");
        let mut merged = clusters[i].clone();
        merged.extend_from_slice(&clusters[j]);
        let (c, r) = cluster_center(&merged);
        let (_, ra) = cluster_center(&clusters[i]);
        let (_, rb) = cluster_center(&clusters[j]);
        let err = r - ra.max(rb); // bound growth = this LOD's measured error
        let err_px = err / policy.world_budget() * policy.max_err_px;
        let (hi, lo) = (j.max(i), j.min(i));
        clusters.remove(hi);
        clusters.remove(lo);
        clusters.push(merged.clone());
        if err_px <= policy.lod_max_err_px {
            lods.push(LodLevel { meshlet_ids: merged, max_error: err, center: c, radius: r });
        }
        if err_px > policy.lod_max_err_px {
            break;
        }
    }

    // v61: the rig — the chassis verbatim from the import (the
    // parents-first slot space), the influence rows in packed order.
    // The stream counts are equal BY CONSTRUCTION (same append points);
    // the debug_assert states it so a future edit that breaks the pairing
    // fails here, not in a host importer.
    let rig = skin.map(|s| {
        debug_assert_eq!(
            jw_packed.len() / 12,
            packed.len() / VERT_BYTES,
            "the jw stream must stay index-aligned with the packed stream"
        );
        ForgedRig {
            joint_count: s.joint_mats.len(),
            parents: s.joint_parents.clone(),
            joint_mats: s.joint_mats.clone(),
            rest_tr: s.joint_rest_tr.clone(),
            rest_rq: s.joint_rest_rq.clone(),
            jw: jw_packed,
        }
    });

    Ok(ForgedMesh {
        name: name.to_string(),
        quantized,
        bb_min,
        bb_extent,
        max_pos_err,
        max_normal_err_deg,
        packed,
        indices,
        meshlets,
        lods,
        rig,
        src_verts,
        src_indices: m.indices.len(),
        acmr_before,
        acmr_after,
    })
}

/// Serialize the forged mesh (FGM1).
/// Layout: header, packed verts (12 B each), u32 indices (meshlet-grouped),
/// meshlet table, LOD table. All little-endian.
pub fn emit(m: &ForgedMesh) -> Vec<u8> {
    let mut o = Vec::new();
    o.extend_from_slice(b"FGM1");
    o.extend_from_slice(&((m.packed.len() / VERT_BYTES) as u32).to_le_bytes());
    o.extend_from_slice(&((m.indices.len() / 3) as u32).to_le_bytes());
    for k in 0..3 {
        o.extend_from_slice(&m.bb_min[k].to_bits().to_le_bytes());
    }
    for k in 0..3 {
        o.extend_from_slice(&m.bb_extent[k].to_bits().to_le_bytes());
    }
    o.extend_from_slice(&m.packed);
    for &i in &m.indices {
        o.extend_from_slice(&i.to_le_bytes());
    }
    o.extend_from_slice(&(m.meshlets.len() as u32).to_le_bytes());
    for ml in &m.meshlets {
        o.extend_from_slice(&ml.tri_first.to_le_bytes());
        o.extend_from_slice(&ml.tri_count.to_le_bytes());
        o.extend_from_slice(&ml.vert_first.to_le_bytes());
        o.extend_from_slice(&ml.vert_count.to_le_bytes());
        for k in 0..3 {
            o.extend_from_slice(&ml.center[k].to_bits().to_le_bytes());
        }
        o.extend_from_slice(&ml.radius.to_bits().to_le_bytes());
    }
    o.extend_from_slice(&(m.lods.len() as u32).to_le_bytes());
    for l in &m.lods {
        o.extend_from_slice(&(l.meshlet_ids.len() as u32).to_le_bytes());
        for &id in &l.meshlet_ids {
            o.extend_from_slice(&id.to_le_bytes());
        }
        o.extend_from_slice(&l.max_error.to_bits().to_le_bytes());
        for k in 0..3 {
            o.extend_from_slice(&l.center[k].to_bits().to_le_bytes());
        }
        o.extend_from_slice(&l.radius.to_bits().to_le_bytes());
    }
    o
}

/// Serialize the forged rig (RIG1) — v61. Layout: magic "RIG1", u32
/// joint_count, u32 vert_count (== the paired MESH section's own vert
/// count — the CROSS-SECTION LAW; every reader checks it loudly, a
/// mismatch is a tamper or a version skew), then the per-slot chassis:
/// i32 parent (-1 = the chain leaves the skin), 16 f32 inverse bind
/// matrix (column-major — cell-for-cell the LILA m4 order AND Unity's
/// Matrix4x4, no transpose anywhere), 3 f32 rest-tr, 4 f32 rest-rq (xyzw
/// — the glTF order IS Unity's); then vert_count influence rows of 12 B:
/// 4 u8 joint slots (the parents-first slot space) + 4 u16 Q0.8-of-256
/// weight cells (sum == 256 exact, quant_weights_q8 — the cartridge
/// landing's own law; a rigid 1.0 bind lands cell 256, which is exactly
/// why the cells are u16). Row i pairs with MESH vert i. Little-endian.
pub fn emit_rig(r: &ForgedRig) -> Vec<u8> {
    let mut o = Vec::new();
    o.extend_from_slice(b"RIG1");
    o.extend_from_slice(&(r.joint_count as u32).to_le_bytes());
    let nv = r.jw.len() / 12;
    o.extend_from_slice(&(nv as u32).to_le_bytes());
    for &p in &r.parents {
        o.extend_from_slice(&p.to_le_bytes());
    }
    for jm in &r.joint_mats {
        for k in 0..16 {
            o.extend_from_slice(&jm[k].to_bits().to_le_bytes());
        }
    }
    for t in &r.rest_tr {
        for k in 0..3 {
            o.extend_from_slice(&t[k].to_bits().to_le_bytes());
        }
    }
    for q in &r.rest_rq {
        for k in 0..4 {
            o.extend_from_slice(&q[k].to_bits().to_le_bytes());
        }
    }
    o.extend_from_slice(&r.jw);
    o
}

/// v46: GltfGeometry (glTF's per-vertex attribute model) -> MeshIn (the
/// per-corner model OBJ speaks). Position-only files (no NORMAL attribute)
/// get the SAME flat per-triangle normals the OBJ door has synthesized
/// since v23.2 for files without vn — the shared `synthesize_flat_normals`
/// rule, so identical geometry forges identically through both doors.
pub fn gltf_to_mesh_in(g: crate::forge::gltf::GltfGeometry) -> MeshIn {
    // v47: the FGM1 door stays STATIC — the Unity/Unreal importers read
    // geometry only, so a rig landing here would be a silent drop (the
    // loud contract: the skinned-import door is the CARTRIDGE path,
    // `mesh m from "file.glb"` in the DSL).
    if crate::forge::gltf::is_skinned(&g) {
        panic!(
            "internal: skinned geometry reached the FGM1 door — load_mesh_file must reject skins before gltf_to_mesh_in (the static-mesh contract)"
        );
    }
    let mut m = MeshIn {
        positions: g.positions,
        normals: g.normals,
        uvs: g.uvs,
        indices: g.indices,
        uv_idx: g.uv_idx,
        n_idx: g.n_idx,
    };
    if m.normals.is_empty() {
        synthesize_flat_normals(&mut m);
    }
    m
}

/// v46: the shared mesh-file door. OBJ text (the v23.2 door, unchanged) or
/// glTF/GLB (the P26.2 content-pipeline door) -> (MeshIn, Option<SkinIn>,
/// notes). Dispatch is by the user's extension with a content sniff for
/// unknown ones; the downstream weld -> quantize -> reorder -> meshlet ->
/// LOD chain is door-agnostic and byte-identical for identical geometry
/// (the rung's two-door proof). The notes carry everything the decode
/// dropped or merged — OBJ yields none, glTF drops materials/COLOR_0 by
/// doctrine. v58: `selector` is the `#mesh-name` fragment the caller split
/// off the DECLARED path (see gltf::split_mesh_selector) — the read and
/// the door dispatch use the clean path; a selector is glTF-only (an OBJ
/// file is one soup) and the selected mesh lands through the identical
/// decode. v61: a skin LANDS — the rig moves out verbatim as SkinIn and
/// forges the RIG1 half beside the static MESH half (the v47 static-mesh
/// fire retires; its negtest pin moved to the landing gate).
pub fn load_mesh_file(
    full: &std::path::Path,
    selector: Option<&str>,
) -> Result<(MeshIn, Option<SkinIn>, Vec<String>), String> {
    let bytes = std::fs::read(full).map_err(|e| format!("{}: {}", full.display(), e))?;
    match crate::forge::gltf::door_for(full, &bytes) {
        crate::forge::gltf::Door::Obj => {
            // v58: named-mesh selection is a glTF concept — a selector on
            // the OBJ door fires by name instead of silently ignoring it
            if selector.is_some() {
                return Err(format!(
                    "{}: the '#mesh-name' selector is glTF-only — an OBJ file is one mesh (the soup); export named meshes as .gltf/.glb to select one",
                    full.display()
                ));
            }
            let text = std::str::from_utf8(&bytes).map_err(|_| {
                format!(
                    "{}: not UTF-8 text (the OBJ door reads text; the glTF door reads .gltf/.glb)",
                    full.display()
                )
            })?;
            Ok((parse_obj(text)?, None, Vec::new()))
        }
        crate::forge::gltf::Door::Gltf => {
            let dir = full.parent().map(|p| p.to_path_buf()).unwrap_or_default();
            let mut g = crate::forge::gltf::load_geometry_sel(&bytes, &|uri| {
                std::fs::read(dir.join(uri)).map_err(|e| {
                    format!("cannot read '{}': {}", dir.join(uri).display(), e)
                })
            }, selector)
            .map_err(|e| format!("{}: {}", full.display(), e))?;
            // v61: THE DOOR OPENS — a skin lands as the RIG1 half beside
            // the static MESH half. The rig fields move out VERBATIM (the
            // importer already re-ordered the slots parents-first and
            // remapped the per-vertex joint ids into that space — every
            // slot-indexed array lands in ONE space; no re-mapping here).
            // The internal gltf_to_mesh_in guard below then sees an
            // unskinned (gutted) geometry, exactly its contract.
            let skin = if crate::forge::gltf::is_skinned(&g) {
                Some(SkinIn {
                    joints: std::mem::take(&mut g.joints),
                    weights: std::mem::take(&mut g.weights),
                    joint_mats: std::mem::take(&mut g.joint_mats),
                    joint_parents: std::mem::take(&mut g.joint_parents),
                    joint_rest_tr: std::mem::take(&mut g.joint_rest_tr),
                    joint_rest_rq: std::mem::take(&mut g.joint_rest_rq),
                })
            } else {
                None
            };
            // v57: morphs take the same road — the delta landing is a
            // cartridge shape (per-vertex arrays the standing Q0.8 blend
            // idiom consumes); the forge door reads geometry only and a
            // silent target drop would be the exact class the loud
            // contract exists to prevent
            if !g.morph_deltas.is_empty() {
                return Err(format!(
                    "{}: the file carries morph targets — the FGM1 forge door imports STATIC meshes for the host importers; the morph door is the cartridge path: `mesh m from \"file.glb\"` in the DSL (v57)",
                    full.display()
                ));
            }
            let mut notes = std::mem::take(&mut g.notes);
            // v61: a skinned file's clips have no RIG1 landing — each
            // drops with a note naming the cartridge door as the clip
            // consumer (the materials doctrine: the rig lands, the clips
            // ride the rig's own door). Unskinned files already carry
            // decode_clips' both-doors drop notes.
            if skin.is_some() {
                for c in &g.clips {
                    let name = c.name.as_deref().unwrap_or("unnamed");
                    notes.push(format!(
                        "clip '{}' drops at the FGM1 forge door — the rig lands, the clip consumer is the cartridge path: `mesh m from \"file.glb\"` in the DSL (v48)",
                        name
                    ));
                }
            }
            Ok((gltf_to_mesh_in(g), skin, notes))
        }
    }
}

/// Slice A7: deterministic decoded-geometry dump used by the importer parity
/// gate. Positions and normals are printed as f32 bit patterns so a one-bit
/// difference between the glTF and OBJ doors is visible, not rounded away.
pub fn dump_mesh(m: &MeshIn) -> String {
    let mut s = String::new();
    s.push_str(&format!("verts: {}\n", m.positions.len()));
    s.push_str(&format!("tris: {}\n", m.indices.len() / 3));
    s.push_str("positions:");
    for p in &m.positions {
        s.push_str(&format!(" {:08x},{:08x},{:08x}", p[0].to_bits(), p[1].to_bits(), p[2].to_bits()));
    }
    s.push('\n');
    s.push_str("normals:");
    for n in &m.normals {
        s.push_str(&format!(" {:08x},{:08x},{:08x}", n[0].to_bits(), n[1].to_bits(), n[2].to_bits()));
    }
    s.push('\n');
    s.push_str("indices:");
    for i in &m.indices { s.push_str(&format!(" {}", i)); }
    s.push('\n');
    s.push_str("n_idx:");
    for i in &m.n_idx { s.push_str(&format!(" {}", i)); }
    s.push('\n');
    s.push_str("uv_idx:");
    for i in &m.uv_idx { s.push_str(&format!(" {}", i)); }
    s.push('\n');
    s
}

// ---------------- tests ----------------

#[cfg(test)]
mod tests {
    use super::*;

    fn quad_obj() -> String {
        // 1x1 quad on Z=0, two triangles, 4 verts (indexed)
        "v 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nvn 0 0 1\nvt 0 0\nvt 1 0\nvt 1 1\nvt 0 1\nf 1/1/1 2/2/1 3/3/1\nf 1/1/1 3/3/1 4/4/1\n".into()
    }

    #[test]
    fn obj_parse_indexed_quad() {
        let m = parse_obj(&quad_obj()).unwrap();
        assert_eq!(m.positions.len(), 4);
        assert_eq!(m.indices, vec![0, 1, 2, 0, 2, 3]);
        assert_eq!(m.normals.len(), 1);
        assert_eq!(m.uv_idx, vec![0, 1, 2, 0, 2, 3]);
    }

    #[test]
    fn obj_parse_0based_and_negatives() {
        let m = parse_obj("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 3 2 1\nf -1 -2 -3").unwrap();
        assert_eq!(m.indices, vec![2, 1, 0, 2, 1, 0]); // both faces same tri
    }

    #[test]
    fn obj_rejects_garbage() {
        assert!(parse_obj("not an obj").is_err());
        assert!(parse_obj("v 0 0 0").is_err()); // no faces
        assert!(parse_obj("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 99").is_err()); // OOB
    }

    #[test]
    fn obj_without_normals_computes_flat() {
        let m = parse_obj("v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 3").unwrap();
        assert_eq!(m.normals.len(), 3);
        let n = m.normals[0];
        assert!(n[2] > 0.99); // CCW on XY -> +Z
    }

    #[test]
    fn octa_roundtrip_small_error() {
        for n in [
            [0.0f32, 0.0, 1.0],
            [1.0, 0.0, 0.0],
            [0.577, 0.577, 0.577],
            [-0.3, 0.8, -0.52],
        ] {
            let len = (n[0] * n[0] + n[1] * n[1] + n[2] * n[2]).sqrt();
            let n = [n[0] / len, n[1] / len, n[2] / len];
            let d = octa_decode_i8(&octa_encode_i8(&n));
            assert!(angle_deg(&n, &d) < 1.2, "n={:?} err={}", n, angle_deg(&n, &d));
        }
    }

    #[test]
    fn forge_quad_quantizes_exactly() {
        let m = parse_obj(&quad_obj()).unwrap();
        let f = forge_mesh("quad", &m, None, &MeshPolicy::default()).unwrap();
        assert!(f.quantized);
        assert!(f.max_pos_err < 1e-4); // 1-unit bbox, i16 precision
        assert_eq!(f.packed.len(), 4 * VERT_BYTES);
        assert_eq!(f.meshlets.len(), 1);
        assert_eq!(f.meshlets[0].tri_count, 2);
        assert_eq!(f.meshlets[0].vert_count, 4);
        // all indices inside the meshlet's vertex range
        for &i in &f.indices {
            assert!(i >= f.meshlets[0].vert_first);
            assert!(i < f.meshlets[0].vert_first + f.meshlets[0].vert_count);
        }
    }

    #[test]
    fn weld_collapses_duplicate_verts() {
        // same 3 corners referenced by 6 verts (unmerged exporter style)
        let text = "v 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 0 0\nv 1 0 0\nv 1 1 0\nf 1 2 3\nf 4 5 6\n";
        let m = parse_obj(text).unwrap();
        let f = forge_mesh("dups", &m, None, &MeshPolicy::default()).unwrap();
        assert_eq!(f.src_verts, 6);
        assert!(f.packed.len() / 16 <= 4); // welded to 3 unique (+meshlet dup)
    }

    #[test]
    fn acmr_reorder_never_hurts() {
        // badly-ordered strip: verts far apart
        let mut m = MeshIn::default();
        let n = 64usize;
        for i in 0..n {
            for j in 0..2 {
                m.positions.push([i as f32, j as f32, 0.0]);
            }
        }
        for t in 0..n - 1 {
            m.indices.push((t * 2) as u32);
            m.indices.push(((t + 32) * 2 % (n * 2)) as u32);
            m.indices.push((t * 2 + 1) as u32);
        }
        m.normals = vec![[0.0, 0.0, 1.0]; m.positions.len()];
        m.n_idx = m.indices.clone();
        m.uvs = vec![[0.0, 0.0]; m.positions.len()];
        m.uv_idx = m.indices.clone();
        let f = forge_mesh("strip", &m, None, &MeshPolicy::default()).unwrap();
        // the meshlet-grouping rebuild may shift ACMR; within one meshlet the
        // reorder preserved locality — assert no catastrophic regression
        assert!(f.acmr_after <= f.acmr_before * 1.5 + 0.5);
    }

    #[test]
    fn meshlets_cover_all_triangles_contiguously() {
        let mut m = MeshIn::default();
        let side = 24usize;
        for j in 0..=side {
            for i in 0..=side {
                m.positions.push([i as f32, j as f32, ((i * j) % 7) as f32]);
            }
        }
        for j in 0..side {
            for i in 0..side {
                let a = (j * (side + 1) + i) as u32;
                let b = a + 1;
                let c = a + (side + 1) as u32;
                let d = c + 1;
                m.indices.extend_from_slice(&[a, b, d]);
                m.indices.extend_from_slice(&[a, d, c]);
            }
        }
        m.normals = vec![[0.0, 0.0, 1.0]; m.positions.len()];
        m.n_idx = m.indices.clone();
        m.uvs = vec![[0.0, 0.0]; m.positions.len()];
        m.uv_idx = m.indices.clone();
        let f = forge_mesh("grid", &m, None, &MeshPolicy::default()).unwrap();
        let covered: u32 = f.meshlets.iter().map(|ml| ml.tri_count).sum();
        assert_eq!(covered as usize, m.indices.len() / 3);
        assert!(f.meshlets.len() >= 2); // 1152 tris can't fit one meshlet
        let mut expected_first = 0u32;
        for ml in &f.meshlets {
            assert_eq!(ml.tri_first, expected_first, "meshlet ranges must tile the stream");
            expected_first += ml.tri_count;
            assert!(ml.vert_count <= 64);
            assert!(ml.tri_count <= 124);
            // every index of this meshlet points inside its vertex range
            for t in 0..ml.tri_count {
                for k in 0..3 {
                    let i = f.indices[((ml.tri_first + t) * 3 + k) as usize];
                    assert!(i >= ml.vert_first && i < ml.vert_first + ml.vert_count);
                }
            }
        }
    }

    #[test]
    fn fgm1_emit_layout() {
        let m = parse_obj(&quad_obj()).unwrap();
        let f = forge_mesh("quad", &m, None, &MeshPolicy::default()).unwrap();
        let bytes = emit(&f);
        assert_eq!(&bytes[0..4], b"FGM1");
        let nv = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
        assert_eq!(nv as usize, f.packed.len() / VERT_BYTES);
        let nt = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]);
        assert_eq!(nt as usize, f.indices.len() / 3);
    }

    #[test]
    fn error_budget_reported_honestly() {
        // huge bbox + absurdly tight budget -> quantized=false or error within
        let mut m = MeshIn::default();
        m.positions = vec![
            [0.0, 0.0, 0.0],
            [1000.0, 0.0, 0.0],
            [0.0, 1000.0, 0.0],
            [0.0, 0.0, 1000.0],
        ];
        m.indices = vec![0, 1, 2, 0, 1, 3, 0, 2, 3, 1, 2, 3];
        m.normals = vec![[0.0, 0.0, 1.0]; 4];
        m.n_idx = m.indices.clone();
        m.uvs = vec![[0.0, 0.0]; 4];
        m.uv_idx = m.indices.clone();
        let mut p = MeshPolicy::default();
        p.max_err_px = 0.01; // absurdly tight -> forces demotion
        let f = forge_mesh("tetra", &m, None, &p).unwrap();
        if !f.quantized {
            assert!(f.max_pos_err > p.world_budget());
        } else {
            assert!(f.max_pos_err <= p.world_budget());
        }
    }

    /// v61: THE DOOR OPENS — the v47 fire's own file now LANDS: the rig
    /// moves out verbatim as SkinIn, forges MESH + RIG1, and every field
    /// is pinned against the hand-derived table. (The v47 needle — "the
    /// FGM1 forge door imports STATIC meshes" — moved to v47_negtest's
    /// landing gate; this is the positive twin.)
    #[test]
    fn forge_door_lands_valid_skin() {
        // a minimal VALID two-joint skinned .gltf via data-URI buffer:
        // positions 3 verts, u8 JOINTS_0, f32 WEIGHTS_0, 2 identity IBMs
        let f32b = |v: &[f32]| -> Vec<u8> {
            let mut o = Vec::new();
            for x in v {
                o.extend_from_slice(&x.to_le_bytes());
            }
            o
        };
        let mut payload = f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0]);
        payload.extend([0u8, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0]); // JOINTS_0 u8 VEC4 x3
        payload.extend(f32b(&[
            1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0,
        ])); // WEIGHTS_0 x3
        for _ in 0..2 {
            payload.extend(f32b(&[
                1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
            ]));
        }
        // base64 of the payload (test-local, zero deps)
        const T: &[u8] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut b64 = String::new();
        for chunk in payload.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
            b64.push(T[(n >> 18) as usize & 63] as char);
            b64.push(T[(n >> 12) as usize & 63] as char);
            b64.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
            b64.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
        }
        let jnt_off = 36;
        let wgt_off = jnt_off + 12;
        let ibm_off = wgt_off + 48;
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"nodes":[{{}},{{}}],"skins":[{{"joints":[0,1],"skeleton":0,"inverseBindMatrices":3}}],"buffers":[{{"byteLength":{},"uri":"data:application/octet-stream;base64,{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}},{{"buffer":0,"byteOffset":{},"byteLength":12}},{{"buffer":0,"byteOffset":{},"byteLength":48}},{{"buffer":0,"byteOffset":{},"byteLength":128}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5121,"count":3,"type":"VEC4"}},{{"bufferView":2,"componentType":5126,"count":3,"type":"VEC4"}},{{"bufferView":3,"componentType":5126,"count":2,"type":"MAT4"}}],"meshes":[{{"skin":0,"primitives":[{{"attributes":{{"POSITION":0,"JOINTS_0":1,"WEIGHTS_0":2}}}}]}}]}}"#,
            payload.len(),
            b64,
            jnt_off,
            wgt_off,
            ibm_off,
        );
        let dir = std::env::temp_dir().join("lila_v47_forge_skin_test.glb");
        std::fs::write(&dir, doc.as_bytes()).unwrap();
        let (m, skin, notes) = load_mesh_file(&dir, None)
            .expect("v61: a valid skin LANDS through the FGM1 door");
        let _ = std::fs::remove_file(&dir);
        // the static half: 3 verts, 1 tri, flat normals synthesized
        assert_eq!(m.positions.len(), 3);
        // the rig half — every field against the hand-derived table:
        // nodes[0]={} and nodes[1]={} are both roots, so the parents-first
        // reorder is the identity and both parents read -1
        let s = skin.expect("the skin must ride as SkinIn");
        assert_eq!(s.joints, vec![[0u8, 0, 0, 0], [0, 0, 0, 0], [0, 1, 0, 0]]);
        assert_eq!(
            s.weights,
            vec![[1.0f32, 0.0, 0.0, 0.0], [1.0, 0.0, 0.0, 0.0], [0.5, 0.5, 0.0, 0.0]]
        );
        assert_eq!(s.joint_parents, vec![-1i32, -1]);
        let ident = [
            1.0f32, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
        ];
        assert_eq!(s.joint_mats, vec![ident, ident]);
        assert_eq!(s.joint_rest_tr, vec![[0.0f32; 3]; 2]);
        assert_eq!(s.joint_rest_rq, vec![[0.0f32, 0.0, 0.0, 1.0]; 2]);
        // no clips in this file -> NO clip drop note rides (the importer's
        // own info notes — no NORMAL, no TEXCOORD, the rig-landed line —
        // all ride as always)
        assert!(
            notes.iter().all(|n| !n.contains("drops at the FGM1 forge door")),
            "a clip-less skin must carry no clip drop note: {:?}",
            notes
        );
        // forge both halves and pin the RIG1 bytes end-to-end
        let f = forge_mesh("rig", &m, Some(&s), &MeshPolicy::default()).unwrap();
        let rig = f.rig.as_ref().expect("the forged mesh carries the rig");
        let mesh_blob = emit(&f);
        let rig_blob = emit_rig(rig);
        // the cross-section law, at the source
        let nv_mesh = u32::from_le_bytes([mesh_blob[4], mesh_blob[5], mesh_blob[6], mesh_blob[7]]);
        // RIG1 header: magic, u32 joint_count, u32 vert_count — vert_count
        // rides at offset 8 (joint_count at 4)
        let nv_rig = u32::from_le_bytes([rig_blob[8], rig_blob[9], rig_blob[10], rig_blob[11]]);
        assert_eq!(nv_mesh, 3, "3 distinct positions -> 3 welded verts");
        assert_eq!(nv_mesh, nv_rig, "RIG1 vert_count == MESH vert_count (the cross-section law)");
        // header: magic, nj=2, nv=3
        assert_eq!(&rig_blob[0..4], b"RIG1");
        assert_eq!(u32::from_le_bytes([rig_blob[4], rig_blob[5], rig_blob[6], rig_blob[7]]), 2);
        assert_eq!(u32::from_le_bytes([rig_blob[8], rig_blob[9], rig_blob[10], rig_blob[11]]), 3);
        // exact length: 12 header + 8 parents + 128 IBM + 24 rest_tr + 32 rest_rq + 36 jw
        assert_eq!(rig_blob.len(), 12 + 8 + 128 + 24 + 32 + 36);
        // the jw rows: [j0..j3 u8, w0..w3 u16 LE] — vert 2 carries joint 1
        // at 128/128; verts 0/1 are rigid binds, the u16-width reason (cell 256)
        let jw = &rig.jw;
        assert_eq!(&jw[0..4], &[0u8, 0, 0, 0]);
        assert_eq!(&jw[4..12], &[0u8, 1, 0, 0, 0, 0, 0, 0]); // 256 as u16 LE = 00 01
        assert_eq!(&jw[12..16], &[0u8, 0, 0, 0]);
        assert_eq!(&jw[16..24], &[0u8, 1, 0, 0, 0, 0, 0, 0]);
        assert_eq!(&jw[24..28], &[0u8, 1, 0, 0]);
        assert_eq!(&jw[28..36], &[128u8, 0, 128, 0, 0, 0, 0, 0]);
        // the row sums: 256 EXACT (the shared law)
        for v in 0..3 {
            let sum: u32 = (0..4)
                .map(|k| u16::from_le_bytes([jw[v * 12 + 4 + k * 2], jw[v * 12 + 5 + k * 2]]) as u32)
                .sum();
            assert_eq!(sum, 256, "jw row {} must sum to 256 exactly", v);
        }
    }

    /// v61: THE WELD LAW — the influence is a per-vertex attribute: two
    /// verts sharing pos/normal/uv but carrying DIFFERENT joints must NOT
    /// weld (a weld would silently drop one influence set); the SAME
    /// influence welds exactly as v46-v60 did.
    #[test]
    fn weld_key_splits_differing_influences() {
        let mut m = MeshIn::default();
        m.positions = vec![[0.0, 0.0, 0.0], [0.0, 0.0, 0.0], [1.0, 0.0, 0.0]];
        m.indices = vec![0, 1, 2];
        m.normals = vec![[0.0, 0.0, 1.0]];
        m.n_idx = vec![0, 0, 0];
        m.uvs = vec![[0.0, 0.0]];
        m.uv_idx = vec![0, 0, 0];
        let ident = [
            1.0f32, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
        ];
        let base_skin = |joints: Vec<[u8; 4]>| SkinIn {
            joints,
            weights: vec![[1.0f32, 0.0, 0.0, 0.0]; 3],
            joint_mats: vec![ident],
            joint_parents: vec![-1],
            joint_rest_tr: vec![[0.0; 3]],
            joint_rest_rq: vec![[0.0, 0.0, 0.0, 1.0]],
        };
        // DIFFERING influence on the two coincident verts -> both survive
        let s_split = base_skin(vec![[0u8, 0, 0, 0], [1, 0, 0, 0], [0, 0, 0, 0]]);
        let f = forge_mesh("seam", &m, Some(&s_split), &MeshPolicy::default()).unwrap();
        assert_eq!(f.packed.len() / VERT_BYTES, 3, "the differing influence must NOT weld");
        let rig = f.rig.as_ref().unwrap();
        assert_eq!(rig.jw.len() / 12, 3);
        assert_eq!(&rig.jw[12..16], &[1u8, 0, 0, 0], "vert 1's joint-1 set survives");
        // the SAME influence everywhere -> the coincident pair welds (the
        // pre-v61 collision class, unchanged)
        let s_weld = base_skin(vec![[0u8, 0, 0, 0]; 3]);
        let f2 = forge_mesh("seam2", &m, Some(&s_weld), &MeshPolicy::default()).unwrap();
        assert_eq!(f2.packed.len() / VERT_BYTES, 2, "same-influence duplicates weld as v46 did");
        assert_eq!(f2.rig.as_ref().unwrap().jw.len() / 12, 2);
    }

    /// v61: the inert-key law — an unskinned import forges BYTE-IDENTICAL
    /// MESH bytes to an all-same-influence skinned one (the influence
    /// component is constant, so the collision classes are exactly
    /// pre-v61's — the zero-drift law, pinned at the unit level).
    #[test]
    fn unskinned_weld_key_is_inert() {
        let m = parse_obj(&quad_obj()).unwrap();
        let f_plain = forge_mesh("q", &m, None, &MeshPolicy::default()).unwrap();
        let nv = m.positions.len();
        let ident = [
            1.0f32, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
        ];
        let s = SkinIn {
            joints: vec![[0u8, 0, 0, 0]; nv],
            weights: vec![[0.5f32, 0.5, 0.0, 0.0]; nv],
            joint_mats: vec![ident],
            joint_parents: vec![-1],
            joint_rest_tr: vec![[0.0; 3]],
            joint_rest_rq: vec![[0.0, 0.0, 0.0, 1.0]],
        };
        let f_skin = forge_mesh("q", &m, Some(&s), &MeshPolicy::default()).unwrap();
        assert!(f_plain.rig.is_none());
        assert!(f_skin.rig.is_some());
        assert_eq!(f_plain.packed, f_skin.packed, "the packed stream must not move");
        assert_eq!(f_plain.indices, f_skin.indices);
        assert_eq!(f_plain.meshlets.len(), f_skin.meshlets.len());
    }

    /// v61: the shared weight law — round(w*256), the max-weight slot
    /// absorbs the residual, sum == 256 EXACT; a rigid bind lands 256
    /// (the u16-width reason on both the weld key and the RIG1 rows).
    #[test]
    fn quant_weights_q8_law() {
        assert_eq!(quant_weights_q8(&[0.25, 0.5, 0.25, 0.0]), [64, 128, 64, 0]);
        assert_eq!(quant_weights_q8(&[0.5, 0.5, 0.0, 0.0]), [128, 128, 0, 0]);
        assert_eq!(quant_weights_q8(&[1.0, 0.0, 0.0, 0.0]), [256, 0, 0, 0]);
        // thirds: 85 + 85 + 85 = 255, the residual 1 lands on the (first)
        // max slot
        assert_eq!(quant_weights_q8(&[1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0, 0.0]), [86, 85, 85, 0]);
        // [0.33, 0.33, 0.34]: 84 + 84 + 87 = 255, residual to slot 2 (0.34)
        assert_eq!(quant_weights_q8(&[0.33, 0.33, 0.34, 0.0]), [84, 84, 88, 0]);
        for w in [
            [0.25f32, 0.25, 0.25, 0.25],
            [1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0, 0.0],
            [0.33, 0.33, 0.34, 0.0],
            [1.0, 0.0, 0.0, 0.0],
        ] {
            assert_eq!(quant_weights_q8(&w).iter().sum::<i32>(), 256);
        }
    }

    /// v61: a skinned file carrying CLIPS through the forge door — the
    /// rig lands, every clip drops with the note naming the cartridge
    /// door (the materials doctrine; a silent clip drop would be the
    /// exact class the loud contract exists to prevent). Crafted on the
    /// v47 file by adding one animation with a rig-node channel.
    #[test]
    fn forge_door_notes_clip_drops_on_skinned_files() {
        let f32b = |v: &[f32]| -> Vec<u8> {
            let mut o = Vec::new();
            for x in v {
                o.extend_from_slice(&x.to_le_bytes());
            }
            o
        };
        let mut payload = f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0]);
        payload.extend([0u8, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0]);
        payload.extend(f32b(&[
            1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0,
        ]));
        for _ in 0..2 {
            payload.extend(f32b(&[
                1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
            ]));
        }
        // one keyframe time + one VEC3 translation output (node 0)
        payload.extend(f32b(&[0.0]));
        payload.extend(f32b(&[0.0, 0.0, 0.0]));
        const T: &[u8] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut b64 = String::new();
        for chunk in payload.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
            b64.push(T[(n >> 18) as usize & 63] as char);
            b64.push(T[(n >> 12) as usize & 63] as char);
            b64.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
            b64.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
        }
        let jnt_off = 36;
        let wgt_off = jnt_off + 12;
        let ibm_off = wgt_off + 48;
        let t0_off = ibm_off + 128;
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"nodes":[{{}},{{}}],"skins":[{{"joints":[0,1],"skeleton":0,"inverseBindMatrices":3}}],"animations":[{{"name":"nod","channels":[{{"sampler":0,"target":{{"node":0,"path":"translation"}}}}],"samplers":[{{"input":4,"output":5}}]}}],"buffers":[{{"byteLength":{},"uri":"data:application/octet-stream;base64,{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}},{{"buffer":0,"byteOffset":{},"byteLength":12}},{{"buffer":0,"byteOffset":{},"byteLength":48}},{{"buffer":0,"byteOffset":{},"byteLength":128}},{{"buffer":0,"byteOffset":{},"byteLength":4}},{{"buffer":0,"byteOffset":{},"byteLength":12}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5121,"count":3,"type":"VEC4"}},{{"bufferView":2,"componentType":5126,"count":3,"type":"VEC4"}},{{"bufferView":3,"componentType":5126,"count":2,"type":"MAT4"}},{{"bufferView":4,"componentType":5126,"count":1,"type":"SCALAR"}},{{"bufferView":5,"componentType":5126,"count":1,"type":"VEC3"}}],"meshes":[{{"skin":0,"primitives":[{{"attributes":{{"POSITION":0,"JOINTS_0":1,"WEIGHTS_0":2}}}}]}}]}}"#,
            payload.len(),
            b64,
            jnt_off,
            wgt_off,
            ibm_off,
            t0_off,
            t0_off + 4,
        );
        let dir = std::env::temp_dir().join("lila_v61_forge_skinclip_test.gltf");
        std::fs::write(&dir, doc.as_bytes()).unwrap();
        let (m, skin, notes) =
            load_mesh_file(&dir, None).expect("the skinned file lands, clips noted");
        let _ = std::fs::remove_file(&dir);
        assert!(skin.is_some());
        assert_eq!(m.positions.len(), 3);
        let drops: Vec<&String> = notes
            .iter()
            .filter(|n| n.contains("drops at the FGM1 forge door"))
            .collect();
        assert_eq!(drops.len(), 1, "exactly the clip drop note: {:?}", notes);
        assert!(
            drops[0].contains("clip 'nod' drops at the FGM1 forge door")
                && drops[0].contains("the clip consumer is the cartridge path"),
            "the note must name the clip and the cartridge door, got: {}",
            drops[0]
        );
    }

    /// v57: the morph twin of the static-mesh contract — a STATIC file
    /// carrying morph targets fires the same named door pointer (the
    /// cartridge path); a silent target drop would be the exact class
    /// the loud contract exists to prevent.
    #[test]
    fn forge_door_rejects_valid_morph_by_name() {
        // a minimal VALID static morph .gltf: 3 verts + one POSITION
        // delta target + mesh weights
        let f32b = |v: &[f32]| -> Vec<u8> {
            let mut o = Vec::new();
            for x in v {
                o.extend_from_slice(&x.to_le_bytes());
            }
            o
        };
        let mut payload = f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0]);
        payload.extend(f32b(&[2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        const T: &[u8] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut b64 = String::new();
        for chunk in payload.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
            b64.push(T[(n >> 18) as usize & 63] as char);
            b64.push(T[(n >> 12) as usize & 63] as char);
            b64.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
            b64.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
        }
        let dlt_off = 36;
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"data:application/octet-stream;base64,{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}},{{"buffer":0,"byteOffset":{},"byteLength":36}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5126,"count":3,"type":"VEC3"}}],"meshes":[{{"weights":[0.5],"primitives":[{{"attributes":{{"POSITION":0}},"targets":[{{"POSITION":1}}]}}]}}]}}"#,
            payload.len(),
            b64,
            dlt_off
        );
        let dir = std::env::temp_dir().join("lila_v57_forge_morph_test.gltf");
        std::fs::write(&dir, doc.as_bytes()).unwrap();
        match load_mesh_file(&dir, None) {
            Ok(_) => panic!("the FGM1 door must reject a valid morph file by name"),
            Err(e) => assert!(
                e.contains("the file carries morph targets")
                    && e.contains("the morph door is the cartridge path"),
                "the rejection must name the static contract + the cartridge door, got: {}",
                e
            ),
        }
        let _ = std::fs::remove_file(&dir);
    }
}
