//! Slice 10: compile-time glTF 2.0 reader (.gltf JSON + external/data URI
//! buffers, and .glb binary chunks) that bakes a compact `.lilamesh` file.
//!
//! Runtime never reads JSON or networks anything. Positions, normals, UVs and
//! node transforms are baked as f32; skin weights are uint8 (sum 255);
//! joints are uint16; indices are uint32. Images are stored as raw bytes (no
//! PNG/JPEG pixel decode in this slice).

use std::collections::{BTreeMap, HashMap};

pub const E_BAD_JSON: &str = "E_GLTF_BAD_JSON";
pub const E_BAD_MAGIC: &str = "E_GLTF_BAD_MAGIC";
pub const E_BAD_VERSION: &str = "E_GLTF_BAD_VERSION";
pub const E_MISSING_CHUNK: &str = "E_GLTF_MISSING_CHUNK";
pub const E_TRUNCATED_BUFFER: &str = "E_GLTF_TRUNCATED_BUFFER";
pub const E_BAD_BUFFER: &str = "E_GLTF_BAD_BUFFER";
pub const E_BAD_BUFFER_VIEW: &str = "E_GLTF_BAD_BUFFER_VIEW";
pub const E_BAD_ACCESSOR: &str = "E_GLTF_BAD_ACCESSOR";
pub const E_UNKNOWN_COMPONENT_TYPE: &str = "E_GLTF_UNKNOWN_COMPONENT_TYPE";
pub const E_UNSUPPORTED_MODE: &str = "E_GLTF_UNSUPPORTED_MODE";
pub const E_BAD_URI: &str = "E_GLTF_BAD_URI";
pub const E_BAD_REF: &str = "E_GLTF_BAD_REF";
pub const E_UNSUPPORTED_SPARSE: &str = "E_GLTF_UNSUPPORTED_SPARSE";

pub const ERROR_CODES: &[&str] = &[
    E_BAD_JSON, E_BAD_MAGIC, E_BAD_VERSION, E_MISSING_CHUNK, E_TRUNCATED_BUFFER,
    E_BAD_BUFFER, E_BAD_BUFFER_VIEW, E_BAD_ACCESSOR, E_UNKNOWN_COMPONENT_TYPE,
    E_UNSUPPORTED_MODE, E_BAD_URI, E_BAD_REF, E_UNSUPPORTED_SPARSE,
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GltfError {
    pub code: &'static str,
    pub msg: String,
}

impl GltfError {
    fn new(code: &'static str, msg: impl Into<String>) -> Self {
        GltfError { code, msg: msg.into() }
    }
    pub fn render(&self) -> String {
        format!("error[{}]: {}", self.code, self.msg)
    }
}

// ---- minimal deterministic JSON parser ----
#[derive(Clone, Debug, PartialEq)]
enum JVal {
    Null,
    Bool(bool),
    Num(f64),
    Str(String),
    Arr(Vec<JVal>),
    Obj(BTreeMap<String, JVal>),
}

impl JVal {
    fn get(&self, k: &str) -> Option<&JVal> {
        match self { JVal::Obj(m) => m.get(k), _ => None }
    }
    fn as_arr(&self) -> Option<&Vec<JVal>> { match self { JVal::Arr(a) => Some(a), _ => None } }
    fn as_obj(&self) -> Option<&BTreeMap<String, JVal>> { match self { JVal::Obj(m) => Some(m), _ => None } }
    fn as_str(&self) -> Option<&str> { match self { JVal::Str(s) => Some(s), _ => None } }
    fn as_f64(&self) -> Option<f64> { match self { JVal::Num(n) => Some(*n), _ => None } }
    fn as_i64(&self) -> Option<i64> { self.as_f64().map(|n| n as i64) }
    fn as_usize(&self) -> Option<usize> { self.as_i64().and_then(|n| if n >= 0 { Some(n as usize) } else { None }) }
    fn as_bool(&self) -> Option<bool> { match self { JVal::Bool(b) => Some(*b), _ => None } }
}

struct JParser<'a> {
    b: &'a [u8],
    p: usize,
}
impl<'a> JParser<'a> {
    fn skip(&mut self) {
        while self.p < self.b.len() && matches!(self.b[self.p], b' ' | b'\n' | b'\r' | b'\t') { self.p += 1; }
    }
    fn parse(&mut self) -> Result<JVal, GltfError> {
        self.skip();
        let v = self.value()?;
        self.skip();
        if self.p != self.b.len() { return Err(GltfError::new(E_BAD_JSON, format!("trailing JSON at byte {}", self.p))); }
        Ok(v)
    }
    fn value(&mut self) -> Result<JVal, GltfError> {
        self.skip();
        if self.p >= self.b.len() { return Err(GltfError::new(E_BAD_JSON, "unexpected end of JSON")); }
        match self.b[self.p] {
            b'{' => self.object(),
            b'[' => self.array(),
            b'"' => Ok(JVal::Str(self.string()?)),
            b't' => { self.lit(b"true")?; Ok(JVal::Bool(true)) }
            b'f' => { self.lit(b"false")?; Ok(JVal::Bool(false)) }
            b'n' => { self.lit(b"null")?; Ok(JVal::Null) }
            _ => self.number(),
        }
    }
    fn lit(&mut self, s: &[u8]) -> Result<(), GltfError> {
        if self.p + s.len() <= self.b.len() && &self.b[self.p..self.p + s.len()] == s {
            self.p += s.len(); Ok(())
        } else {
            Err(GltfError::new(E_BAD_JSON, format!("bad JSON literal at byte {}", self.p)))
        }
    }
    fn object(&mut self) -> Result<JVal, GltfError> {
        self.p += 1;
        let mut m = BTreeMap::new();
        self.skip();
        if self.p < self.b.len() && self.b[self.p] == b'}' { self.p += 1; return Ok(JVal::Obj(m)); }
        loop {
            self.skip();
            if self.p >= self.b.len() || self.b[self.p] != b'"' { return Err(GltfError::new(E_BAD_JSON, format!("expected JSON key at byte {}", self.p))); }
            let k = self.string()?;
            self.skip();
            if self.p >= self.b.len() || self.b[self.p] != b':' { return Err(GltfError::new(E_BAD_JSON, format!("expected ':' at byte {}", self.p))); }
            self.p += 1;
            let v = self.value()?;
            m.insert(k, v);
            self.skip();
            if self.p >= self.b.len() { return Err(GltfError::new(E_BAD_JSON, "unterminated JSON object")); }
            match self.b[self.p] {
                b',' => { self.p += 1; }
                b'}' => { self.p += 1; return Ok(JVal::Obj(m)); }
                _ => return Err(GltfError::new(E_BAD_JSON, format!("expected ',' or '}}' at byte {}", self.p))),
            }
        }
    }
    fn array(&mut self) -> Result<JVal, GltfError> {
        self.p += 1;
        let mut a = Vec::new();
        self.skip();
        if self.p < self.b.len() && self.b[self.p] == b']' { self.p += 1; return Ok(JVal::Arr(a)); }
        loop {
            a.push(self.value()?);
            self.skip();
            if self.p >= self.b.len() { return Err(GltfError::new(E_BAD_JSON, "unterminated JSON array")); }
            match self.b[self.p] {
                b',' => { self.p += 1; }
                b']' => { self.p += 1; return Ok(JVal::Arr(a)); }
                _ => return Err(GltfError::new(E_BAD_JSON, format!("expected ',' or ']' at byte {}", self.p))),
            }
        }
    }
    fn string(&mut self) -> Result<String, GltfError> {
        self.p += 1;
        let mut s = String::new();
        while self.p < self.b.len() {
            let c = self.b[self.p];
            self.p += 1;
            match c {
                b'"' => return Ok(s),
                b'\\' => {
                    if self.p >= self.b.len() { return Err(GltfError::new(E_BAD_JSON, "bad JSON escape")); }
                    let e = self.b[self.p]; self.p += 1;
                    match e {
                        b'"' => s.push('"'), b'\\' => s.push('\\'), b'/' => s.push('/'),
                        b'b' => s.push('\u{8}'), b'f' => s.push('\u{c}'), b'n' => s.push('\n'),
                        b'r' => s.push('\r'), b't' => s.push('\t'),
                        b'u' => {
                            if self.p + 4 > self.b.len() { return Err(GltfError::new(E_BAD_JSON, "bad \\u escape")); }
                            let h = std::str::from_utf8(&self.b[self.p..self.p + 4]).map_err(|_| GltfError::new(E_BAD_JSON, "bad \\u escape"))?;
                            let cp = u32::from_str_radix(h, 16).map_err(|_| GltfError::new(E_BAD_JSON, "bad \\u escape"))?;
                            self.p += 4;
                            s.push(char::from_u32(cp).unwrap_or('?'));
                        }
                        _ => return Err(GltfError::new(E_BAD_JSON, "unknown JSON escape")),
                    }
                }
                _ => s.push(c as char),
            }
        }
        Err(GltfError::new(E_BAD_JSON, "unterminated JSON string"))
    }
    fn number(&mut self) -> Result<JVal, GltfError> {
        let st = self.p;
        while self.p < self.b.len() && matches!(self.b[self.p], b'-' | b'+' | b'.' | b'e' | b'E' | b'0'..=b'9') { self.p += 1; }
        let t = std::str::from_utf8(&self.b[st..self.p]).map_err(|_| GltfError::new(E_BAD_JSON, "bad number"))?;
        let n: f64 = t.parse().map_err(|_| GltfError::new(E_BAD_JSON, format!("bad JSON number at byte {}", st)))?;
        Ok(JVal::Num(n))
    }
}

fn parse_json(bytes: &[u8]) -> Result<JVal, GltfError> {
    JParser { b: bytes, p: 0 }.parse()
}

fn base64_decode(s: &str) -> Result<Vec<u8>, GltfError> {
    let mut out = Vec::new();
    let mut buf: u32 = 0;
    let mut bits: u32 = 0;
    for ch in s.bytes() {
        if ch.is_ascii_whitespace() { continue; }
        let v = match ch {
            b'A'..=b'Z' => ch - b'A',
            b'a'..=b'z' => ch - b'a' + 26,
            b'0'..=b'9' => ch - b'0' + 52,
            b'+' => 62,
            b'/' => 63,
            b'=' => continue,
            _ => return Err(GltfError::new(E_BAD_URI, format!("bad base64 byte 0x{:02x}", ch))),
        };
        buf = (buf << 6) | v as u32;
        bits += 6;
        if bits >= 8 {
            bits -= 8;
            out.push(((buf >> bits) & 0xFF) as u8);
        }
    }
    Ok(out)
}

fn data_uri_bytes(uri: &str) -> Result<Vec<u8>, GltfError> {
    let rest = uri.strip_prefix("data:").ok_or_else(|| GltfError::new(E_BAD_URI, "uri is not a data URI"))?;
    let comma = rest.find(',').ok_or_else(|| GltfError::new(E_BAD_URI, "data URI missing comma"))?;
    let meta = &rest[..comma];
    let payload = &rest[comma + 1..];
    if meta.ends_with(";base64") { base64_decode(payload) }
    else { Ok(payload.as_bytes().to_vec()) }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Node {
    pub name: String,
    pub parent: i32,
    pub mesh: i32,
    pub world: [f32; 16],
}

#[derive(Clone, Debug, PartialEq)]
pub struct Primitive {
    pub mesh: u32,
    pub material: i32,
    pub positions: Vec<[f32; 3]>,
    pub normals: Vec<[f32; 3]>,
    pub uvs: Vec<[f32; 2]>,
    pub joints: Vec<[u16; 4]>,
    pub weights: Vec<[u8; 4]>,
    pub indices: Vec<u32>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Material {
    pub name: String,
    pub base_color: [f32; 4],
    pub metallic: f32,
    pub roughness: f32,
    pub texture: i32,
    pub unlit: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Image {
    pub name: String,
    pub bytes: Vec<u8>,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Bone {
    pub name: String,
    pub node: i32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Clip {
    pub name: String,
    pub channels: u32,
    pub samplers: u32,
    pub duration: f32,
}

#[derive(Clone, Debug, PartialEq)]
pub struct GltfDoc {
    pub meshes: u32,
    pub nodes: Vec<Node>,
    pub primitives: Vec<Primitive>,
    pub materials: Vec<Material>,
    pub images: Vec<Image>,
    pub bones: Vec<Bone>,
    pub clips: Vec<Clip>,
}

impl GltfDoc {
    pub fn triangle_count(&self) -> u32 { self.primitives.iter().map(|p| (p.indices.len() / 3) as u32).sum() }
}

#[derive(Clone)]
struct BufView { offset: usize, len: usize, stride: Option<usize> }

fn as_f32_arr(v: &JVal, n: usize, code: &'static str, what: &str) -> Result<Vec<f32>, GltfError> {
    let a = v.as_arr().ok_or_else(|| GltfError::new(code, format!("{} must be an array", what)))?;
    if a.len() != n { return Err(GltfError::new(code, format!("{} must have {} numbers", what, n))); }
    let mut out = Vec::with_capacity(n);
    for x in a { out.push(x.as_f64().ok_or_else(|| GltfError::new(code, format!("{} has non-number", what)))? as f32); }
    Ok(out)
}

fn mat_identity() -> [f32; 16] {
    [1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0]
}
fn mat_mul(a: &[f32; 16], b: &[f32; 16]) -> [f32; 16] {
    let mut o = [0.0f32; 16];
    for c in 0..4 {
        for r in 0..4 {
            let mut s = 0.0f32;
            for k in 0..4 { s += a[k * 4 + r] * b[c * 4 + k]; }
            o[c * 4 + r] = s;
        }
    }
    o
}
fn node_local(n: &JVal) -> Result<[f32; 16], GltfError> {
    if let Some(m) = n.get("matrix") {
        let v = as_f32_arr(m, 16, E_BAD_JSON, "node matrix")?;
        let mut o = [0.0f32; 16];
        o.copy_from_slice(&v);
        return Ok(o);
    }
    let t = match n.get("translation") { Some(x) => as_f32_arr(x, 3, E_BAD_JSON, "translation")?, None => vec![0.0, 0.0, 0.0] };
    let r = match n.get("rotation") { Some(x) => as_f32_arr(x, 4, E_BAD_JSON, "rotation")?, None => vec![0.0, 0.0, 0.0, 1.0] };
    let s = match n.get("scale") { Some(x) => as_f32_arr(x, 3, E_BAD_JSON, "scale")?, None => vec![1.0, 1.0, 1.0] };
    let (x, y, z, w) = (r[0], r[1], r[2], r[3]);
    // rotation matrix (column-major), then scale columns, then translation column.
    let xx = x * x; let yy = y * y; let zz = z * z;
    let xy = x * y; let xz = x * z; let yz = y * z;
    let wx = w * x; let wy = w * y; let wz = w * z;
    let mut m = [
        1.0 - 2.0 * (yy + zz), 2.0 * (xy + wz), 2.0 * (xz - wy), 0.0,
        2.0 * (xy - wz), 1.0 - 2.0 * (xx + zz), 2.0 * (yz + wx), 0.0,
        2.0 * (xz + wy), 2.0 * (yz - wx), 1.0 - 2.0 * (xx + yy), 0.0,
        t[0], t[1], t[2], 1.0,
    ];
    for c in 0..3 { for row in 0..3 { m[c * 4 + row] *= s[c]; } }
    Ok(m)
}

/// O3 cache key helper: the external buffer and image file bytes that
/// `parse_gltf` reads (data: URIs and the GLB BIN chunk are already inside
/// `file_bytes`). Missing files are skipped; the real parse will error and
/// nothing is stored. Returned in deterministic buffers-then-images order.
pub fn cache_external_inputs(path: &str, file_bytes: &[u8]) -> (Vec<Vec<u8>>, Vec<Vec<u8>>) {
    let base_dir = std::path::Path::new(path).parent().unwrap_or_else(|| std::path::Path::new("."));
    let json_bytes: &[u8] = if file_bytes.len() >= 4 && &file_bytes[0..4] == b"glTF" {
        if file_bytes.len() < 12 { return (Vec::new(), Vec::new()); }
        let total = u32::from_le_bytes([file_bytes[8], file_bytes[9], file_bytes[10], file_bytes[11]]) as usize;
        let total = total.min(file_bytes.len());
        let mut p = 12usize;
        let mut json: Option<&[u8]> = None;
        while p + 8 <= total {
            let clen = u32::from_le_bytes([file_bytes[p], file_bytes[p + 1], file_bytes[p + 2], file_bytes[p + 3]]) as usize;
            let ctype = u32::from_le_bytes([file_bytes[p + 4], file_bytes[p + 5], file_bytes[p + 6], file_bytes[p + 7]]);
            p += 8;
            if p.checked_add(clen).is_none_or(|e| e > total) { break; }
            if ctype == 0x4E4F534A { json = Some(&file_bytes[p..p + clen]); }
            p += clen;
        }
        match json { Some(j) => j, None => return (Vec::new(), Vec::new()) }
    } else {
        file_bytes
    };
    let root = match parse_json(json_bytes) { Ok(r) => r, Err(_) => return (Vec::new(), Vec::new()) };
    let read_list = |key: &str| -> Vec<Vec<u8>> {
        let mut out = Vec::new();
        if let Some(arr) = root.get(key).and_then(|v| v.as_arr()) {
            for item in arr {
                if let Some(uri) = item.get("uri").and_then(|v| v.as_str()) {
                    if !uri.starts_with("data:") {
                        if let Ok(bytes) = std::fs::read(base_dir.join(uri)) {
                            out.push(bytes);
                        }
                    }
                }
            }
        }
        out
    };
    (read_list("buffers"), read_list("images"))
}

pub fn parse_gltf(path: &str, file_bytes: &[u8]) -> Result<GltfDoc, GltfError> {
    let base_dir = std::path::Path::new(path).parent().unwrap_or_else(|| std::path::Path::new("."));
    let is_glb = path.to_ascii_lowercase().ends_with(".glb");
    let (json_bytes, glb_bin): (Vec<u8>, Option<Vec<u8>>) = if is_glb && !(file_bytes.len() >= 4 && &file_bytes[0..4] == b"glTF") {
        return Err(GltfError::new(E_BAD_MAGIC, format!("bad glb magic {:?} at offset 0", &file_bytes[..file_bytes.len().min(4)])));
    } else if file_bytes.len() >= 4 && &file_bytes[0..4] == b"glTF" {
        if file_bytes.len() < 12 { return Err(GltfError::new(E_BAD_MAGIC, "glb header shorter than 12 bytes")); }
        let ver = u32::from_le_bytes([file_bytes[4], file_bytes[5], file_bytes[6], file_bytes[7]]);
        if ver != 2 { return Err(GltfError::new(E_BAD_VERSION, format!("glb version {} is not 2", ver))); }
        let total = u32::from_le_bytes([file_bytes[8], file_bytes[9], file_bytes[10], file_bytes[11]]) as usize;
        if total > file_bytes.len() { return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("glb length {} at offset 8 exceeds file {} bytes", total, file_bytes.len()))); }
        let mut p = 12usize;
        let mut json: Option<Vec<u8>> = None;
        let mut bin: Option<Vec<u8>> = None;
        while p < total {
            if p + 8 > total { return Err(GltfError::new(E_MISSING_CHUNK, format!("glb chunk header truncated at offset {}", p))); }
            let clen = u32::from_le_bytes([file_bytes[p], file_bytes[p + 1], file_bytes[p + 2], file_bytes[p + 3]]) as usize;
            let ctype = u32::from_le_bytes([file_bytes[p + 4], file_bytes[p + 5], file_bytes[p + 6], file_bytes[p + 7]]);
            p += 8;
            if p + clen > total || p + clen > file_bytes.len() {
                return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("glb chunk at offset {} length {} exceeds file", p - 8, clen)));
            }
            let data = &file_bytes[p..p + clen];
            if ctype == 0x4E4F534A { json = Some(data.to_vec()); }
            else if ctype == 0x004E4942 { bin = Some(data.to_vec()); }
            p += clen;
        }
        let j = json.ok_or_else(|| GltfError::new(E_MISSING_CHUNK, "glb has no JSON chunk at offset 12"))?;
        (j, bin)
    } else {
        (file_bytes.to_vec(), None)
    };
    let root = parse_json(&json_bytes)?;
    let asset_ver = root.get("asset").and_then(|a| a.get("version")).and_then(|v| v.as_str()).unwrap_or("");
    if !asset_ver.starts_with("2.") { return Err(GltfError::new(E_BAD_VERSION, format!("asset.version '{}' is not 2.0", asset_ver))); }

    // buffers
    let mut buffers: Vec<Vec<u8>> = Vec::new();
    if let Some(arr) = root.get("buffers").and_then(|v| v.as_arr()) {
        for (i, b) in arr.iter().enumerate() {
            let declared = b.get("byteLength").and_then(|v| v.as_usize()).ok_or_else(|| GltfError::new(E_TRUNCATED_BUFFER, format!("buffer {} missing byteLength", i)))?;
            let data = if let Some(uri) = b.get("uri").and_then(|v| v.as_str()) {
                if uri.starts_with("data:") { data_uri_bytes(uri)? }
                else {
                    let p = base_dir.join(uri);
                    std::fs::read(&p).map_err(|e| GltfError::new(E_BAD_URI, format!("buffer {} uri '{}': {}", i, uri, e)))?
                }
            } else if i == 0 {
                glb_bin.clone().ok_or_else(|| GltfError::new(E_TRUNCATED_BUFFER, format!("buffer {} has no bytes (no glb BIN chunk)", i)))?
            } else {
                return Err(GltfError::new(E_BAD_URI, format!("buffer {} has no uri", i)));
            };
            if data.len() < declared {
                return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("buffer {} byteLength {} exceeds decoded {} bytes at offset 0", i, declared, data.len())));
            }
            buffers.push(data);
        }
    }
    // bufferViews
    let mut views: Vec<BufView> = Vec::new();
    if let Some(arr) = root.get("bufferViews").and_then(|v| v.as_arr()) {
        for (i, v) in arr.iter().enumerate() {
            let bi = v.get("buffer").and_then(|x| x.as_usize()).unwrap_or(usize::MAX);
            if bi >= buffers.len() { return Err(GltfError::new(E_BAD_BUFFER_VIEW, format!("bufferView {} buffer index {} out of range", i, bi))); }
            let off = v.get("byteOffset").and_then(|x| x.as_usize()).unwrap_or(0);
            let len = v.get("byteLength").and_then(|x| x.as_usize()).ok_or_else(|| GltfError::new(E_BAD_BUFFER_VIEW, format!("bufferView {} missing byteLength", i)))?;
            if off.checked_add(len).is_none_or(|e| e > buffers[bi].len()) {
                return Err(GltfError::new(E_BAD_BUFFER_VIEW, format!("bufferView {} offset {} length {} exceeds buffer {} ({} bytes)", i, off, len, bi, buffers[bi].len())));
            }
            views.push(BufView { offset: off, len, stride: v.get("byteStride").and_then(|x| x.as_usize()) });
        }
    }
    // accessors
    #[derive(Clone)]
    struct Acc { view: usize, off: usize, comp: u32, ncomp: usize, count: usize, stride: usize, elem: usize }
    let mut accs: Vec<Acc> = Vec::new();
    if let Some(arr) = root.get("accessors").and_then(|v| v.as_arr()) {
        for (i, a) in arr.iter().enumerate() {
            if a.get("sparse").is_some() { return Err(GltfError::new(E_UNSUPPORTED_SPARSE, format!("accessor {} uses sparse storage (not supported in Slice 10)", i))); }
            let comp = a.get("componentType").and_then(|x| x.as_i64()).ok_or_else(|| GltfError::new(E_UNKNOWN_COMPONENT_TYPE, format!("accessor {} missing componentType", i)))?;
            let csz = match comp { 5120 | 5121 => 1usize, 5122 | 5123 => 2, 5125 | 5126 => 4, _ => return Err(GltfError::new(E_UNKNOWN_COMPONENT_TYPE, format!("accessor {} componentType {} is unknown", i, comp))) };
            let ty = a.get("type").and_then(|x| x.as_str()).ok_or_else(|| GltfError::new(E_BAD_ACCESSOR, format!("accessor {} missing type", i)))?;
            let ncomp = match ty { "SCALAR" => 1, "VEC2" => 2, "VEC3" => 3, "VEC4" => 4, "MAT2" => 4, "MAT3" => 9, "MAT4" => 16, _ => return Err(GltfError::new(E_BAD_ACCESSOR, format!("accessor {} type '{}' is unknown", i, ty))) };
            let count = a.get("count").and_then(|x| x.as_usize()).ok_or_else(|| GltfError::new(E_BAD_ACCESSOR, format!("accessor {} missing count", i)))?;
            let vi = a.get("bufferView").and_then(|x| x.as_usize()).unwrap_or(usize::MAX);
            if vi >= views.len() { return Err(GltfError::new(E_BAD_ACCESSOR, format!("accessor {} bufferView {} out of range", i, vi))); }
            let off = a.get("byteOffset").and_then(|x| x.as_usize()).unwrap_or(0);
            let elem = ncomp * csz;
            let stride = views[vi].stride.unwrap_or(elem);
            if count > 0 {
                let need = off.checked_add(stride.checked_mul(count - 1).and_then(|x| x.checked_add(elem)).ok_or_else(|| GltfError::new(E_BAD_ACCESSOR, format!("accessor {} range overflows at offset {}", i, off)))?).ok_or_else(|| GltfError::new(E_BAD_ACCESSOR, format!("accessor {} range overflows at offset {}", i, off)))?;
                if need > views[vi].len {
                    return Err(GltfError::new(E_BAD_ACCESSOR, format!("accessor {} offset {} needs {} bytes, bufferView {} has {}", i, off, need, vi, views[vi].len)));
                }
            }
            accs.push(Acc { view: vi, off, comp: comp as u32, ncomp, count, stride, elem });
        }
    }
    let read_comp = |acc: &Acc, idx: usize, comp_i: usize, buffers: &Vec<Vec<u8>>, views: &Vec<BufView>| -> f64 {
        let v = &views[acc.view];
        let base = v.offset + acc.off + idx * acc.stride + comp_i * match acc.comp { 5120 | 5121 => 1, 5122 | 5123 => 2, _ => 4 };
        let b = &buffers[0]; // placeholder; replaced below by closure arg
        let _ = b;
        let _ = base;
        0.0
    };
    let _ = read_comp;
    let read_val = |acc: &Acc, idx: usize, ci: usize, buffers: &Vec<Vec<u8>>, views: &Vec<BufView>, bi: usize| -> f64 {
        let v = &views[acc.view];
        let csz = match acc.comp { 5120 | 5121 => 1usize, 5122 | 5123 => 2, _ => 4 };
        let base = v.offset + acc.off + idx * acc.stride + ci * csz;
        let b = &buffers[bi];
        match acc.comp {
            5120 => b[base] as i8 as f64,
            5121 => b[base] as f64,
            5122 => i16::from_le_bytes([b[base], b[base + 1]]) as f64,
            5123 => u16::from_le_bytes([b[base], b[base + 1]]) as f64,
            5125 => u32::from_le_bytes([b[base], b[base + 1], b[base + 2], b[base + 3]]) as f64,
            5126 => f32::from_le_bytes([b[base], b[base + 1], b[base + 2], b[base + 3]]) as f64,
            _ => 0.0,
        }
    };
    // need buffer index per accessor
    let view_buf: Vec<usize> = root.get("bufferViews").and_then(|v| v.as_arr()).map(|arr| arr.iter().map(|v| v.get("buffer").and_then(|x| x.as_usize()).unwrap_or(0)).collect()).unwrap_or_default();
    let acc_buf = |acc: &Acc| -> usize { *view_buf.get(acc.view).unwrap_or(&0) };

    // images
    let mut images: Vec<Image> = Vec::new();
    if let Some(arr) = root.get("images").and_then(|v| v.as_arr()) {
        for (i, im) in arr.iter().enumerate() {
            let name = im.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
            let bytes = if let Some(uri) = im.get("uri").and_then(|x| x.as_str()) {
                if uri.starts_with("data:") { data_uri_bytes(uri)? }
                else { std::fs::read(base_dir.join(uri)).map_err(|e| GltfError::new(E_BAD_URI, format!("image {} uri '{}': {}", i, uri, e)))? }
            } else if let Some(vi) = im.get("bufferView").and_then(|x| x.as_usize()) {
                if vi >= views.len() { return Err(GltfError::new(E_BAD_REF, format!("image {} bufferView {} out of range", i, vi))); }
                let v = &views[vi];
                let bi = *view_buf.get(vi).unwrap_or(&0);
                buffers[bi][v.offset..v.offset + v.len].to_vec()
            } else {
                return Err(GltfError::new(E_BAD_URI, format!("image {} has neither uri nor bufferView", i)));
            };
            images.push(Image { name, bytes });
        }
    }
    // textures -> image sources
    let mut texture_src: Vec<i32> = Vec::new();
    if let Some(arr) = root.get("textures").and_then(|v| v.as_arr()) {
        for t in arr { texture_src.push(t.get("source").and_then(|x| x.as_i64()).unwrap_or(-1) as i32); }
    }
    // materials
    let mut materials: Vec<Material> = Vec::new();
    if let Some(arr) = root.get("materials").and_then(|v| v.as_arr()) {
        for (i, m) in arr.iter().enumerate() {
            let name = m.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
            let pbr = m.get("pbrMetallicRoughness");
            let base_color = if let Some(v) = pbr.and_then(|p| p.get("baseColorFactor")) {
                let b = as_f32_arr(v, 4, E_BAD_JSON, "baseColorFactor")?;
                [b[0], b[1], b[2], b[3]]
            } else { [1.0, 1.0, 1.0, 1.0] };
            let metallic = pbr.and_then(|p| p.get("metallicFactor")).and_then(|x| x.as_f64()).unwrap_or(1.0) as f32;
            let roughness = pbr.and_then(|p| p.get("roughnessFactor")).and_then(|x| x.as_f64()).unwrap_or(1.0) as f32;
            let texture = if let Some(ti) = pbr.and_then(|p| p.get("baseColorTexture")).and_then(|t| t.get("index")).and_then(|x| x.as_usize()) {
                if ti >= texture_src.len() { return Err(GltfError::new(E_BAD_REF, format!("material {} baseColorTexture index {} out of range", i, ti))); }
                let src = texture_src[ti];
                if src < 0 || src as usize >= images.len() { return Err(GltfError::new(E_BAD_REF, format!("material {} texture {} source {} out of range", i, ti, src))); }
                src
            } else { -1 };
            let unlit = m.get("extensions").and_then(|e| e.get("KHR_materials_unlit")).is_some();
            materials.push(Material { name, base_color, metallic, roughness, texture, unlit });
        }
    }
    // meshes / primitives
    let mut primitives: Vec<Primitive> = Vec::new();
    let mut mesh_count: u32 = 0;
    if let Some(arr) = root.get("meshes").and_then(|v| v.as_arr()) {
        mesh_count = arr.len() as u32;
        for (mi, mesh) in arr.iter().enumerate() {
            let prims = mesh.get("primitives").and_then(|v| v.as_arr()).ok_or_else(|| GltfError::new(E_BAD_REF, format!("mesh {} has no primitives", mi)))?;
            for (pi, prim) in prims.iter().enumerate() {
                let mode = prim.get("mode").and_then(|x| x.as_i64()).unwrap_or(4);
                if mode != 4 { return Err(GltfError::new(E_UNSUPPORTED_MODE, format!("mesh {} primitive {} mode {} is not TRIANGLES (4)", mi, pi, mode))); }
                let idx_acc = prim.get("indices").and_then(|x| x.as_usize()).ok_or_else(|| GltfError::new(E_UNSUPPORTED_MODE, format!("mesh {} primitive {} is not indexed", mi, pi)))?;
                if idx_acc >= accs.len() { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} indices accessor {} out of range", mi, pi, idx_acc))); }
                let ia = &accs[idx_acc];
                if ia.ncomp != 1 || !matches!(ia.comp, 5121 | 5123 | 5125) {
                    return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} index accessor {} must be SCALAR unsigned", mi, pi, idx_acc)));
                }
                let attrs = prim.get("attributes").and_then(|x| x.as_obj()).ok_or_else(|| GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} missing attributes", mi, pi)))?;
                let pos_acc = attrs.get("POSITION").and_then(|x| x.as_usize()).ok_or_else(|| GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} missing POSITION", mi, pi)))?;
                if pos_acc >= accs.len() { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} POSITION accessor {} out of range", mi, pi, pos_acc))); }
                let pa = &accs[pos_acc];
                if pa.ncomp != 3 { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} POSITION accessor {} is not VEC3", mi, pi, pos_acc))); }
                let vcount = pa.count;
                let ib = acc_buf(ia);
                let pb = acc_buf(pa);
                let mut positions = Vec::with_capacity(vcount);
                for vi in 0..vcount {
                    let x = read_val(pa, vi, 0, &buffers, &views, pb) as f32;
                    let y = read_val(pa, vi, 1, &buffers, &views, pb) as f32;
                    let z = read_val(pa, vi, 2, &buffers, &views, pb) as f32;
                    positions.push([x, y, z]);
                }
                let mut normals = vec![[0.0f32, 0.0, 1.0]; vcount];
                if let Some(ni) = attrs.get("NORMAL").and_then(|x| x.as_usize()) {
                    if ni >= accs.len() { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} NORMAL accessor {} out of range", mi, pi, ni))); }
                    let na = &accs[ni];
                    if na.count != vcount || na.ncomp != 3 { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} NORMAL accessor {} shape mismatch", mi, pi, ni))); }
                    let nb = acc_buf(na);
                    for vi in 0..vcount {
                        normals[vi] = [read_val(na, vi, 0, &buffers, &views, nb) as f32, read_val(na, vi, 1, &buffers, &views, nb) as f32, read_val(na, vi, 2, &buffers, &views, nb) as f32];
                    }
                }
                let mut uvs = vec![[0.0f32, 0.0]; vcount];
                if let Some(ui) = attrs.get("TEXCOORD_0").and_then(|x| x.as_usize()) {
                    if ui >= accs.len() { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} TEXCOORD_0 accessor {} out of range", mi, pi, ui))); }
                    let ua = &accs[ui];
                    if ua.count != vcount || ua.ncomp != 2 { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} TEXCOORD_0 accessor {} shape mismatch", mi, pi, ui))); }
                    let ub = acc_buf(ua);
                    for vi in 0..vcount {
                        uvs[vi] = [read_val(ua, vi, 0, &buffers, &views, ub) as f32, read_val(ua, vi, 1, &buffers, &views, ub) as f32];
                    }
                }
                let mut joints = vec![[0u16; 4]; vcount];
                if let Some(ji) = attrs.get("JOINTS_0").and_then(|x| x.as_usize()) {
                    if ji >= accs.len() { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} JOINTS_0 accessor {} out of range", mi, pi, ji))); }
                    let ja = &accs[ji];
                    if ja.count != vcount || ja.ncomp != 4 { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} JOINTS_0 accessor {} shape mismatch", mi, pi, ji))); }
                    let jb = acc_buf(ja);
                    for vi in 0..vcount {
                        for k in 0..4 { joints[vi][k] = (read_val(ja, vi, k, &buffers, &views, jb) as i64).clamp(0, 65535) as u16; }
                    }
                }
                let mut weights = vec![[0u8; 4]; vcount];
                if let Some(wi) = attrs.get("WEIGHTS_0").and_then(|x| x.as_usize()) {
                    if wi >= accs.len() { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} WEIGHTS_0 accessor {} out of range", mi, pi, wi))); }
                    let wa = &accs[wi];
                    if wa.count != vcount || wa.ncomp != 4 { return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} WEIGHTS_0 accessor {} shape mismatch", mi, pi, wi))); }
                    let wb = acc_buf(wa);
                    let norm = prim.get("attributes").and_then(|_| None::<bool>).unwrap_or(false);
                    let _ = norm;
                    let normalized = root.get("accessors").and_then(|v| v.as_arr()).and_then(|a| a.get(wi)).and_then(|a| a.get("normalized")).and_then(|x| x.as_bool()).unwrap_or(false);
                    let div = if normalized { match wa.comp { 5121 => 255.0, 5123 => 65535.0, _ => 1.0 } } else { 1.0 };
                    for vi in 0..vcount {
                        let mut w = [0.0f64; 4];
                        let mut sum = 0.0;
                        for k in 0..4 { w[k] = (read_val(wa, vi, k, &buffers, &views, wb) / div).max(0.0); sum += w[k]; }
                        if sum > 0.0 {
                            let mut raw = [0u32; 4];
                            let mut acc = 0u32;
                            for k in 0..4 { raw[k] = (w[k] / sum * 255.0).round() as u32; acc += raw[k]; }
                            let mut best = 0usize;
                            for k in 1..4 { if raw[k] > raw[best] { best = k; } }
                            if acc != 255 { raw[best] = (raw[best] as i64 + 255i64 - acc as i64).clamp(0, 255) as u32; }
                            for k in 0..4 { weights[vi][k] = raw[k].min(255) as u8; }
                        }
                    }
                }
                let mut indices = Vec::with_capacity(ia.count);
                for ii in 0..ia.count {
                    let v = read_val(ia, ii, 0, &buffers, &views, ib) as i64;
                    if v < 0 || v as usize >= vcount {
                        return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} index {} = {} out of range at offset {}", mi, pi, ii, v, ia.off)));
                    }
                    indices.push(v as u32);
                }
                if indices.len() % 3 != 0 {
                    return Err(GltfError::new(E_BAD_ACCESSOR, format!("mesh {} primitive {} index count {} is not a multiple of 3", mi, pi, indices.len())));
                }
                let material = prim.get("material").and_then(|x| x.as_i64()).unwrap_or(-1) as i32;
                if material >= 0 && material as usize >= materials.len() {
                    return Err(GltfError::new(E_BAD_REF, format!("mesh {} primitive {} material {} out of range", mi, pi, material)));
                }
                primitives.push(Primitive { mesh: mi as u32, material, positions, normals, uvs, joints, weights, indices });
            }
        }
    }
    // nodes
    let mut nodes: Vec<Node> = Vec::new();
    let mut raw_nodes: Vec<&JVal> = Vec::new();
    if let Some(arr) = root.get("nodes").and_then(|v| v.as_arr()) {
        for n in arr { raw_nodes.push(n); }
    }
    let n = raw_nodes.len();
    let mut parent = vec![-1i32; n];
    let mut children: Vec<Vec<usize>> = vec![Vec::new(); n];
    for (i, nd) in raw_nodes.iter().enumerate() {
        if let Some(ch) = nd.get("children").and_then(|v| v.as_arr()) {
            for c in ch {
                let ci = c.as_usize().ok_or_else(|| GltfError::new(E_BAD_REF, format!("node {} has bad child index", i)))?;
                if ci >= n { return Err(GltfError::new(E_BAD_REF, format!("node {} child {} out of range", i, ci))); }
                if parent[ci] != -1 { return Err(GltfError::new(E_BAD_REF, format!("node {} has multiple parents", ci))); }
                parent[ci] = i as i32;
                children[i].push(ci);
            }
        }
    }
    fn world_of(i: usize, raw: &Vec<&JVal>, parent: &Vec<i32>, memo: &mut Vec<Option<[f32; 16]>>, depth: usize) -> Result<[f32; 16], GltfError> {
        if depth > 256 { return Err(GltfError::new(E_BAD_REF, format!("node {} parent chain cycles", i))); }
        if let Some(m) = memo[i] { return Ok(m); }
        let local = node_local(raw[i])?;
        let w = if parent[i] < 0 { local } else {
            let pm = world_of(parent[i] as usize, raw, parent, memo, depth + 1)?;
            mat_mul(&pm, &local)
        };
        memo[i] = Some(w);
        Ok(w)
    }
    let mut memo: Vec<Option<[f32; 16]>> = vec![None; n];
    for (i, nd) in raw_nodes.iter().enumerate() {
        let w = world_of(i, &raw_nodes, &parent, &mut memo, 0)?;
        let name = nd.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
        let mesh = nd.get("mesh").and_then(|x| x.as_i64()).unwrap_or(-1) as i32;
        if mesh >= 0 && mesh as u32 >= mesh_count { return Err(GltfError::new(E_BAD_REF, format!("node {} mesh {} out of range", i, mesh))); }
        nodes.push(Node { name, parent: parent[i], mesh, world: w });
    }
    // skins -> bones (reuse existing .lilaskel semantics: names + node refs)
    let mut bones: Vec<Bone> = Vec::new();
    if let Some(arr) = root.get("skins").and_then(|v| v.as_arr()) {
        let mut seen: HashMap<i32, bool> = HashMap::new();
        for sk in arr {
            if let Some(js) = sk.get("joints").and_then(|v| v.as_arr()) {
                for j in js {
                    let ni = j.as_i64().unwrap_or(-1) as i32;
                    if ni < 0 || ni as usize >= nodes.len() { return Err(GltfError::new(E_BAD_REF, format!("skin joint node {} out of range", ni))); }
                    if seen.insert(ni, true).is_none() {
                        let nm = if nodes[ni as usize].name.is_empty() { format!("joint_{}", ni) } else { nodes[ni as usize].name.clone() };
                        bones.push(Bone { name: nm, node: ni });
                    }
                }
            }
        }
    }
    // animations -> clip stubs (name, channel/sampler counts, max input time)
    let mut clips: Vec<Clip> = Vec::new();
    if let Some(arr) = root.get("animations").and_then(|v| v.as_arr()) {
        for (ai, an) in arr.iter().enumerate() {
            let name = an.get("name").and_then(|x| x.as_str()).unwrap_or("").to_string();
            let ch = an.get("channels").and_then(|v| v.as_arr()).map(|a| a.len()).unwrap_or(0) as u32;
            let sm = an.get("samplers").and_then(|v| v.as_arr()).map(|a| a.len()).unwrap_or(0) as u32;
            let mut duration = 0.0f32;
            if let Some(sa) = an.get("samplers").and_then(|v| v.as_arr()) {
                for s in sa {
                    if let Some(ii) = s.get("input").and_then(|x| x.as_usize()) {
                        if ii < accs.len() {
                            let a = &accs[ii];
                            let b = acc_buf(a);
                            for k in 0..a.count {
                                let t = read_val(a, k, 0, &buffers, &views, b) as f32;
                                if t > duration { duration = t; }
                            }
                        } else {
                            return Err(GltfError::new(E_BAD_ACCESSOR, format!("animation {} sampler input accessor {} out of range", ai, ii)));
                        }
                    }
                }
            }
            clips.push(Clip { name, channels: ch, samplers: sm, duration });
        }
    }
    Ok(GltfDoc { meshes: mesh_count, nodes, primitives, materials, images, bones, clips })
}

// ---- .lilamesh binary ----
pub fn write_lilamesh(doc: &GltfDoc) -> Vec<u8> {
    let mut o = Vec::new();
    o.extend_from_slice(b"LMSH");
    let u32w = |o: &mut Vec<u8>, v: u32| o.extend_from_slice(&v.to_le_bytes());
    let i32w = |o: &mut Vec<u8>, v: i32| o.extend_from_slice(&v.to_le_bytes());
    let f32w = |o: &mut Vec<u8>, v: f32| o.extend_from_slice(&v.to_le_bytes());
    u32w(&mut o, 1);
    u32w(&mut o, doc.nodes.len() as u32);
    u32w(&mut o, doc.meshes);
    u32w(&mut o, doc.primitives.len() as u32);
    u32w(&mut o, doc.triangle_count());
    u32w(&mut o, doc.materials.len() as u32);
    u32w(&mut o, doc.images.len() as u32);
    u32w(&mut o, doc.bones.len() as u32);
    u32w(&mut o, doc.clips.len() as u32);
    for n in &doc.nodes {
        i32w(&mut o, n.parent);
        i32w(&mut o, n.mesh);
        u32w(&mut o, n.name.len() as u32);
        o.extend_from_slice(n.name.as_bytes());
        for v in n.world { f32w(&mut o, v); }
    }
    for p in &doc.primitives {
        u32w(&mut o, p.mesh);
        i32w(&mut o, p.material);
        u32w(&mut o, p.positions.len() as u32);
        u32w(&mut o, p.indices.len() as u32);
        for v in &p.positions { for x in v { f32w(&mut o, *x); } }
        for v in &p.normals { for x in v { f32w(&mut o, *x); } }
        for v in &p.uvs { for x in v { f32w(&mut o, *x); } }
        for v in &p.joints { for x in v { o.extend_from_slice(&x.to_le_bytes()); } }
        for v in &p.weights { o.extend_from_slice(v); }
        for x in &p.indices { u32w(&mut o, *x); }
    }
    for m in &doc.materials {
        for x in m.base_color { f32w(&mut o, x); }
        f32w(&mut o, m.metallic);
        f32w(&mut o, m.roughness);
        i32w(&mut o, m.texture);
        o.push(if m.unlit { 1 } else { 0 });
        u32w(&mut o, m.name.len() as u32);
        o.extend_from_slice(m.name.as_bytes());
    }
    for im in &doc.images {
        u32w(&mut o, im.bytes.len() as u32);
        o.extend_from_slice(&im.bytes);
    }
    for b in &doc.bones {
        u32w(&mut o, b.name.len() as u32);
        o.extend_from_slice(b.name.as_bytes());
        i32w(&mut o, b.node);
    }
    for c in &doc.clips {
        u32w(&mut o, c.name.len() as u32);
        o.extend_from_slice(c.name.as_bytes());
        u32w(&mut o, c.channels);
        u32w(&mut o, c.samplers);
        f32w(&mut o, c.duration);
    }
    o
}

fn rd_u32(b: &[u8], p: &mut usize) -> Result<u32, GltfError> {
    if *p + 4 > b.len() { return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("truncated .lilamesh at offset {}", *p))); }
    let v = u32::from_le_bytes([b[*p], b[*p + 1], b[*p + 2], b[*p + 3]]); *p += 4; Ok(v)
}
fn rd_f32(b: &[u8], p: &mut usize) -> Result<f32, GltfError> { Ok(f32::from_bits(rd_u32(b, p)?)) }

pub fn read_lilamesh(bytes: &[u8]) -> Result<GltfDoc, GltfError> {
    if bytes.len() < 40 || &bytes[0..4] != b"LMSH" { return Err(GltfError::new(E_BAD_MAGIC, "not a .lilamesh file (missing LMSH magic at offset 0)")); }
    let mut p = 4usize;
    let ver = rd_u32(bytes, &mut p)?;
    if ver != 1 { return Err(GltfError::new(E_BAD_VERSION, format!(".lilamesh version {} is not 1", ver))); }
    let nn = rd_u32(bytes, &mut p)? as usize;
    let meshes = rd_u32(bytes, &mut p)?;
    let np = rd_u32(bytes, &mut p)? as usize;
    let _tris = rd_u32(bytes, &mut p)?;
    let nm = rd_u32(bytes, &mut p)? as usize;
    let ni = rd_u32(bytes, &mut p)? as usize;
    let nb = rd_u32(bytes, &mut p)? as usize;
    let nc = rd_u32(bytes, &mut p)? as usize;
    let mut nodes = Vec::with_capacity(nn);
    for _ in 0..nn {
        let parent = rd_u32(bytes, &mut p)? as i32;
        let mesh = rd_u32(bytes, &mut p)? as i32;
        let nl = rd_u32(bytes, &mut p)? as usize;
        if p + nl > bytes.len() { return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("truncated node name at offset {}", p))); }
        let name = String::from_utf8_lossy(&bytes[p..p + nl]).to_string(); p += nl;
        let mut world = [0.0f32; 16];
        for x in world.iter_mut() { *x = rd_f32(bytes, &mut p)?; }
        nodes.push(Node { name, parent, mesh, world });
    }
    let mut primitives = Vec::with_capacity(np);
    for _ in 0..np {
        let mesh = rd_u32(bytes, &mut p)?;
        let material = rd_u32(bytes, &mut p)? as i32;
        let vc = rd_u32(bytes, &mut p)? as usize;
        let ic = rd_u32(bytes, &mut p)? as usize;
        let mut positions = Vec::with_capacity(vc);
        for _ in 0..vc { positions.push([rd_f32(bytes, &mut p)?, rd_f32(bytes, &mut p)?, rd_f32(bytes, &mut p)?]); }
        let mut normals = Vec::with_capacity(vc);
        for _ in 0..vc { normals.push([rd_f32(bytes, &mut p)?, rd_f32(bytes, &mut p)?, rd_f32(bytes, &mut p)?]); }
        let mut uvs = Vec::with_capacity(vc);
        for _ in 0..vc { uvs.push([rd_f32(bytes, &mut p)?, rd_f32(bytes, &mut p)?]); }
        let mut joints = Vec::with_capacity(vc);
        for _ in 0..vc {
            if p + 8 > bytes.len() { return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("truncated joints at offset {}", p))); }
            let mut j = [0u16; 4];
            for k in 0..4 { j[k] = u16::from_le_bytes([bytes[p], bytes[p + 1]]); p += 2; }
            joints.push(j);
        }
        let mut weights = Vec::with_capacity(vc);
        for _ in 0..vc {
            if p + 4 > bytes.len() { return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("truncated weights at offset {}", p))); }
            weights.push([bytes[p], bytes[p + 1], bytes[p + 2], bytes[p + 3]]); p += 4;
        }
        let mut indices = Vec::with_capacity(ic);
        for _ in 0..ic { indices.push(rd_u32(bytes, &mut p)?); }
        primitives.push(Primitive { mesh, material, positions, normals, uvs, joints, weights, indices });
    }
    let mut materials = Vec::with_capacity(nm);
    for _ in 0..nm {
        let base_color = [rd_f32(bytes, &mut p)?, rd_f32(bytes, &mut p)?, rd_f32(bytes, &mut p)?, rd_f32(bytes, &mut p)?];
        let metallic = rd_f32(bytes, &mut p)?;
        let roughness = rd_f32(bytes, &mut p)?;
        let texture = rd_u32(bytes, &mut p)? as i32;
        if p + 1 > bytes.len() { return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("truncated material at offset {}", p))); }
        let unlit = bytes[p] != 0; p += 1;
        let nl = rd_u32(bytes, &mut p)? as usize;
        if p + nl > bytes.len() { return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("truncated material name at offset {}", p))); }
        let name = String::from_utf8_lossy(&bytes[p..p + nl]).to_string(); p += nl;
        materials.push(Material { name, base_color, metallic, roughness, texture, unlit });
    }
    let mut images = Vec::with_capacity(ni);
    for _ in 0..ni {
        let len = rd_u32(bytes, &mut p)? as usize;
        if p + len > bytes.len() { return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("truncated image bytes at offset {}", p))); }
        images.push(Image { name: String::new(), bytes: bytes[p..p + len].to_vec() }); p += len;
    }
    let mut bones = Vec::with_capacity(nb);
    for _ in 0..nb {
        let nl = rd_u32(bytes, &mut p)? as usize;
        if p + nl > bytes.len() { return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("truncated bone name at offset {}", p))); }
        let name = String::from_utf8_lossy(&bytes[p..p + nl]).to_string(); p += nl;
        let node = rd_u32(bytes, &mut p)? as i32;
        bones.push(Bone { name, node });
    }
    let mut clips = Vec::with_capacity(nc);
    for _ in 0..nc {
        let nl = rd_u32(bytes, &mut p)? as usize;
        if p + nl > bytes.len() { return Err(GltfError::new(E_TRUNCATED_BUFFER, format!("truncated clip name at offset {}", p))); }
        let name = String::from_utf8_lossy(&bytes[p..p + nl]).to_string(); p += nl;
        let channels = rd_u32(bytes, &mut p)?;
        let samplers = rd_u32(bytes, &mut p)?;
        let duration = rd_f32(bytes, &mut p)?;
        clips.push(Clip { name, channels, samplers, duration });
    }
    Ok(GltfDoc { meshes, nodes, primitives, materials, images, bones, clips })
}

pub fn dump_lilamesh(doc: &GltfDoc) -> String {
    let mut o = String::new();
    o.push_str(&format!("nodes={}\n", doc.nodes.len()));
    o.push_str(&format!("meshes={}\n", doc.meshes));
    o.push_str(&format!("primitives={}\n", doc.primitives.len()));
    o.push_str(&format!("triangles={}\n", doc.triangle_count()));
    o.push_str(&format!("materials={}\n", doc.materials.len()));
    o.push_str(&format!("images={}\n", doc.images.len()));
    o.push_str(&format!("bones={}\n", doc.bones.len()));
    o.push_str(&format!("clips={}\n", doc.clips.len()));
    for (i, n) in doc.nodes.iter().enumerate() {
        o.push_str(&format!(
            "node {} name=\"{}\" parent={} mesh={} world_t=({:.4},{:.4},{:.4})\n",
            i, n.name, n.parent, n.mesh, n.world[12], n.world[13], n.world[14]
        ));
    }
    for (i, m) in doc.materials.iter().enumerate() {
        o.push_str(&format!(
            "material {} name=\"{}\" base=({:.3},{:.3},{:.3},{:.3}) metallic={:.3} roughness={:.3} texture={} unlit={}\n",
            i, m.name, m.base_color[0], m.base_color[1], m.base_color[2], m.base_color[3], m.metallic, m.roughness, m.texture, if m.unlit { 1 } else { 0 }
        ));
    }
    o
}

/// Lower a baked .lilamesh into ordinary LILA hidden arrays + __gltf_init.
pub fn lower_snippet(doc: &GltfDoc) -> String {
    let mut data: Vec<f32> = Vec::new();
    data.push(doc.nodes.len() as f32);
    data.push(doc.meshes as f32);
    data.push(doc.primitives.len() as f32);
    data.push(doc.triangle_count() as f32);
    data.push(doc.materials.len() as f32);
    data.push(doc.images.len() as f32);
    data.push(doc.bones.len() as f32);
    data.push(doc.clips.len() as f32);
    for n in &doc.nodes {
        data.push(n.parent as f32);
        data.push(n.mesh as f32);
        for v in n.world { data.push(v); }
    }
    for p in &doc.primitives {
        data.push(p.mesh as f32);
        data.push(p.material as f32);
        data.push(p.positions.len() as f32);
        data.push(p.indices.len() as f32);
        for v in &p.positions { for x in v { data.push(*x); } }
        for v in &p.normals { for x in v { data.push(*x); } }
        for v in &p.uvs { for x in v { data.push(*x); } }
        for v in &p.joints { for x in v { data.push(*x as f32); } }
        for v in &p.weights { for x in v { data.push(*x as f32); } }
        for x in &p.indices { data.push(*x as f32); }
    }
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from the baked .lilamesh — do not edit.\n");
    out.push_str("global {\n");
    out.push_str(&format!("  arr f32[{}] __gltf_data\n", data.len().max(8)));
    out.push_str("  arr f32[32] __gltf_state\n");
    out.push_str("}\n");
    out.push_str("fn __gltf_init() {\n");
    for (i, v) in data.iter().enumerate() {
        let lit = if v.fract() == 0.0 && v.abs() < 1.0e9 { format!("{:.1}f", v) } else { format!("{:?}f", v) };
        out.push_str(&format!("  __gltf_data[{}] = {};\n", i, lit));
    }
    out.push_str("  let gltf_ok = gltf_load(__gltf_data, __gltf_state);\n");
    out.push_str("  let gltf_keep = gltf_ok;\n");
    out.push_str("}\n");
    out
}
