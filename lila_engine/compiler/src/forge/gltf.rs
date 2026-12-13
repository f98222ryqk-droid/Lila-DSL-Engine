//! ============================================================================
//! FORGE — glTF 2.0 core-profile importer (v46, P26.2): the second mesh door
//! ============================================================================
//!
//! THE P26 CONTENT-PIPELINE FRONT DOOR. Until v46 a mesh entered LILA through
//! exactly one door — Wavefront OBJ text (`mesh ball from "sphere.obj"` for
//! the cartridge arrays, `mesh Ball = art/ball.obj` for the FGM1 forgepack
//! section). The audit's content-pipeline phase opens the industry door:
//! glTF, the format every DCC exports, imported by a hand-written core-
//! profile reader so the zero-dependency posture is preserved (no vendored
//! JSON/graph-of-libraries — the same rule FORGE applies to QOI/PGX1/WAV).
//!
//! WHAT THIS MODULE OWNS: decode only. It reads .gltf (JSON + external or
//! data-URI buffers) and .glb (the binary container: 12-byte header, JSON
//! chunk, BIN chunk), validates accessors/bufferViews against the buffers
//! they claim to slice, and produces `GltfGeometry` — positions (f32, the
//! spec's payload width), normals, one UV set, triangle indices, plus
//! `notes` for everything the engine's mesh contract cannot represent.
//! The CONSUMERS stay untouched:
//!   * forge/mesh.rs turns GltfGeometry into `MeshIn` and the existing
//!     weld -> quantize -> reorder -> meshlet -> LOD ladder -> FGM1 emit
//!     chain runs UNCHANGED (the rung's PROOF character: same geometry
//!     through both doors must forge BYTE-IDENTICAL sections);
//!   * synth.rs turns GltfGeometry into the Q24.8 triangle soup for the
//!     baked cold-data trailer — its own f64 OBJ parser is untouched
//!     (goldens: every existing .obj cart must build bit-identically).
//!
//! THE LOUD CONTRACT (the measure-never-assume law, applied to import):
//! anything the pipeline cannot represent FAIRES a named diagnostic at
//! build time instead of silently degrading the asset:
//!   * skins (JOINTS_0/WEIGHTS_0) and morph targets at the STATIC forge
//!     door — rejected by name (the cartridge path is their consumer since
//!     v47/v57; the forge door imports static geometry for the hosts);
//!   * sparse accessors, KHR extensionsRequired, non-f32 position/normal/
//!     uv accessors, non-unsigned or strided indices, mode != TRIANGLES —
//!     each its own named error;
//!   * multi-mesh files without a selector — rejected by name listing the
//!     meshes (1 path = 1 entity; since v58 a declared path may carry a
//!     `#mesh-name` selector — `mesh x from "file.gltf#wing"` — picking
//!     ONE mesh by its exact `name` member; a selector that matches two
//!     same-named meshes fires too), never a silent "first one wins";
//!   * v60: the morph weights ANIMATION channel lands as the clip's
//!     weight track (both cartridge doors — the rig and the static morph
//!     form); the loud contract rides the clips decode: a weights channel
//!     on a mesh-less node fires, one on the landed morph-less mesh
//!     fires, two in a clip fire, and the output count is the spec's own
//!     MUST (keys x targets, SCALAR);
//!   * vertex COLOR_0 and material references — noted (dropped geometry is
//!     an error; dropped decoration is a REPORT line the build can review).
//!
//! Byte-identity discipline between the doors: OBJ parses decimal text to
//! f32; glTF carries f32 by spec. The two-door gate therefore uses
//! fixtures whose coordinates are exactly representable in f32 (integers
//! and dyadic fractions), where text->f32 == bytes->f32 structurally —
//! identity by construction, not by luck.


// ============================================================================
// JSON — a minimal strict reader (the glTF container is JSON; the engine
// builds one itself rather than vendoring a parser, per the audit rule)
// ============================================================================

#[derive(Debug, Clone, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    Num(f64),
    Str(String),
    Arr(Vec<Json>),
    Obj(Vec<(String, Json)>),
}

impl Json {
    /// object member by key (None if not an object / key absent)
    pub fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Obj(pairs) => pairs.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }
    pub fn as_str(&self) -> Option<&str> {
        match self {
            Json::Str(s) => Some(s),
            _ => None,
        }
    }
    pub fn as_f64(&self) -> Option<f64> {
        match self {
            Json::Num(n) => Some(*n),
            _ => None,
        }
    }
    pub fn as_u32(&self) -> Option<u32> {
        match self {
            Json::Num(n) if *n >= 0.0 && *n <= u32::MAX as f64 && n.fract() == 0.0 => {
                Some(*n as u32)
            }
            _ => None,
        }
    }
    pub fn as_arr(&self) -> Option<&[Json]> {
        match self {
            Json::Arr(v) => Some(v),
            _ => None,
        }
    }
    pub fn is_obj(&self) -> bool {
        matches!(self, Json::Obj(_))
    }
}

/// Parse a JSON document. Strict: rejects trailing garbage, duplicate keys,
/// control characters in strings, lone surrogates, and nesting deeper than
/// 64 (adversarial-input hygiene, same spirit as the OBJ reader's limits).
pub fn parse_json(text: &str) -> Result<Json, String> {
    let mut p = JsonParser {
        b: text.as_bytes(),
        i: 0,
        depth: 0,
    };
    p.skip_ws();
    let v = p.parse_value()?;
    p.skip_ws();
    if p.i != p.b.len() {
        return Err(format!(
            "json: trailing garbage at byte {} after the top-level value",
            p.i
        ));
    }
    Ok(v)
}

struct JsonParser<'a> {
    b: &'a [u8],
    i: usize,
    depth: u32,
}

impl<'a> JsonParser<'a> {
    fn skip_ws(&mut self) {
        while self.i < self.b.len() {
            match self.b[self.i] {
                b' ' | b'\t' | b'\n' | b'\r' => self.i += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.b.get(self.i).copied()
    }

    fn expect(&mut self, want: u8) -> Result<(), String> {
        match self.peek() {
            Some(c) if c == want => {
                self.i += 1;
                Ok(())
            }
            Some(c) => Err(format!(
                "json: byte {}: expected '{}' (0x{:02X}), found 0x{:02X}",
                self.i, want as char, want, c
            )),
            None => Err(format!(
                "json: byte {}: expected '{}' (0x{:02X}), found end of input",
                self.i,
                want as char,
                want
            )),
        }
    }

    fn literal(&mut self, want: &str) -> Result<(), String> {
        if self.b.len() >= self.i + want.len() && &self.b[self.i..self.i + want.len()] == want.as_bytes()
        {
            self.i += want.len();
            Ok(())
        } else {
            Err(format!(
                "json: byte {}: expected literal '{}'",
                self.i, want
            ))
        }
    }

    fn parse_value(&mut self) -> Result<Json, String> {
        self.depth += 1;
        if self.depth > 64 {
            return Err("json: nesting deeper than 64 levels".into());
        }
        let out = match self.peek() {
            Some(b'{') => self.parse_object(),
            Some(b'[') => self.parse_array(),
            Some(b'"') => self.parse_string().map(Json::Str),
            Some(b't') => self.literal("true").map(|_| Json::Bool(true)),
            Some(b'f') => self.literal("false").map(|_| Json::Bool(false)),
            Some(b'n') => self.literal("null").map(|_| Json::Null),
            Some(c) if c == b'-' || c.is_ascii_digit() => self.parse_number(),
            Some(c) => Err(format!(
                "json: byte {}: unexpected value start 0x{:02X}",
                self.i, c
            )),
            None => Err("json: unexpected end of input".into()),
        };
        self.depth -= 1;
        out
    }

    fn parse_object(&mut self) -> Result<Json, String> {
        self.expect(b'{')?;
        let mut pairs: Vec<(String, Json)> = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.i += 1;
            return Ok(Json::Obj(pairs));
        }
        loop {
            self.skip_ws();
            let key = self.parse_string()?;
            self.skip_ws();
            self.expect(b':')?;
            self.skip_ws();
            let val = self.parse_value()?;
            if pairs.iter().any(|(k, _)| *k == key) {
                return Err(format!("json: duplicate object key '{}'", key));
            }
            pairs.push((key, val));
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.i += 1;
                }
                Some(b'}') => {
                    self.i += 1;
                    return Ok(Json::Obj(pairs));
                }
                Some(c) => {
                    return Err(format!(
                        "json: byte {}: expected ',' or '}}' in object, found 0x{:02X}",
                        self.i, c
                    ))
                }
                None => return Err("json: unterminated object".into()),
            }
        }
    }

    fn parse_array(&mut self) -> Result<Json, String> {
        self.expect(b'[')?;
        let mut items = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.i += 1;
            return Ok(Json::Arr(items));
        }
        loop {
            self.skip_ws();
            items.push(self.parse_value()?);
            self.skip_ws();
            match self.peek() {
                Some(b',') => {
                    self.i += 1;
                }
                Some(b']') => {
                    self.i += 1;
                    return Ok(Json::Arr(items));
                }
                Some(c) => {
                    return Err(format!(
                        "json: byte {}: expected ',' or ']' in array, found 0x{:02X}",
                        self.i, c
                    ))
                }
                None => return Err("json: unterminated array".into()),
            }
        }
    }

    /// JSON string (already past the opening quote). Rejects raw control
    /// chars; resolves the standard escapes incl. \uXXXX surrogate pairs.
    fn parse_string(&mut self) -> Result<String, String> {
        self.expect(b'"')?;
        let mut s = String::new();
        loop {
            let c = self
                .peek()
                .ok_or_else(|| "json: unterminated string".to_string())?;
            match c {
                b'"' => {
                    self.i += 1;
                    return Ok(s);
                }
                b'\\' => {
                    self.i += 1;
                    let e = self
                        .peek()
                        .ok_or_else(|| "json: unterminated escape".to_string())?;
                    self.i += 1;
                    match e {
                        b'"' => s.push('"'),
                        b'\\' => s.push('\\'),
                        b'/' => s.push('/'),
                        b'b' => s.push('\u{0008}'),
                        b'f' => s.push('\u{000C}'),
                        b'n' => s.push('\n'),
                        b'r' => s.push('\r'),
                        b't' => s.push('\t'),
                        b'u' => {
                            let cp = self.hex4()?;
                            if (0xD800..0xDC00).contains(&cp) {
                                // high surrogate: require a following \uXXXX low surrogate
                                self.expect(b'\\')?;
                                self.expect(b'u')?;
                                let lo = self.hex4()?;
                                if !(0xDC00..0xE000).contains(&lo) {
                                    return Err(format!(
                                        "json: bad surrogate pair: high U+{:04X} not followed by a low surrogate",
                                        cp
                                    ));
                                }
                                let combined = 0x10000
                                    + ((cp - 0xD800) << 10)
                                    + (lo - 0xDC00);
                                s.push(
                                    char::from_u32(combined)
                                        .ok_or_else(|| "json: bad surrogate value".to_string())?,
                                );
                            } else if (0xDC00..0xE000).contains(&cp) {
                                return Err(format!(
                                    "json: lone low surrogate U+{:04X}",
                                    cp
                                ));
                            } else {
                                s.push(
                                    char::from_u32(cp)
                                        .ok_or_else(|| format!("json: bad \\u value U+{:04X}", cp))?,
                                );
                            }
                        }
                        other => {
                            return Err(format!(
                                "json: bad escape '\\{}'",
                                other as char
                            ))
                        }
                    }
                }
                0x00..=0x1F => {
                    return Err(format!(
                        "json: raw control char 0x{:02X} in string",
                        c
                    ))
                }
                _ => {
                    // UTF-8 multibyte passes through byte-wise; validity was
                    // guaranteed by &str input.
                    let start = self.i;
                    while let Some(c2) = self.peek() {
                        if c2 == b'"' || c2 == b'\\' || c2 <= 0x1F {
                            break;
                        }
                        self.i += 1;
                    }
                    s.push_str(std::str::from_utf8(&self.b[start..self.i]).map_err(|_| {
                        "json: invalid UTF-8 in string".to_string()
                    })?);
                }
            }
        }
    }

    fn hex4(&mut self) -> Result<u32, String> {
        let mut v = 0u32;
        for _ in 0..4 {
            let c = self
                .peek()
                .ok_or_else(|| "json: \\u needs 4 hex digits".to_string())?;
            let d = (c as char)
                .to_digit(16)
                .ok_or_else(|| format!("json: bad hex digit in \\u escape: 0x{:02X}", c))?;
            v = v * 16 + d;
            self.i += 1;
        }
        Ok(v)
    }

    /// JSON number: scan the exact grammar, then hand the slice to f64's
    /// correctly-rounded parser (same policy the OBJ reader applies).
    fn parse_number(&mut self) -> Result<Json, String> {
        let start = self.i;
        if self.peek() == Some(b'-') {
            self.i += 1;
        }
        match self.peek() {
            Some(b'0') => self.i += 1,
            Some(c) if c.is_ascii_digit() => {
                while matches!(self.peek(), Some(c) if c.is_ascii_digit()) {
                    self.i += 1;
                }
            }
            _ => return Err(format!("json: byte {}: bad number", start)),
        }
        if self.peek() == Some(b'.') {
            self.i += 1;
            if !matches!(self.peek(), Some(c) if c.is_ascii_digit()) {
                return Err(format!("json: byte {}: number needs digits after '.'", self.i));
            }
            while matches!(self.peek(), Some(c) if c.is_ascii_digit()) {
                self.i += 1;
            }
        }
        if matches!(self.peek(), Some(b'e') | Some(b'E')) {
            self.i += 1;
            if matches!(self.peek(), Some(b'+') | Some(b'-')) {
                self.i += 1;
            }
            if !matches!(self.peek(), Some(c) if c.is_ascii_digit()) {
                return Err(format!("json: byte {}: exponent needs digits", self.i));
            }
            while matches!(self.peek(), Some(c) if c.is_ascii_digit()) {
                self.i += 1;
            }
        }
        let text = std::str::from_utf8(&self.b[start..self.i])
            .map_err(|_| "json: internal: number slice not UTF-8".to_string())?;
        text.parse::<f64>()
            .map(Json::Num)
            .map_err(|e| format!("json: bad number '{}': {}", text, e))
    }
}

// ============================================================================
// base64 — for data: URIs (glTF's embedded buffers; the common single-file
// export from every DCC)
// ============================================================================

fn b64_val(c: u8) -> Option<u32> {
    match c {
        b'A'..=b'Z' => Some((c - b'A') as u32),
        b'a'..=b'z' => Some((c - b'a') as u32 + 26),
        b'0'..=b'9' => Some((c - b'0') as u32 + 52),
        b'+' => Some(62),
        b'/' => Some(63),
        _ => None,
    }
}

pub fn base64_decode(text: &str) -> Result<Vec<u8>, String> {
    let bytes = text.as_bytes();
    let mut out = Vec::with_capacity(bytes.len() / 4 * 3);
    let mut acc = 0u32;
    let mut nbits = 0u32;
    let mut pad = 0usize;
    for (bi, &c) in bytes.iter().enumerate() {
        if c == b'=' {
            pad += 1;
            continue;
        }
        if pad > 0 {
            return Err(format!(
                "base64: data after '=' padding at byte {}",
                bi
            ));
        }
        let v = b64_val(c)
            .ok_or_else(|| format!("base64: invalid character 0x{:02X} at byte {}", c, bi))?;
        acc = (acc << 6) | v;
        nbits += 6;
        if nbits >= 8 {
            nbits -= 8;
            out.push((acc >> nbits) as u8);
        }
    }
    if pad > 2 {
        return Err(format!("base64: {} '=' padding chars (max 2)", pad));
    }
    Ok(out)
}

// ============================================================================
// container — .glb (magic + JSON chunk + BIN chunk) or .gltf (JSON text),
// with buffer resolution (external URI via the caller, data: URI inline)
// ============================================================================

/// A resolved glTF document: the parsed JSON plus its buffers (byte-for-byte
/// as resolved). `resolve(uri)` maps an external buffer URI to its bytes —
/// the caller resolves relative to the SOURCE FILE's directory.
pub struct GltfDoc {
    pub json: Json,
    pub buffers: Vec<Vec<u8>>,
}

const GLB_MAGIC: &[u8; 4] = b"glTF";
const CHUNK_JSON: u32 = 0x4E4F534A; // "JSON" LE
const CHUNK_BIN: u32 = 0x004E4942; // "BIN\0" LE

/// Sniff container flavor from the bytes themselves (content over filename:
/// a GLB renamed .gltf is still a GLB; an OBJ renamed .gltf still errors as
/// not-JSON — the loud named errors do the talking).
pub fn is_glb(bytes: &[u8]) -> bool {
    bytes.len() >= 4 && &bytes[0..4] == GLB_MAGIC
}

pub fn load_container(
    bytes: &[u8],
    resolve: &dyn Fn(&str) -> Result<Vec<u8>, String>,
) -> Result<GltfDoc, String> {
    let (json_text, bin_chunk): (String, Option<Vec<u8>>) = if is_glb(bytes) {
        parse_glb(bytes)?
    } else {
        let text = std::str::from_utf8(bytes)
            .map_err(|_| "gltf: not UTF-8 text and not a GLB (bad magic) — the two supported containers are .gltf (JSON) and .glb (binary)".to_string())?;
        (text.to_string(), None)
    };
    let json = parse_json(&json_text).map_err(|e| format!("gltf: {}", e))?;
    if !json.is_obj() {
        return Err("gltf: top level must be a JSON object".into());
    }
    // asset is REQUIRED by spec — check before anything else so a JSON file
    // that is not glTF at all says so by name.
    let asset = json
        .get("asset")
        .ok_or_else(|| "gltf: no 'asset' member — this is not a glTF document".to_string())?;
    let version = asset
        .get("version")
        .and_then(|v| v.as_str())
        .ok_or_else(|| "gltf: asset.version (string) is required by the spec".to_string())?;
    if !version.starts_with('2') {
        return Err(format!(
            "gltf: asset.version '{}' — only the 2.x core profile is claimed",
            version
        ));
    }
    if let Some(req) = asset.get("extensionsRequired").and_then(|e| e.as_arr()) {
        if !req.is_empty() {
            let names: Vec<String> = req
                .iter()
                .map(|e| e.as_str().unwrap_or("?").to_string())
                .collect();
            return Err(format!(
                "gltf: extensionsRequired [{}] — the core profile only; no KHR extensions are claimed",
                names.join(", ")
            ));
        }
    }
    // resolve buffers
    let buffers_json = json
        .get("buffers")
        .and_then(|b| b.as_arr())
        .ok_or_else(|| "gltf: no 'buffers' array (or not an array) — nothing to decode".to_string())?
        .to_vec();
    let mut buffers: Vec<Vec<u8>> = Vec::with_capacity(buffers_json.len());
    for (bi, bj) in buffers_json.iter().enumerate() {
        let byte_length = bj
            .get("byteLength")
            .and_then(|n| n.as_u32())
            .ok_or_else(|| format!("gltf: buffers[{}].byteLength missing or not a uint", bi))?
            as usize;
        let data: Vec<u8> = if let Some(uri) = bj.get("uri").and_then(|u| u.as_str()) {
            if let Some(b64) = uri.strip_prefix("data:") {
                decode_data_uri(b64).map_err(|e| format!("gltf: buffers[{}]: {}", bi, e))?
            } else {
                // percent-encoded URIs are not claimed: loud, named.
                if uri.chars().any(|c| c == '%') {
                    return Err(format!(
                        "gltf: buffers[{}].uri '{}' — percent-encoded URIs are not claimed (export a plain relative path or embed a data: URI)",
                        bi, uri
                    ));
                }
                resolve(uri).map_err(|e| {
                    format!("gltf: buffers[{}].uri '{}': {}", bi, uri, e)
                })?
            }
        } else if bi == 0 {
            // spec: GLB buffer 0 without uri = the BIN chunk
            bin_chunk
                .clone()
                .ok_or_else(|| "gltf: buffers[0] has no uri and this is not a GLB (no BIN chunk) — a .gltf must reference or embed its buffer".to_string())?
        } else {
            return Err(format!(
                "gltf: buffers[{}] has no uri (only GLB buffer 0 may omit it)",
                bi
            ));
        };
        if data.len() < byte_length {
            return Err(format!(
                "gltf: buffers[{}]: resolved {} bytes but byteLength says {}",
                bi,
                data.len(),
                byte_length
            ));
        }
        buffers.push(data);
    }
    Ok(GltfDoc { json, buffers })
}

/// GLB: magic, version==2, total length, then chunks (len, type, payload).
/// The JSON chunk first, BIN optional; later unknown chunks are skipped
/// (spec: readers must skip unknown chunk types — but a truncated or
/// overlong chunk is still an error).
fn parse_glb(bytes: &[u8]) -> Result<(String, Option<Vec<u8>>), String> {
    if bytes.len() < 12 {
        return Err("glb: shorter than the 12-byte header".into());
    }
    let magic = u32::from_le_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]);
    if magic != 0x46546C67 {
        return Err(format!("glb: bad magic 0x{:08X} (want 'glTF')", magic));
    }
    let version = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
    if version != 2 {
        return Err(format!("glb: container version {} (only 2 is claimed)", version));
    }
    let total = u32::from_le_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
    if total != bytes.len() {
        return Err(format!(
            "glb: header says {} bytes, file is {} — truncated or padded",
            total,
            bytes.len()
        ));
    }
    let mut i = 12usize;
    let mut json_text: Option<String> = None;
    let mut bin: Option<Vec<u8>> = None;
    let mut chunk_n = 0usize;
    while i < bytes.len() {
        if i + 8 > bytes.len() {
            return Err(format!("glb: chunk {} header truncated at byte {}", chunk_n, i));
        }
        let len = u32::from_le_bytes([bytes[i], bytes[i + 1], bytes[i + 2], bytes[i + 3]]) as usize;
        let ctype = u32::from_le_bytes([bytes[i + 4], bytes[i + 5], bytes[i + 6], bytes[i + 7]]);
        i += 8;
        if i + len > bytes.len() {
            return Err(format!(
                "glb: chunk {} claims {} bytes at offset {} but only {} remain",
                chunk_n,
                len,
                i,
                bytes.len() - i
            ));
        }
        match ctype {
            CHUNK_JSON => {
                if json_text.is_some() {
                    return Err("glb: a second JSON chunk (spec: exactly one, first)".into());
                }
                json_text = Some(
                    std::str::from_utf8(&bytes[i..i + len])
                        .map_err(|_| "glb: JSON chunk is not UTF-8".to_string())?
                        .to_string(),
                );
            }
            CHUNK_BIN => {
                if bin.is_some() {
                    return Err("glb: a second BIN chunk (spec: at most one)".into());
                }
                bin = Some(bytes[i..i + len].to_vec());
            }
            _ => {
                // unknown chunk type: skipped per spec (future containers)
            }
        }
        i += len;
        // GLB chunks are 4-byte aligned; skip padding bytes inside the chunk
        // length was already accounted, alignment applies to the NEXT chunk
        while i % 4 != 0 && i < bytes.len() {
            i += 1;
        }
        chunk_n += 1;
    }
    let json_text = json_text
        .ok_or_else(|| "glb: no JSON chunk (spec: the first chunk must be JSON)".to_string())?;
    Ok((json_text, bin))
}

/// data:<mime>[;base64],<payload> — only base64 is claimed (the only form
/// DCCs emit); a non-base64 data URI says so by name.
fn decode_data_uri(rest: &str) -> Result<Vec<u8>, String> {
    let payload = rest
        .split_once(',')
        .ok_or_else(|| format!("data URI '{}' has no ',' payload separator", rest))?
        .1;
    if !rest.starts_with("application/octet-stream;base64,")
        && !rest.starts_with("application/gltf-buffer;base64,")
    {
        return Err(format!(
            "data URI '{}' — only base64 buffers (application/octet-stream or application/gltf-buffer) are claimed",
            rest
        ));
    }
    base64_decode(payload)
}

// ============================================================================
// geometry — accessors, bufferViews, primitives -> GltfGeometry
// ============================================================================

/// The decoded mesh: geometry only, in the MeshIn conventions (per-corner
/// n_idx/uv_idx with u32::MAX = "absent"), so the OBJ and glTF doors meet
/// at the same seam the weld stage already speaks.
#[derive(Debug, Default, PartialEq)]
pub struct GltfGeometry {
    pub positions: Vec<[f32; 3]>,
    pub normals: Vec<[f32; 3]>,
    pub uvs: Vec<[f32; 2]>,
    /// triangle corner vertex ids, 3 per triangle (OBJ-equivalent: already
    /// fan-triangulated per primitive — glTF mode 4 IS triangles)
    pub indices: Vec<u32>,
    /// per-corner normal slot (u32::MAX = absent), parallel to indices
    pub n_idx: Vec<u32>,
    /// per-corner uv slot (u32::MAX = absent), parallel to indices
    pub uv_idx: Vec<u32>,
    /// v47 THE SKINNED DOOR: per-vertex joint ids — 4 slots per unique
    /// vertex (glTF's core influence width), values indexing the skin's
    /// `joints` array (NOT node ids). Empty when the mesh carries no skin.
    pub joints: Vec<[u8; 4]>,
    /// per-vertex weights, raw f32 exactly as the file carried them
    /// (normalized: each vec4 sums to ~1.0, checked loudly at import;
    /// quantization to Q0.8-integer happens at the SYNTH landing, not
    /// here — the importer stays byte-faithful to the payload)
    pub weights: Vec<[f32; 4]>,
    /// per-joint inverse bind matrices: 16 f32 per joint in the glTF
    /// column-major order — which is CELL-FOR-CELL the [16] order the
    /// LILA m4 ops read (skinv's row i is m[i], m[4+i], m[8+i], m[12+i]);
    /// landing needs NO transpose
    pub joint_mats: Vec<[f32; 16]>,
    /// v48 THE CLIPS RUNG: per-slot PARENT joint (slot index of the nearest
    /// JOINT ancestor; -1 when the chain leaves the skin before meeting a
    /// joint — non-joint ancestors in between must be rest-identity, a
    /// named divergence if not). Slots are re-ordered PARENTS-FIRST (a
    /// stable sort by node depth), so the authored chain walk is one
    /// plain `for j: M[j] = M[par[j]] * L[j` loop. Empty without a skin.
    pub joint_parents: Vec<i32>,
    /// per-slot node rest translation (glTF TRS default (0,0,0)); the
    /// constant track an unanimated clip row lands as
    pub joint_rest_tr: Vec<[f32; 3]>,
    /// per-slot node rest rotation, xyzw (the glTF quat order IS the LILA
    /// quat order — no reordering at landing); default (0,0,0,1)
    pub joint_rest_rq: Vec<[f32; 4]>,
    /// v48: the landed animation clips (one per surviving animations[] entry;
    /// clips whose every channel targets non-rig nodes drop with a note)
    pub clips: Vec<GltfClip>,
    /// build-review lines for everything dropped or merged (the forge
    /// report and the synth rows surface these; geometry-affecting gaps are
    /// ERRORS, never notes)
    pub notes: Vec<String>,
    /// v57 THE MORPH DOOR: per-target POSITION deltas — one entry per morph
    /// target, each a [f32; 3] per base vertex in the file's units, PARALLEL
    /// to `positions` (glTF target accessors are per-vertex; they decode in
    /// the same order/offset scheme the base attributes use, concatenated
    /// primitives appending at the vertex_base offset). POSITION is the one
    /// claimed target attribute — the runtime consumer is the drawn vertex
    /// stream (base + Σ w_i·delta_i, the v47 Q0.8 blend idiom verbatim).
    /// Target NORMAL deltas drop with a report note (the flat-shaded consumer
    /// recomputes normals from the blended positions — lossless for this
    /// pipeline); a target without POSITION, or carrying TANGENT, fires by
    /// name. Target counts must agree across a file's concatenated
    /// primitives, and so must the resolved weight rows (ONE mw landing).
    pub morph_deltas: Vec<Vec<[f32; 3]>>,
    /// One initial weight per morph target, raw f32 as the file resolved it:
    /// primitive.`weights` overrides mesh.`weights` (the glTF rule); neither
    /// present = all zeros. Landed as Q0.8-of-256 cells at the SYNTH
    /// (round(w*256), UNCLAMPED — glTF does not bound morph weights; the
    /// fixed blend algebra carries any magnitude).
    pub morph_weights: Vec<f32>,
}

/// One landed clip: a SHARED keyframe grid (every sampler must reference a
/// byte-identical input accessor — a named divergence otherwise) plus the
/// two claimed track families, joint-uniform: an unanimated joint's row is
/// its REST value repeated (a constant track), so the authored interp loop
/// stays branchless and every cell is indexable at every keyframe.
///
/// Tracks are keyframe-major: cell [(k * nj + j) * n] — all joints of one
/// keyframe contiguous. Rotations land in the glTF xyzw order; the author
/// interpolates with nlerp (the f32 software ops — LILA has no slerp opcode)
/// and MUST normalize the lerped quat before m4qt, which assumes a unit
/// quat: an un-normalized lerp of two unit quats shrinks the pose by up to
/// 1 - cos(theta/4). The named divergence vs glTF's LINEAR-on-rotation
/// (slerp) is documented in LANGUAGE.md's recipe.
///
/// v60: a clip may carry the MORPH WEIGHT TRACK — one weights channel
/// targeting the mesh node, its output SCALAR with count == keys x
/// targets (the spec's own MUST). `mw` is keyframe-major ([k][t] = cell
/// k*nt+t), raw f32 as the file carried it; the synth landing quantizes
/// Q0.8-of-256 exactly like the static `mw` row. Empty when the clip
/// carries no weights channel: the static row is then the only weight
/// source (the INITIAL state, the v57 law).
#[derive(Debug, Default, PartialEq)]
pub struct GltfClip {
    /// the animations[ci].name, when the file carries one
    pub name: Option<String>,
    /// keyframe times in SECONDS, strictly increasing (checked loudly) —
    /// the synth landing quantizes to Q24.8 cells (t * 256)
    pub times: Vec<f32>,
    /// translation track: nk * nj rows, [k][j] -> xyz, file units
    pub tr: Vec<[f32; 3]>,
    /// rotation track: nk * nj rows, [k][j] -> xyzw (unit-checked to 1/1024)
    pub rq: Vec<[f32; 4]>,
    /// v60: the morph weight track — nk * nt scalars, keyframe-major, raw
    /// f32 (the Q0.8-of-256 landing is the synth's). EMPTY when the clip
    /// carries no weights channel.
    pub mw: Vec<f32>,
}

/// True when the geometry carries a rig (joints/weights landed) — the
/// seam the FGM1 forge door uses to keep its static-mesh contract loud.
pub fn is_skinned(g: &GltfGeometry) -> bool {
    !g.joint_mats.is_empty()
}

/// Which door a file takes. Extension is the user's stated intent; content
/// breaks ties for unknown extensions (OBJ never starts with '{', GLB is
/// magic-branded, JSON is braced).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Door {
    Obj,
    Gltf,
}

pub fn door_for(path: &std::path::Path, bytes: &[u8]) -> Door {
    let ext = path
        .extension()
        .map(|e| e.to_string_lossy().to_ascii_lowercase())
        .unwrap_or_default();
    match ext.as_str() {
        "obj" => Door::Obj,
        "gltf" | "glb" => Door::Gltf,
        _ => {
            if is_glb(bytes) {
                Door::Gltf
            } else {
                // first non-whitespace byte: '{' -> JSON, else the OBJ reader
                for &b in bytes {
                    match b {
                        b' ' | b'\t' | b'\n' | b'\r' | 0xEF | 0xBB | 0xBF => continue, // + BOM
                        b'{' => return Door::Gltf,
                        _ => return Door::Obj,
                    }
                }
                Door::Obj
            }
        }
    }
}

struct AccessorInfo {
    component_type: u32,
    type_name: String,
    count: usize,
    buffer_view: usize,
    byte_offset: usize,
}

fn component_size(ct: u32) -> Option<usize> {
    Some(match ct {
        5120 | 5121 => 1,
        5122 | 5123 => 2,
        5125 | 5126 => 4,
        _ => return None,
    })
}

fn type_arity(name: &str) -> Option<usize> {
    Some(match name {
        "SCALAR" => 1,
        "VEC2" => 2,
        "VEC3" => 3,
        "VEC4" => 4,
        // v47: the inverseBindMatrices accessor is MAT4 (the only MAT4 a
        // core-profile skin carries)
        "MAT4" => 16,
        _ => return None,
    })
}

fn accessor_info(doc: &GltfDoc, i: usize) -> Result<AccessorInfo, String> {
    let accs = doc
        .json
        .get("accessors")
        .and_then(|a| a.as_arr())
        .ok_or_else(|| "gltf: no 'accessors' array".to_string())?;
    let a = accs
        .get(i)
        .ok_or_else(|| format!("gltf: accessor index {} out of range ({} accessors)", i, accs.len()))?;
    if a.get("sparse").is_some() {
        return Err(format!(
            "gltf: accessors[{}] uses sparse storage — sparse accessors are not claimed (the core-profile door reads dense buffers; re-export dense)",
            i
        ));
    }
    let component_type = a
        .get("componentType")
        .and_then(|v| v.as_u32())
        .ok_or_else(|| format!("gltf: accessors[{}].componentType missing or not a uint", i))?;
    component_size(component_type).ok_or_else(|| {
        format!(
            "gltf: accessors[{}].componentType {} is not a glTF 2.0 component type",
            i, component_type
        )
    })?;
    let type_name = a
        .get("type")
        .and_then(|v| v.as_str())
        .ok_or_else(|| format!("gltf: accessors[{}].type missing or not a string", i))?
        .to_string();
    type_arity(&type_name).ok_or_else(|| {
        format!(
            "gltf: accessors[{}].type '{}' — MATn accessors are not part of the mesh door",
            i, type_name
        )
    })?;
    let count = a
        .get("count")
        .and_then(|v| v.as_u32())
        .ok_or_else(|| format!("gltf: accessors[{}].count missing or not a uint", i))?
        as usize;
    let buffer_view = a
        .get("bufferView")
        .and_then(|v| v.as_u32())
        .ok_or_else(|| {
            format!(
                "gltf: accessors[{}] has no bufferView (dense data must reference one)",
                i
            )
        })? as usize;
    let byte_offset = match a.get("byteOffset") {
        Some(v) => v
            .as_u32()
            .ok_or_else(|| format!("gltf: accessors[{}].byteOffset not a uint", i))?
            as usize,
        None => 0,
    };
    Ok(AccessorInfo {
        component_type,
        type_name,
        count,
        buffer_view,
        byte_offset,
    })
}

/// Slice a bufferView out of its buffer with the spec's bounds discipline.
/// Returns (bytes, byteStride or 0 = tight).
fn view_bytes<'a>(doc: &'a GltfDoc, vi: usize) -> Result<(&'a [u8], usize), String> {
    let views = doc
        .json
        .get("bufferViews")
        .and_then(|a| a.as_arr())
        .ok_or_else(|| "gltf: no 'bufferViews' array".to_string())?;
    let v = views.get(vi).ok_or_else(|| {
        format!(
            "gltf: bufferView index {} out of range ({} views)",
            vi,
            views.len()
        )
    })?;
    let buffer = v
        .get("buffer")
        .and_then(|n| n.as_u32())
        .ok_or_else(|| format!("gltf: bufferViews[{}].buffer missing or not a uint", vi))?
        as usize;
    let data = doc.buffers.get(buffer).ok_or_else(|| {
        format!(
            "gltf: bufferViews[{}].buffer {} out of range ({} buffers resolved)",
            vi,
            buffer,
            doc.buffers.len()
        )
    })?;
    let byte_offset = match v.get("byteOffset") {
        Some(n) => n
            .as_u32()
            .ok_or_else(|| format!("gltf: bufferViews[{}].byteOffset not a uint", vi))?
            as usize,
        None => 0,
    };
    let byte_length = v
        .get("byteLength")
        .and_then(|n| n.as_u32())
        .ok_or_else(|| format!("gltf: bufferViews[{}].byteLength missing or not a uint", vi))?
        as usize;
    let stride = match v.get("byteStride") {
        Some(n) => {
            let s = n
                .as_u32()
                .ok_or_else(|| format!("gltf: bufferViews[{}].byteStride not a uint", vi))?
                as usize;
            if s == 0 {
                return Err(format!(
                    "gltf: bufferViews[{}].byteStride 0 — the spec floor is the element size",
                    vi
                ));
            }
            Some(s)
        }
        None => None,
    };
    let end = byte_offset
        .checked_add(byte_length)
        .ok_or_else(|| format!("gltf: bufferViews[{}]: offset+length overflows", vi))?;
    if end > data.len() {
        return Err(format!(
            "gltf: bufferViews[{}] claims bytes [{}, {}) but buffer {} holds only {} bytes",
            vi,
            byte_offset,
            end,
            buffer,
            data.len()
        ));
    }
    Ok((&data[byte_offset..end], stride.unwrap_or(0)))
}

/// Read a JOINTS_0 accessor: unsigned 8/16 (the spec's joint-id widths),
/// VEC4, byteStride honored (attributes may interleave). Returns 4 u32
/// per vertex — the u8 claim is enforced per-slot at the consumer (the
/// skin's joint count bounds it; a u16 file with > 255 joint ids fires
/// the named diagnostic, a u16 file within range lands byte-identical).
fn read_joints_accessor(doc: &GltfDoc, i: usize) -> Result<Vec<u32>, String> {
    let info = accessor_info(doc, i)?;
    match info.component_type {
        5121 | 5123 => {}
        other => {
            return Err(format!(
                "gltf: accessors[{}]: JOINTS_0 componentType {} — the spec requires UNSIGNED_BYTE (5121) or UNSIGNED_SHORT (5123)",
                i, other
            ))
        }
    }
    if info.type_name != "VEC4" {
        return Err(format!(
            "gltf: accessors[{}].type '{}' — JOINTS_0 must be VEC4",
            i, info.type_name
        ));
    }
    let (view, stride_opt) = view_bytes(doc, info.buffer_view)?;
    let cs = component_size(info.component_type).unwrap();
    let elem = 4 * cs;
    let stride = match stride_opt {
        0 => elem,
        s if s >= elem => s,
        s => {
            return Err(format!(
                "gltf: bufferViews[{}].byteStride {} < element size {} — malformed interleave",
                info.buffer_view, s, elem
            ))
        }
    };
    let span = if info.count == 0 {
        0
    } else {
        (info.count - 1) * stride + elem
    };
    let need = info
        .byte_offset
        .checked_add(span)
        .ok_or_else(|| format!("gltf: accessors[{}]: offset arithmetic overflows", i))?;
    if need > view.len() {
        return Err(format!(
            "gltf: accessors[{}] ({} x VEC4) reads past its bufferView (needs {}, view is {})",
            i,
            info.count,
            need,
            view.len()
        ));
    }
    let u16le = |b: &[u8]| u16::from_le_bytes([b[0], b[1]]) as u32;
    let mut out = Vec::with_capacity(info.count * 4);
    for k in 0..info.count {
        let base = info.byte_offset + k * stride;
        for c in 0..4 {
            let b = &view[base + c * cs..base + c * cs + cs];
            out.push(if info.component_type == 5121 {
                b[0] as u32
            } else {
                u16le(b)
            });
        }
    }
    Ok(out)
}

/// Read `count * arity` f32s from an accessor, honoring interleaved
/// byteStride (>= element size). f32 (5126) only — the claimed core width.
fn read_f32_accessor(doc: &GltfDoc, i: usize, want_arity: usize) -> Result<Vec<f32>, String> {
    let info = accessor_info(doc, i)?;
    if info.component_type != 5126 {
        return Err(format!(
            "gltf: accessors[{}]: componentType {} — the claimed attributes are f32 (5126) width only (POSITION/NORMAL/TEXCOORD_0/WEIGHTS_0/inverseBindMatrices; integer-normalized variants are NOT claimed)",
            i, info.component_type
        ));
    }
    let arity = type_arity(&info.type_name).unwrap();
    if arity != want_arity {
        return Err(format!(
            "gltf: accessors[{}].type '{}' — wanted {} components",
            i, info.type_name, want_arity
        ));
    }
    let (view, stride_opt) = view_bytes(doc, info.buffer_view)?;
    let elem = arity * 4;
    let stride = match stride_opt {
        0 => elem,
        s if s >= elem => s,
        s => {
            return Err(format!(
                "gltf: bufferViews[{}].byteStride {} < element size {} — malformed interleave",
                info.buffer_view, s, elem
            ))
        }
    };
    // bounds: the full footprint must fit inside the view (count 0 reads
    // nothing past the offset)
    let span = if info.count == 0 {
        0
    } else {
        (info.count - 1) * stride + elem
    };
    let need = info
        .byte_offset
        .checked_add(span)
        .ok_or_else(|| format!("gltf: accessors[{}]: offset arithmetic overflows", i))?;
    if need > view.len() {
        return Err(format!(
            "gltf: accessors[{}] ({} x {}) reads past its bufferView (needs {}, view is {})",
            i,
            info.count,
            info.type_name,
            need,
            view.len()
        ));
    }
    let mut out = Vec::with_capacity(info.count * arity);
    for k in 0..info.count {
        let base = info.byte_offset + k * stride;
        for c in 0..arity {
            let b = &view[base + c * 4..base + c * 4 + 4];
            out.push(f32::from_le_bytes([b[0], b[1], b[2], b[3]]));
        }
    }
    Ok(out)
}

/// Read an indices accessor: unsigned 8/16/32 (the spec's index set), NO
/// byteStride (spec 3.6.2.2: index bufferViews must not be interleaved).
fn read_indices_accessor(doc: &GltfDoc, i: usize) -> Result<Vec<u32>, String> {
    let info = accessor_info(doc, i)?;
    match info.component_type {
        5121 | 5123 | 5125 => {}
        other => {
            return Err(format!(
                "gltf: accessors[{}]: indices componentType {} — the spec requires an unsigned type (u8 5121 / u16 5123 / u32 5125)",
                i, other
            ))
        }
    }
    if info.type_name != "SCALAR" {
        return Err(format!(
            "gltf: accessors[{}].type '{}' — indices must be SCALAR",
            i, info.type_name
        ));
    }
    let (view, stride) = view_bytes(doc, info.buffer_view)?;
    if stride != 0 {
        return Err(format!(
            "gltf: bufferViews[{}].byteStride {} on an indices view — the spec forbids interleaved index data",
            info.buffer_view, stride
        ));
    }
    let cs = component_size(info.component_type).unwrap();
    let need = info
        .byte_offset
        .checked_add(info.count * cs)
        .ok_or_else(|| format!("gltf: accessors[{}]: offset arithmetic overflows", i))?;
    if need > view.len() {
        return Err(format!(
            "gltf: accessors[{}] ({} indices) reads past its bufferView (needs {}, view is {})",
            i,
            info.count,
            need,
            view.len()
        ));
    }
    let mut out = Vec::with_capacity(info.count);
    for k in 0..info.count {
        let base = info.byte_offset + k * cs;
        out.push(match info.component_type {
            5121 => view[base] as u32,
            5123 => u16::from_le_bytes([view[base], view[base + 1]]) as u32,
            _ => u32::from_le_bytes([
                view[base],
                view[base + 1],
                view[base + 2],
                view[base + 3],
            ]),
        });
    }
    Ok(out)
}

/// Decode the node parent map: parent[i] = the node index whose children
/// list contains i, -1 for roots. glTF node trees are forests; the loud
/// contract fires on double-parents and (during the chain walks) cycles.
fn decode_node_parents(nodes: &[&Json]) -> Result<Vec<i32>, String> {
    let n = nodes.len();
    let mut parent = vec![-1i32; n];
    for (ni, nv) in nodes.iter().enumerate() {
        let children = match nv.get("children").and_then(|a| a.as_arr()) {
            None => continue,
            Some(c) => c,
        };
        for (ci, cv) in children.iter().enumerate() {
            let child = cv
                .as_u32()
                .ok_or_else(|| format!("gltf: nodes[{}].children[{}] is not a node index", ni, ci))?;
            if child as usize >= n {
                return Err(format!(
                    "gltf: nodes[{}].children[{}] = {} out of range ({} nodes)",
                    ni, ci, child, n
                ));
            }
            if parent[child as usize] >= 0 {
                return Err(format!(
                    "gltf: nodes[{}] appears in two children lists ({} and {}) — a node has one parent",
                    child, parent[child as usize], ni
                ));
            }
            parent[child as usize] = ni as i32;
        }
    }
    Ok(parent)
}

/// Node depth (roots = 0) with the cycle fire — a skin's node graph must be
/// a forest or the chain walks below never terminate.
fn node_depths(parent: &[i32], n: usize) -> Result<Vec<u32>, String> {
    let mut depth = vec![0u32; n];
    for start in 0..n {
        let mut d = 0u32;
        let mut cur = start;
        while parent[cur] >= 0 {
            d += 1;
            cur = parent[cur] as usize;
            if d > n as u32 {
                return Err(format!(
                    "gltf: the node parent chain from node {} cycles — skins need a forest",
                    start
                ));
            }
        }
        depth[start] = d;
    }
    Ok(depth)
}

/// Read one TRS array member (translation/rotation/scale) with the arity
/// and finiteness fires. Returns the DEFAULT when the member is absent.
fn node_trs_vec(node: &Json, ni: usize, key: &str, want: usize, default: [f32; 4]) -> Result<[f32; 4], String> {
    let v = match node.get(key) {
        None => return Ok(default),
        Some(v) => v
            .as_arr()
            .ok_or_else(|| format!("gltf: nodes[{}].{} is not an array", ni, key))?,
    };
    if v.len() != want {
        return Err(format!(
            "gltf: nodes[{}].{} carries {} cells (wanted {})",
            ni, key, v.len(), want
        ));
    }
    let mut out = [0f32; 4];
    for (k, cv) in v.iter().enumerate() {
        let x = cv
            .as_f64()
            .ok_or_else(|| format!("gltf: nodes[{}].{}[{}] is not a number", ni, key, k))?;
        if !x.is_finite() {
            return Err(format!(
                "gltf: nodes[{}].{}[{}] is non-finite — the Q24.8 quantizer needs finite input",
                ni, key, k
            ));
        }
        out[k] = x as f32;
    }
    Ok(out)
}

const TR_ZERO: [f32; 4] = [0.0, 0.0, 0.0, 0.0];
const RQ_IDENT: [f32; 4] = [0.0, 0.0, 0.0, 1.0];
const SC_ONE: [f32; 4] = [1.0, 1.0, 1.0, 1.0];

/// A non-joint ANCESTOR of a rig joint contributes nothing to the authored
/// chain walk (the walk composes joints only) — so its rest transform must
/// be EXACTLY identity, matrix included. Tolerance would silently bake the
/// offset into every posed frame; loud is the contract.
fn ancestor_is_rest_identity(node: &Json, ni: usize) -> Result<bool, String> {
    let has_matrix = node.get("matrix").is_some();
    let has_trs = node.get("translation").is_some()
        || node.get("rotation").is_some()
        || node.get("scale").is_some();
    if has_matrix && has_trs {
        return Err(format!(
            "gltf: nodes[{}] (a non-joint ancestor of a rig joint) carries both 'matrix' and TRS members — glTF makes matrix authoritative; export one or the other",
            ni
        ));
    }
    if has_matrix {
        let m = node
            .get("matrix")
            .and_then(|v| v.as_arr())
            .ok_or_else(|| format!("gltf: nodes[{}].matrix is not an array", ni))?;
        if m.len() != 16 {
            return Err(format!(
                "gltf: nodes[{}].matrix carries {} cells (wanted 16)",
                ni,
                m.len()
            ));
        }
        for (k, mv) in m.iter().enumerate() {
            let x = mv
                .as_f64()
                .ok_or_else(|| format!("gltf: nodes[{}].matrix[{}] is not a number", ni, k))?;
            let want = if k == 0 || k == 5 || k == 10 || k == 15 { 1.0 } else { 0.0 };
            if x != want {
                return Err(format!(
                    "gltf: nodes[{}] (a non-joint ancestor of a rig joint) carries a non-identity 'matrix' — the authored chain walk composes joints only; export the ancestor as an identity node or include it in the skin",
                    ni
                ));
            }
        }
        return Ok(true);
    }
    let t = node_trs_vec(node, ni, "translation", 3, TR_ZERO)?;
    let r = node_trs_vec(node, ni, "rotation", 4, RQ_IDENT)?;
    let s = node_trs_vec(node, ni, "scale", 3, SC_ONE)?;
    Ok(t == TR_ZERO && r == RQ_IDENT && s == SC_ONE)
}

/// v48 THE RIG CHASSIS — per-slot parents + node rest TRS. Slots come out
/// PARENTS-FIRST (a stable sort by node depth, ties by original slot), so
/// the authored chain walk is one plain forward loop: par[j] < j always.
/// Returns the old->new slot remap (identity when the file's order already
/// held) for the jw landing and the IBM permutation.
#[allow(clippy::type_complexity)]
fn decode_rig_chassis(
    doc: &GltfDoc,
    jlist: &[u32],
    notes: &mut Vec<String>,
) -> Result<(Vec<usize>, Vec<i32>, Vec<[f32; 3]>, Vec<[f32; 4]>), String> {
    let nodes: Vec<&Json> = doc
        .json
        .get("nodes")
        .and_then(|a| a.as_arr())
        .ok_or_else(|| "gltf: no 'nodes' array — a skin needs its joint nodes".to_string())?
        .iter()
        .collect();
    let node_parent = decode_node_parents(&nodes)?;
    let depth = node_depths(&node_parent, nodes.len())?;
    let njslots = jlist.len();
    // the parents-first order: stable sort by (node depth, original slot)
    let mut order: Vec<usize> = (0..njslots).collect();
    order.sort_by_key(|&s| (depth[jlist[s] as usize], s));
    let mut remap = vec![0usize; njslots];
    for (new, &old) in order.iter().enumerate() {
        remap[old] = new;
    }
    if order.iter().enumerate().any(|(i, &old)| i != old) {
        let perm: Vec<String> = order.iter().map(|o| o.to_string()).collect();
        notes.push(format!(
            "gltf: joint slots re-ordered parents-first for the authored chain walk (original slots {} -> 0..{})",
            perm.join(", "),
            njslots
        ));
    }
    // the FIRST new slot of each node (duplicate node slots share the pose)
    let mut first_slot_of_node: std::collections::HashMap<u32, usize> =
        std::collections::HashMap::new();
    for (new, &old) in order.iter().enumerate() {
        first_slot_of_node.entry(jlist[old] as u32).or_insert(new);
    }
    let node_is_joint = |nd: u32| first_slot_of_node.contains_key(&nd);
    // per-slot parents + rest TRS (all in NEW slot space)
    let mut parents = vec![-1i32; njslots];
    let mut rest_tr = vec![[0f32; 3]; njslots];
    let mut rest_rq = vec![[0f32; 4]; njslots];
    for (new, &old) in order.iter().enumerate() {
        let node_idx = jlist[old] as usize;
        let nv = nodes[node_idx];
        // the JOINT itself: TRS only — the rest arrays need the decomposed
        // components, so 'matrix' fires even when it is identity
        if nv.get("matrix").is_some() {
            return Err(format!(
                "gltf: nodes[{}] (rig joint {}) carries 'matrix' — the rig lands node rest TRS (translation/rotation); export TRS joints (decompose matrices at export)",
                node_idx, new
            ));
        }
        let t = node_trs_vec(nv, node_idx, "translation", 3, TR_ZERO)?;
        let r = node_trs_vec(nv, node_idx, "rotation", 4, RQ_IDENT)?;
        let s = node_trs_vec(nv, node_idx, "scale", 3, SC_ONE)?;
        if s != SC_ONE {
            return Err(format!(
                "gltf: nodes[{}] (rig joint {}) scale [{}, {}, {}] — scale is not claimed on the rig chain (the v12 compose is T*R); export identity-scale rigs",
                node_idx, new, s[0], s[1], s[2]
            ));
        }
        rest_tr[new] = [t[0], t[1], t[2]];
        rest_rq[new] = r;
        // walk up to the nearest JOINT ancestor; non-joint ancestors must
        // be rest-identity (they contribute nothing to the walk)
        let mut cur = node_idx;
        let mut steps = 0usize;
        let mut par = -1i32;
        loop {
            let p = node_parent[cur];
            if p < 0 {
                break;
            }
            steps += 1;
            if steps > nodes.len() {
                return Err(format!(
                    "gltf: the node parent chain from node {} cycles — skins need a forest",
                    node_idx
                ));
            }
            let pn = p as usize;
            if node_is_joint(pn as u32) {
                par = first_slot_of_node[&(pn as u32)] as i32;
                break;
            }
            if !ancestor_is_rest_identity(nodes[pn], pn)? {
                return Err(format!(
                    "gltf: nodes[{}] (a non-joint ancestor of rig joint {}) carries a non-identity rest transform — the authored chain walk composes joints only; export the ancestor as an identity node or include it in the skin",
                    pn, new
                ));
            }
            cur = pn;
        }
        parents[new] = par;
    }
    Ok((remap, parents, rest_tr, rest_rq))
}

/// v48 THE CLIPS — decode animations[] into per-clip shared grids + the two
/// claimed track families. The loud contract: LINEAR-only interpolation,
/// ONE shared keyframe grid per clip, strictly increasing non-negative
/// finite times, unit quats (1/1024), output counts == input counts, one
/// channel per node+path, and translation/rotation paths only (scale
/// fires by name). v60 opens THE WEIGHTS CHANNEL: a channel targeting
/// the MESH NODE (the node instantiating the landed mesh) lands the morph
/// weight track — SCALAR output, count == keys x targets (the spec's own
/// MUST); a weights channel on a mesh-less node fires (glTF requires the
/// target to instantiate the mesh), a consumer channel on the landed
/// morph-less mesh fires (the lie), two weights channels in one clip fire
/// (one morph weight row), and a weights channel on ANOTHER mesh's node
/// drops with a note (the selection landed one mesh). Channels targeting
/// nodes outside the rig DROP with a note (the materials doctrine —
/// benign, common); a clip left with nothing drops entirely. v60: the
/// decode runs for the STATIC morph door too (jlist empty — the weights
/// channel is that door's clip consumer; translation/rotation channels
/// drop with the note naming the rig as their consumer).
#[allow(clippy::too_many_arguments)]
fn decode_clips(
    doc: &GltfDoc,
    jlist: &[u32],
    remap: &[usize],
    rest_tr: &[[f32; 3]],
    rest_rq: &[[f32; 4]],
    mesh_nodes: &[u32],
    nt: usize,
    notes: &mut Vec<String>,
) -> Result<Vec<GltfClip>, String> {
    let anims = match doc.json.get("animations").and_then(|a| a.as_arr()) {
        None => return Ok(Vec::new()),
        Some(a) if a.is_empty() => return Ok(Vec::new()),
        Some(a) => a,
    };
    let n_nodes = doc
        .json
        .get("nodes")
        .and_then(|a| a.as_arr())
        .map(|a| a.len())
        .unwrap_or(0);
    let nj = jlist.len();
    // node -> NEW slots (a node listed twice fills both rows)
    let mut slots_of_node: std::collections::HashMap<u32, Vec<usize>> =
        std::collections::HashMap::new();
    for (old, &nd) in jlist.iter().enumerate() {
        slots_of_node.entry(nd).or_default().push(remap[old]);
    }
    let mut out = Vec::new();
    for (ci, an) in anims.iter().enumerate() {
        let clip_tag = |name: &Option<String>| -> String {
            match name {
                Some(n) => format!(" {} '{}'", ci, n),
                None => format!(" {}", ci),
            }
        };
        let name = match an.get("name") {
            None => None,
            Some(v) => Some(
                v.as_str()
                    .ok_or_else(|| format!("gltf: animations[{}].name is not a string", ci))?
                    .to_string(),
            ),
        };
        let channels = an
            .get("channels")
            .and_then(|a| a.as_arr())
            .ok_or_else(|| format!("gltf: animations[{}] has no 'channels' array", ci))?;
        if channels.is_empty() {
            return Err(format!(
                "gltf: animations[{}] carries no channels — nothing to land; export real clips or drop the 'animations' array",
                ci
            ));
        }
        let samplers = an
            .get("samplers")
            .and_then(|a| a.as_arr())
            .ok_or_else(|| format!("gltf: animations[{}] has no 'samplers' array", ci))?;
        // filter the channels: rig joints only; path fires; duplicates fire
        #[derive(Clone, Copy, PartialEq)]
        enum P {
            Tr,
            Rq,
            /// v60: the morph weight channel — targets the MESH NODE, no
            /// rig slots (the consumer is the landed mesh, not a joint)
            Wt,
        }
        struct Kept {
            slots: Vec<usize>,
            path: P,
            sampler: usize,
        }
        let mut kept: Vec<Kept> = Vec::new();
        let mut dropped_nonrig = 0usize;
        let mut dropped_wt_other_mesh = 0usize;
        for (chi, ch) in channels.iter().enumerate() {
            let s = ch
                .get("sampler")
                .and_then(|v| v.as_u32())
                .ok_or_else(|| format!("gltf: animations[{}] channels[{}]: no 'sampler' index", ci, chi))?
                as usize;
            if s >= samplers.len() {
                return Err(format!(
                    "gltf: animations[{}] channels[{}]: sampler {} out of range ({} samplers)",
                    ci, chi, s, samplers.len()
                ));
            }
            let tgt = ch
                .get("target")
                .ok_or_else(|| format!("gltf: animations[{}] channels[{}]: no 'target' object", ci, chi))?;
            let node = tgt
                .get("node")
                .and_then(|v| v.as_u32())
                .ok_or_else(|| {
                    format!("gltf: animations[{}] channels[{}]: target has no 'node' — the spec requires it", ci, chi)
                })?;
            // v60: the range check moved BEFORE the path match — a weights
            // channel's routing reads the TARGET NODE's `mesh` member, and
            // an out-of-range node must fire the range fire, never a bogus
            // "carries no mesh" on a node that does not exist
            if node as usize >= n_nodes {
                return Err(format!(
                    "gltf: animations[{}] channels[{}]: target.node {} out of range ({} nodes)",
                    ci, chi, node, n_nodes
                ));
            }
            let path = tgt
                .get("path")
                .and_then(|v| v.as_str())
                .ok_or_else(|| format!("gltf: animations[{}] channels[{}]: target has no 'path'", ci, chi))?;
            let p = match path {
                "translation" => P::Tr,
                "rotation" => P::Rq,
                "scale" => {
                    return Err(format!(
                        "gltf: animations[{}] channels[{}]: target.path 'scale' — scale channels are not claimed (the v12 compose is T*R); bake scale away at export",
                        ci, chi
                    ));
                }
                "weights" => {
                    // v60 THE WEIGHTS CHANNEL. glTF requires the target to
                    // instantiate the mesh whose morph weights animate — a
                    // mesh-less target is malformed and fires; a target on
                    // ANOTHER mesh's node has no consumer here (the
                    // selection landed ONE mesh) and drops with a note; a
                    // consumer channel on a morph-less mesh is a lie that
                    // fires before any accessor I/O.
                    let node_mesh = doc
                        .json
                        .get("nodes")
                        .and_then(|a| a.as_arr())
                        .and_then(|ns| ns.get(node as usize))
                        .and_then(|n| n.get("mesh"))
                        .and_then(|v| v.as_u32());
                    match node_mesh {
                        None => {
                            return Err(format!(
                                "gltf: animations[{}] channels[{}]: target.path 'weights' — the target node {} carries no 'mesh' (a weights channel animates the mesh node's morph weights; glTF requires the target to instantiate the mesh)",
                                ci, chi, node
                            ));
                        }
                        Some(_) if mesh_nodes.contains(&node) => {
                            if nt == 0 {
                                return Err(format!(
                                    "gltf: animations[{}] channels[{}]: target.path 'weights' — the landed mesh carries no morph targets (a weights channel animates targets; export them or drop the channel)",
                                    ci, chi
                                ));
                            }
                            P::Wt
                        }
                        Some(_) => {
                            dropped_wt_other_mesh += 1;
                            continue;
                        }
                    }
                }
                other => {
                    return Err(format!(
                        "gltf: animations[{}] channels[{}]: target.path '{}' — only translation, rotation and weights are claimed",
                        ci, chi, other
                    ));
                }
            };
            let slots = if let P::Wt = p {
                Vec::new() // the weights channel carries no rig slots
            } else {
                match slots_of_node.get(&node) {
                    Some(s) => s.clone(),
                    None => {
                        dropped_nonrig += 1;
                        continue;
                    }
                }
            };
            if let P::Wt = p {
                if kept.iter().any(|k| matches!(k.path, P::Wt)) {
                    return Err(format!(
                        "gltf: animations[{}]: two weights channels — one morph weight row per clip (the landed mesh's weights animate once)",
                        ci
                    ));
                }
            } else if kept.iter().any(|k| k.slots == slots && k.path == p) {
                return Err(format!(
                    "gltf: animations[{}]: two channels animate node {} path '{}' — one channel per node+path",
                    ci, node, path
                ));
            }
            kept.push(Kept { slots, path: p, sampler: s });
        }
        if kept.is_empty() {
            if jlist.is_empty() {
                // v60: the static morph door — the clip had no weights
                // channel (translation/rotation dropped as rig-less)
                notes.push(format!(
                    "gltf: clip{} dropped — every channel has no consumer on the static morph door (translation/rotation need the rig; no weights channel landed)",
                    clip_tag(&name)
                ));
            } else {
                notes.push(format!(
                    "gltf: clip{} dropped — every channel targets a node outside the rig (the rig is the consumer)",
                    clip_tag(&name)
                ));
            }
            continue;
        }
        // the SHARED GRID: every kept sampler's input decodes identically,
        // and each is validated BEFORE the cross-compare (a NaN grid would
        // compare unequal to ITSELF under f32 partial equality — validate
        // the payload first, so the fire names the real lie)
        let validate_grid = |t: &[f32]| -> Result<(), String> {
            if t.is_empty() {
                return Err(format!(
                    "gltf: animations[{}]: the input accessor carries no keyframes — nothing to land",
                    ci
                ));
            }
            for (k, &tk) in t.iter().enumerate() {
                if !tk.is_finite() {
                    return Err(format!(
                        "gltf: animations[{}]: input time {} (keyframe {}) is non-finite",
                        ci, tk, k
                    ));
                }
                if tk < 0.0 {
                    return Err(format!(
                        "gltf: animations[{}]: input time {} (keyframe {}) is negative — the grid runs from 0",
                        ci, tk, k
                    ));
                }
                if k > 0 && tk <= t[k - 1] {
                    return Err(format!(
                        "gltf: animations[{}]: input times must be strictly increasing ({} <= {} at keyframe {})",
                        ci, tk, t[k - 1], k
                    ));
                }
            }
            Ok(())
        };
        let mut times: Option<Vec<f32>> = None;
        for ch in &kept {
            let inp = samplers[ch.sampler]
                .get("input")
                .and_then(|v| v.as_u32())
                .ok_or_else(|| format!("gltf: animations[{}] samplers[{}]: no 'input' accessor index", ci, ch.sampler))?
                as usize;
            let t = read_f32_accessor(doc, inp, 1)?;
            validate_grid(&t)?;
            match &times {
                None => times = Some(t),
                Some(prev) => {
                    if *prev != t {
                        return Err(format!(
                            "gltf: animations[{}]: sampler inputs differ — a LILA clip is ONE shared keyframe grid; give every sampler the same input accessor",
                            ci
                        ));
                    }
                }
            }
        }
        let times = times.unwrap();
        let nk = times.len();
        // LINEAR only — STEP/CUBICSPLINE fire by name (the authored interp
        // has no per-path mode representation)
        for ch in &kept {
            match samplers[ch.sampler].get("interpolation") {
                None => {}
                Some(v) => match v.as_str() {
                    Some("LINEAR") => {}
                    Some(other) => {
                        return Err(format!(
                            "gltf: animations[{}] samplers[{}]: interpolation '{}' — LINEAR is the claimed mode (bake STEP/CUBICSPLINE to linear keys at export)",
                            ci, ch.sampler, other
                        ));
                    }
                    None => {
                        return Err(format!(
                            "gltf: animations[{}] samplers[{}]: interpolation is not a string",
                            ci, ch.sampler
                        ));
                    }
                },
            }
        }
        // outputs -> tracks (rest rows first — the constant-track landing)
        let mut tr: Vec<[f32; 3]> = Vec::with_capacity(nk * nj);
        let mut rq: Vec<[f32; 4]> = Vec::with_capacity(nk * nj);
        for _k in 0..nk {
            for j in 0..nj {
                tr.push(rest_tr[j]);
                rq.push(rest_rq[j]);
            }
        }
        // v60: the morph weight track — keyframe-major [k][t], raw f32
        let mut mw_track: Vec<f32> = Vec::new();
        for ch in &kept {
            let out_acc = samplers[ch.sampler]
                .get("output")
                .and_then(|v| v.as_u32())
                .ok_or_else(|| format!("gltf: animations[{}] samplers[{}]: no 'output' accessor index", ci, ch.sampler))?
                as usize;
            if let P::Wt = ch.path {
                // SCALAR f32 (the type law rides read_f32_accessor — a
                // VEC output fires by name); the count law is the spec's
                // own MUST: output == keys x targets. No unit or sign
                // law: morph weights are unbounded (the v57 UNCLAMPED
                // doctrine — round(w*256) carries any magnitude).
                let vals = read_f32_accessor(doc, out_acc, 1)?;
                if vals.len() != nk * nt {
                    return Err(format!(
                        "gltf: animations[{}] samplers[{}]: weights output count {} != keys {} x targets {} (the spec's own MUST)",
                        ci, ch.sampler, vals.len(), nk, nt
                    ));
                }
                for (k, &w) in vals.iter().enumerate() {
                    if !w.is_finite() {
                        return Err(format!(
                            "gltf: animations[{}] samplers[{}]: weights keyframe {} carries a non-finite cell — the Q0.8 quantizer needs finite input",
                            ci, ch.sampler, k
                        ));
                    }
                }
                mw_track = vals;
                continue;
            }
            let arity = match ch.path {
                P::Tr => 3,
                P::Rq => 4,
                P::Wt => unreachable!("the weights channel decoded above"),
            };
            let vals = read_f32_accessor(doc, out_acc, arity)?;
            if vals.len() != nk * arity {
                return Err(format!(
                    "gltf: animations[{}] samplers[{}]: output count {} != input count {} (the spec's own MUST)",
                    ci, ch.sampler, vals.len() / arity, nk
                ));
            }
            for (k, row) in vals.chunks_exact(arity).enumerate() {
                if !row.iter().all(|c| c.is_finite()) {
                    return Err(format!(
                        "gltf: animations[{}] samplers[{}]: output keyframe {} carries a non-finite cell — the Q24.8 quantizer needs finite input",
                        ci, ch.sampler, k
                    ));
                }
                if arity == 4 {
                    let q = [row[0], row[1], row[2], row[3]];
                    let m = q[0] as f64 * q[0] as f64
                        + q[1] as f64 * q[1] as f64
                        + q[2] as f64 * q[2] as f64
                        + q[3] as f64 * q[3] as f64;
                    if (m.sqrt() - 1.0).abs() > 1.0 / 1024.0 {
                        return Err(format!(
                            "gltf: animations[{}] samplers[{}]: rotation keyframe {} is not a unit quat (|q| = {:.6}; glTF requires unit — checked to 1/1024)",
                            ci, ch.sampler, k, m.sqrt()
                        ));
                    }
                }
                for &slot in &ch.slots {
                    let idx = k * nj + slot;
                    if arity == 3 {
                        tr[idx] = [row[0], row[1], row[2]];
                    } else {
                        rq[idx] = [row[0], row[1], row[2], row[3]];
                    }
                }
            }
        }
        if jlist.is_empty() {
            // v60: the static morph door — the weights channel is the only
            // keepable path, so a landed clip here always carries the track
            debug_assert!(!mw_track.is_empty(), "a static clip landed with no weight track");
            notes.push(format!(
                "gltf: clip{} landed — {} keys ({:.3}..{:.3} s), the morph weight track ({} targets)",
                clip_tag(&name),
                nk,
                times[0],
                times[nk - 1],
                nt
            ));
        } else {
            let wt_note = if mw_track.is_empty() {
                String::new()
            } else {
                format!(", + the morph weight track ({} targets)", nt)
            };
            notes.push(format!(
                "gltf: clip{} landed — {} keys ({:.3}..{:.3} s), {} animated channel(s), the rest constant rows{}",
                clip_tag(&name),
                nk,
                times[0],
                times[nk - 1],
                kept.len(),
                wt_note
            ));
        }
        if dropped_wt_other_mesh > 0 {
            notes.push(format!(
                "gltf: clip{}: {} weights channel(s) on the file's other mesh(es) dropped (the selection landed one mesh)",
                clip_tag(&name),
                dropped_wt_other_mesh
            ));
        }
        if dropped_nonrig > 0 {
            if jlist.is_empty() {
                notes.push(format!(
                    "gltf: clip{}: {} translation/rotation channel(s) dropped (the static morph door consumes weights channels only — the rig is their consumer)",
                    clip_tag(&name),
                    dropped_nonrig
                ));
            } else {
                notes.push(format!(
                    "gltf: clip{}: {} channel(s) targeting nodes outside the rig dropped (the rig is the consumer)",
                    clip_tag(&name),
                    dropped_nonrig
                ));
            }
        }
        out.push(GltfClip { name, times, tr, rq, mw: mw_track });
    }
    Ok(out)
}

/// v58: split a `#mesh-name` selector off a DECLARED mesh path —
/// `"ship.gltf#wing"` -> `("ship.gltf", Some("wing"))`. The selector
/// rides the path string both doors already parse (the glTF URI-fragment
/// convention; zero new syntax tokens), and the split happens BEFORE the
/// file read and the door dispatch — `"ship.gltf#wing"` must resolve as
/// the file `ship.gltf`, not a file literally named `ship.gltf#wing`.
/// The loud contract, at the split itself: an empty selector
/// (`"f.gltf#"`), a second `#` inside the selector (`"f.gltf#a#b"`), or
/// an empty file part (`"#wing"`) are NAMED fires — a malformed selector
/// must never degrade into a file-not-found for a name that happens to
/// not exist. The OBJ door fires on any selector (an OBJ file is one
/// soup; named-mesh selection is a glTF concept).
pub fn split_mesh_selector(
    declared: &str,
) -> Result<(String, Option<String>), String> {
    match declared.split_once('#') {
        None => Ok((declared.to_string(), None)),
        Some((file, sel)) => {
            if file.is_empty() {
                return Err(format!(
                    "mesh path '{}': the '#mesh-name' selector needs a file path before the '#' (want \"file.gltf#<name>\")",
                    declared
                ));
            }
            if sel.is_empty() {
                return Err(format!(
                    "mesh path '{}': the '#mesh-name' selector is empty (want \"file.gltf#<name>\")",
                    declared
                ));
            }
            if sel.contains('#') {
                return Err(format!(
                    "mesh path '{}': one '#mesh-name' selector per path (a second '#' in the selector)",
                    declared
                ));
            }
            Ok((file.to_string(), Some(sel.to_string())))
        }
    }
}

/// Decode the ONE mesh this file carries. 1 path = 1 entity is the mapping
/// contract; a multi-mesh file is a named error (never a silent first-wins).
/// The selector-free entry every v46-v57 call site speaks.
pub fn load_geometry(
    bytes: &[u8],
    resolve: &dyn Fn(&str) -> Result<Vec<u8>, String>,
) -> Result<GltfGeometry, String> {
    load_geometry_sel(bytes, resolve, None)
}

/// v58: the `#mesh-name` selector entry. A declared path may carry
/// `#<name>` (see `split_mesh_selector`) to pick ONE mesh from a
/// multi-mesh file by its EXACT `name` member. The selection is a VIEW,
/// not a transform: the picked mesh decodes through the identical
/// per-mesh path below — selecting `#wing` from a multi-mesh file lands
/// a byte-identical cart to the same mesh exported alone (the fixture's
/// equivalence proof). No selector keeps the v46 law verbatim.
pub fn load_geometry_sel(
    bytes: &[u8],
    resolve: &dyn Fn(&str) -> Result<Vec<u8>, String>,
    selector: Option<&str>,
) -> Result<GltfGeometry, String> {
    let doc = load_container(bytes, resolve)?;
    let meshes = doc
        .json
        .get("meshes")
        .and_then(|a| a.as_arr())
        .ok_or_else(|| "gltf: no 'meshes' array — nothing to import (a mesh file needs at least one)".to_string())?;
    if meshes.is_empty() {
        return Err("gltf: 'meshes' is empty — nothing to import".into());
    }
    // The mesh display name for listing: 'quoted' when named, #N when not
    // (the selector matches NAMES; an unnamed mesh needs a name at export).
    let mesh_display = |i: usize, m: &Json| {
        m.get("name")
            .and_then(|n| n.as_str())
            .map(|s| format!("'{}'", s))
            .unwrap_or_else(|| format!("#{}", i))
    };
    // v58: the mesh pick. A selector chooses by exact name — glTF names
    // are NOT guaranteed unique, so duplicate matches fire (never
    // first-wins); no selector keeps the v46 law: one mesh, or the named
    // fire now pointing at the landed selector.
    let (mesh_idx, mesh, selection_note): (usize, &Json, Option<String>) = match selector {
        Some(sel) => {
            let hits: Vec<usize> = meshes
                .iter()
                .enumerate()
                .filter(|(_, m)| m.get("name").and_then(|n| n.as_str()) == Some(sel))
                .map(|(i, _)| i)
                .collect();
            match hits.as_slice() {
                [] => {
                    let names: Vec<String> = meshes
                        .iter()
                        .enumerate()
                        .map(|(i, m)| mesh_display(i, m))
                        .collect();
                    return Err(format!(
                        "gltf: '#{}' matches no mesh in this file (available: {}) — the #mesh-name selector matches the mesh's 'name' member exactly; an unnamed mesh (#N) needs a name at export",
                        sel,
                        names.join(", ")
                    ));
                }
                [only] => (
                    *only,
                    &meshes[*only],
                    Some(format!(
                        "gltf: mesh '{}' selected by #mesh-name ({} of {} meshes in this file)",
                        sel,
                        only + 1,
                        meshes.len()
                    )),
                ),
                many => {
                    return Err(format!(
                        "gltf: '#{}' matches {} meshes (indices {}) — glTF names are not unique; rename the meshes at export or select a uniquely-named one",
                        sel,
                        many.len(),
                        many.iter().map(|i| i.to_string()).collect::<Vec<_>>().join(", ")
                    ));
                }
            }
        }
        None => {
            if meshes.len() > 1 {
                let names: Vec<String> = meshes
                    .iter()
                    .enumerate()
                    .map(|(i, m)| mesh_display(i, m))
                    .collect();
                return Err(format!(
                    "gltf: {} meshes in one file ({}) — the mapping is 1 path = 1 entity; select one with the '#mesh-name' selector (`mesh x from \"this file#<name>\"`) or export one mesh per file",
                    meshes.len(),
                    names.join(", ")
                ));
            }
            (0, &meshes[0], None)
        }
    };
    let mesh_name = mesh
        .get("name")
        .and_then(|n| n.as_str())
        .unwrap_or("mesh")
        .to_string();
    let prims = mesh
        .get("primitives")
        .and_then(|a| a.as_arr())
        .ok_or_else(|| format!("gltf: mesh '{}': no primitives array", mesh_name))?;
    if prims.is_empty() {
        return Err(format!(
            "gltf: mesh '{}': primitives is empty",
            mesh_name
        ));
    }
    if prims.len() > 1 {
        // legal: material splits inside ONE mesh concatenate (OBJ soup)
        // — a REPORT note, not an error: the geometry is complete
    }
    // ---------------- v47: the skin block (before the prim loop — the
    // per-vertex decode below needs the joint list + IBM resolved first)
    //
    // The LILA rig contract (v62: the PER-MESH skin): the mesh's own
    // `skin` member resolves ITS skin — a multi-skin file is legal
    // exactly through the selection the #mesh-name door already speaks
    // (v58/v59: several meshes, each declaration rigging its own; the
    // v47-v61 ONE-skin-per-file cap retires with this rung, and the skin
    // index is no longer pinned to 0). Every joint id u8-width (<= 255:
    // the jw landing is u8-indexed), the IBM accessor REQUIRED (glTF
    // marks it optional, but the runtime consumer composes
    // S_j = M_j * IBM_j — without IBM there is no landing, so its absence
    // is a NAMED divergence, not a silent drop), and weights normalized
    // (the spec's own MUST, checked to 1/1024 — files in the wild lie).
    // A mesh with NO `skin` member in a MULTI-mesh file that carries
    // skins is a deliberate STATIC mesh (the mixed-file law — the prop
    // beside the rigs): it lands static with a note; the single-mesh
    // class keeps the v47 fire verbatim (a lone mesh beside unbound
    // skins is the lost-binding signature the loud contract catches).
    let skins = doc.json.get("skins").and_then(|a| a.as_arr());
    let mesh_skin_idx = mesh.get("skin").map(|v| {
        v.as_u32()
            .ok_or_else(|| format!("gltf: mesh '{}': 'skin' is not a uint", mesh_name))
    });
    // v62: the review notes the resolution surfaces — the v58
    // selection-note discipline (the report's headline names WHICH rig
    // this row landed when the file offers several, and names the static
    // law when the selection is the prop).
    let mut skin_notes: Vec<String> = Vec::new();
    let (skin_idx, skin): (Option<usize>, Option<&Json>) = match (skins, mesh_skin_idx) {
        (None, None) => (None, None),
        (Some(skins), None) => {
            if skins.is_empty() {
                (None, None)
            } else if meshes.len() > 1 {
                skin_notes.push(format!(
                    "gltf: mesh '{}' carries no 'skin' in a file with {} skin(s) — landing STATIC (the mixed-file law: skins bind per-mesh; this selection is the prop beside the rigs)",
                    mesh_name,
                    skins.len()
                ));
                (None, None)
            } else {
                return Err(format!(
                    "gltf: skins present but mesh '{}' declares no 'skin' — the door rigs whole meshes only; export the skinned mesh or drop the skins",
                    mesh_name
                ));
            }
        }
        (None, Some(Err(e))) | (Some(_), Some(Err(e))) => return Err(e),
        (None, Some(Ok(si))) => {
            return Err(format!(
                "gltf: mesh '{}': 'skin' index {} but the file has no 'skins' array",
                mesh_name, si
            ));
        }
        (Some(skins), Some(Ok(si))) => {
            if skins.is_empty() {
                return Err(format!(
                    "gltf: mesh '{}': 'skin' index {} but 'skins' is empty",
                    mesh_name, si
                ));
            }
            if si as usize >= skins.len() {
                return Err(format!(
                    "gltf: mesh '{}': 'skin' index {} out of range ({} skins)",
                    mesh_name,
                    si,
                    skins.len()
                ));
            }
            let i = si as usize;
            if skins.len() > 1 {
                skin_notes.push(format!(
                    "gltf: the rig is skin {} of {} in this file (the mesh's own 'skin' member resolves it — the per-mesh skin law)",
                    i,
                    skins.len()
                ));
            }
            (Some(i), Some(&skins[i]))
        }
    };
    let (skin_joints_len, skin_ibm, skin_jlist) = match (skin_idx, skin) {
        (None, _) => (0usize, None, Vec::new()),
        (Some(si), Some(sk)) => {
            let sk_label = format!("skin {}", si);
            let jlist = sk
                .get("joints")
                .and_then(|a| a.as_arr())
                .ok_or_else(|| format!("gltf: {}: no 'joints' array — a skin needs its node list", sk_label))?;
            if jlist.is_empty() {
                return Err(format!(
                    "gltf: {}: 'joints' is empty — a skin needs at least one joint",
                    sk_label
                ));
            }
            if jlist.len() > 256 {
                return Err(format!(
                    "gltf: {}: {} joints — the LILA rig claims <= 256 (the per-vertex joint ids land u8-indexed)",
                    sk_label,
                    jlist.len()
                ));
            }
            let n_nodes = doc
                .json
                .get("nodes")
                .and_then(|a| a.as_arr())
                .map(|a| a.len())
                .unwrap_or(0);
            for (ji, jv) in jlist.iter().enumerate() {
                let node = jv
                    .as_u32()
                    .ok_or_else(|| format!("gltf: {}: joints[{}] is not a node index", sk_label, ji))?;
                if n_nodes == 0 || node as usize >= n_nodes {
                    return Err(format!(
                        "gltf: {}: joints[{}] = node {} out of range ({} nodes)",
                        sk_label,
                        ji,
                        node,
                        n_nodes
                    ));
                }
            }
            if sk.get("skeleton").is_some() {
                // accepted, unused: the author composes the pose chain from
                // the landed rest TRS + parents (v48); the skeleton root is
                // bind documentation, not a landed cell
            }
            let ibm_acc = sk
                .get("inverseBindMatrices")
                .and_then(|v| v.as_u32())
                .ok_or_else(|| {
                    format!(
                        "gltf: {}: no 'inverseBindMatrices' — glTF marks it optional but the LILA runtime consumer composes S_j = M_j * IBM_j; export with bind matrices",
                        sk_label
                    )
                })?
                as usize;
            let ibm = read_f32_accessor(&doc, ibm_acc, 16)?;
            if ibm.len() != jlist.len() * 16 {
                return Err(format!(
                    "gltf: {}: inverseBindMatrices count {} != joints count {}",
                    sk_label,
                    ibm.len() / 16,
                    jlist.len()
                ));
            }
            for (ji, m) in ibm.chunks_exact(16).enumerate() {
                if !m.iter().all(|c| c.is_finite()) {
                    return Err(format!(
                        "gltf: {}: inverseBindMatrices[{}] carries a non-finite cell — the Q24.8 quantizer needs finite input",
                        sk_label,
                        ji
                    ));
                }
            }
            (
                jlist.len(),
                Some(ibm.chunks_exact(16).map(|c| {
                    let mut m = [0f32; 16];
                    m.copy_from_slice(c);
                    m
                }).collect::<Vec<[f32; 16]>>()),
                jlist.iter().map(|v| v.as_u32().unwrap()).collect::<Vec<u32>>(),
            )
        }
        // unreachable: `skin` is Some only when `skin_idx` is (they
        // resolve together in the match above)
        (Some(_), None) => unreachable!("the skin ref and its index resolve together"),
    };
    // v48: THE RIG CHASSIS + THE CLIPS — the chassis decodes only when a
    // rig landed. v60: THE CLIPS decode for BOTH doors the morph landing
    // serves — the rig (translation/rotation + weights channels) and the
    // STATIC morph door (weights channels only; its translation/rotation
    // channels drop with the note naming the rig as their consumer). A
    // static file with NO morph targets keeps the geometry-only contract:
    // clip data has no consumer without a rig or targets, so it drops
    // with the note below (the FGM1 forge door and the soup path never
    // see clip validation).
    // v60: the weights channel's consumer map — the nodes instantiating
    // the LANDED mesh (the selector's pick), plus the mesh's morph
    // target count read off the first targets-carrying primitive (a
    // cross-primitive count disagreement fires in the loop below, after
    // this decode — the file never lands either way, no silent hole).
    let mesh_nodes: Vec<u32> = doc
        .json
        .get("nodes")
        .and_then(|a| a.as_arr())
        .map(|ns| {
            ns.iter()
                .enumerate()
                .filter(|(_, n)| {
                    n.get("mesh").and_then(|v| v.as_u32()) == Some(mesh_idx as u32)
                })
                .map(|(i, _)| i as u32)
                .collect()
        })
        .unwrap_or_default();
    let morph_nt_hint: usize = prims
        .iter()
        .find_map(|p| p.get("targets").and_then(|t| t.as_arr()).map(|a| a.len()))
        .unwrap_or(0);
    let mut chassis_notes: Vec<String> = Vec::new();
    let (joint_remap, joint_parents, joint_rest_tr, joint_rest_rq) = if skin.is_some() {
        decode_rig_chassis(&doc, &skin_jlist, &mut chassis_notes)?
    } else {
        (Vec::new(), Vec::new(), Vec::new(), Vec::new())
    };
    let rig_clips = if skin.is_some() {
        decode_clips(
            &doc, &skin_jlist, &joint_remap, &joint_rest_tr, &joint_rest_rq,
            &mesh_nodes, morph_nt_hint, &mut chassis_notes,
        )?
    } else if morph_nt_hint > 0 {
        // v60: the static morph door — the weights channel is its clip
        // consumer (an empty rig context: translation/rotation channels
        // drop as rig-less inside the decode)
        decode_clips(
            &doc, &[], &[], &[], &[],
            &mesh_nodes, morph_nt_hint, &mut chassis_notes,
        )?
    } else {
        Vec::new()
    };
    // the parents-first slot order permutes the IBM the same way the jw
    // joint ids remap below — every slot-indexed array lands in one space.
    // v61 FIX (the rung's find): the permutation must walk NEW slots back
    // to their OLD slots — the INVERSE of remap. The v48 form
    // `remap.iter().map(|&old| mats[old])` applied remap itself, which is
    // only the inverse when the reorder is an INVOLUTION (the historical
    // reorder tests were 2-swaps — involutions by construction — so the
    // wrong direction passed by coincidence). A non-involution reorder
    // (e.g. joints listed [child, root, mid] — a 3-cycle) landed each
    // joint's IBM in the WRONG slot: the cartridge's _ibm array and the
    // forge door's RIG1 both compose poses against the wrong bind
    // inverses. Caught by the v61 skinrig fixture's deliberate 3-cycle;
    // both doors consume this one fixed array.
    let skin_ibm = match skin_ibm {
        None => None,
        Some(mats) => {
            let inv = {
                let mut v = vec![0usize; joint_remap.len()];
                for (old, &new) in joint_remap.iter().enumerate() {
                    v[new] = old;
                }
                v
            };
            Some(inv.iter().map(|&old| mats[old]).collect::<Vec<[f32; 16]>>())
        }
    };
    let mut g = GltfGeometry::default();
    // v58: the selection note rides FIRST — the report's headline when a
    // file carries several meshes is WHICH one landed.
    if let Some(n) = selection_note {
        g.notes.push(n);
    }
    // v62: the per-mesh skin resolution notes ride beside it — the
    // headline pair when a file offers several rigs: which mesh landed,
    // and which skin rigs it (or the mixed-file law when the selection
    // is the static prop).
    for n in skin_notes {
        g.notes.push(n);
    }
    let mut n_prims_with_normals = 0usize;
    let mut n_prims_with_uv = 0usize;
    let mut materials_dropped = 0usize;
    let mut colors_dropped = 0usize;
    // v57: the morph door's cross-primitive state. The mesh-level
    // `weights` parses up front (payload lies fire before any accessor
    // I/O — the loud contract, never first-wins); the per-primitive
    // `targets` decode runs inside the loop once the POSITION count is
    // known (the deltas are parallel accessors — the count law NORMAL
    // and TEXCOORD_0 already speak).
    let mesh_weights_raw: Option<Vec<f32>> = match mesh.get("weights") {
        None => None,
        Some(wv) => {
            let arr = match wv.as_arr() {
                Some(a) => a,
                None => {
                    return Err(format!(
                        "gltf: mesh '{}': 'weights' is not an array",
                        mesh_name
                    ))
                }
            };
            let mut out = Vec::with_capacity(arr.len());
            for (wi, wv) in arr.iter().enumerate() {
                let w = wv.as_f64().ok_or_else(|| {
                    format!("gltf: mesh '{}': weights[{}] is not a number", mesh_name, wi)
                })?;
                if !w.is_finite() {
                    return Err(format!(
                        "gltf: mesh '{}': weights[{}] is not finite — the Q24.8 quantizer needs finite input",
                        mesh_name, wi
                    ));
                }
                out.push(w as f32);
            }
            Some(out)
        }
    };
    let mut morph_declared = false;
    let mut morph_nt: Option<usize> = None;
    let mut first_weights: Option<Vec<f32>> = None;
    let mut target_normals_dropped = 0usize;
    let mut weights_source = "";
    for (pi, prim) in prims.iter().enumerate() {
        let mode = match prim.get("mode") {
            Some(m) => m
                .as_u32()
                .ok_or_else(|| format!("gltf: mesh '{}' primitive {}: mode is not a uint", mesh_name, pi))?,
            None => 4,
        };
        if mode != 4 {
            return Err(format!(
                "gltf: mesh '{}' primitive {}: draw mode {} — only TRIANGLES (4) is claimed (POINTS/LINES/TRIANGLE_STRIP/FAN are not mesh-pipeline inputs)",
                mesh_name, pi, mode
            ));
        }
        // v57: the morph door. `targets` and the primitive-level
        // `weights` are CAPTURED here and decoded per-vertex after the
        // POSITION count is known (the deltas are parallel accessors).
        // The v46-era fire this block replaces — "morph targets are not
        // claimed" — is gone: the door is OPEN through the cartridge
        // landing (the FGM1 forge door still fires it, the static-mesh
        // contract — see mesh.rs::load_mesh_file).
        let targets_arr = match prim.get("targets") {
            None => None,
            Some(t) => match t.as_arr() {
                Some(a) => Some(a),
                None => {
                    return Err(format!(
                        "gltf: mesh '{}' primitive {}: 'targets' is not an array",
                        mesh_name, pi
                    ))
                }
            },
        };
        let prim_weights_raw = match prim.get("weights") {
            None => None,
            Some(wv) => {
                let arr = match wv.as_arr() {
                    Some(a) => a,
                    None => {
                        return Err(format!(
                            "gltf: mesh '{}' primitive {}: 'weights' is not an array",
                            mesh_name, pi
                        ))
                    }
                };
                let mut out = Vec::with_capacity(arr.len());
                for (wi, wv) in arr.iter().enumerate() {
                    let w = wv.as_f64().ok_or_else(|| {
                        format!(
                            "gltf: mesh '{}' primitive {}: weights[{}] is not a number",
                            mesh_name, pi, wi
                        )
                    })?;
                    if !w.is_finite() {
                        return Err(format!(
                            "gltf: mesh '{}' primitive {}: weights[{}] is not finite — the Q24.8 quantizer needs finite input",
                            mesh_name, pi, wi
                        ));
                    }
                    out.push(w as f32);
                }
                Some(out)
            }
        };
        let attrs = prim
            .get("attributes")
            .ok_or_else(|| {
                format!(
                    "gltf: mesh '{}' primitive {}: no attributes (POSITION is required)",
                    mesh_name, pi
                )
            })?;
        if !attrs.is_obj() {
            return Err(format!(
                "gltf: mesh '{}' primitive {}: attributes must be an object",
                mesh_name, pi
            ));
        }
        let mut j_acc: Option<usize> = None;
        let mut w_acc: Option<usize> = None;
        for (k, _) in attrs.as_arr_of_pairs() {
            match k.as_str() {
                "POSITION" | "NORMAL" | "TEXCOORD_0" => {}
                // v47: the skin attributes open the SKINNED door — collected
                // here, validated + decoded in lockstep with positions below
                "JOINTS_0" | "WEIGHTS_0" => {
                    let slot = if k.as_str() == "JOINTS_0" { &mut j_acc } else { &mut w_acc };
                    *slot = attrs
                        .get(k.as_str())
                        .and_then(|v| v.as_u32())
                        .map(|v| v as usize);
                }
                "JOINTS_1" | "WEIGHTS_1" => {
                    return Err(format!(
                        "gltf: mesh '{}' primitive {}: attribute {} — more than 4 influences per vertex is not claimed (glTF's core width is JOINTS_0/WEIGHTS_0 VEC4; the LILA rig lands 4 slots)",
                        mesh_name, pi, k
                    ));
                }
                "COLOR_0" => colors_dropped += 1,
                "TANGENT" => {
                    return Err(format!(
                        "gltf: mesh '{}' primitive {}: TANGENT is not claimed (FGM1 carries octahedral normals only)",
                        mesh_name, pi
                    ));
                }
                other => {
                    return Err(format!(
                        "gltf: mesh '{}' primitive {}: attribute '{}' is not claimed (POSITION/NORMAL/TEXCOORD_0/JOINTS_0/WEIGHTS_0 only)",
                        mesh_name, pi, other
                    ));
                }
            }
        }
        // both-or-neither: a skinned primitive carries the pair; one without
        // the other has no rig meaning (the loud contract, never first-wins)
        match (j_acc, w_acc) {
            (Some(_), None) => {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: JOINTS_0 without WEIGHTS_0 — a skinned primitive carries both",
                    mesh_name, pi
                ));
            }
            (None, Some(_)) => {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: WEIGHTS_0 without JOINTS_0 — a skinned primitive carries both",
                    mesh_name, pi
                ));
            }
            _ => {}
        }
        // v47: the pair on a mesh that declares no skin is malformed glTF —
        // fire BEFORE any accessor I/O (the loud contract, never first-wins)
        if j_acc.is_some() && skin.is_none() {
            return Err(format!(
                "gltf: mesh '{}' primitive {}: JOINTS_0/WEIGHTS_0 present but the mesh declares no 'skin' — attribute-only rigging is malformed glTF; export the skinned mesh",
                mesh_name, pi
            ));
        }
        let pos_acc = attrs
            .get("POSITION")
            .and_then(|v| v.as_u32())
            .ok_or_else(|| {
                format!(
                    "gltf: mesh '{}' primitive {}: POSITION accessor missing or not an index",
                    mesh_name, pi
                )
            })? as usize;
        let nrm_acc = match attrs.get("NORMAL") {
            Some(v) => Some(
                v.as_u32()
                    .ok_or_else(|| format!("gltf: mesh '{}' primitive {}: NORMAL not an accessor index", mesh_name, pi))?
                    as usize,
            ),
            None => None,
        };
        let uv_acc = match attrs.get("TEXCOORD_0") {
            Some(v) => Some(
                v.as_u32()
                    .ok_or_else(|| format!("gltf: mesh '{}' primitive {}: TEXCOORD_0 not an accessor index", mesh_name, pi))?
                    as usize,
            ),
            None => None,
        };
        let idx_acc = match prim.get("indices") {
            Some(v) => Some(
                v.as_u32()
                    .ok_or_else(|| format!("gltf: mesh '{}' primitive {}: indices not an accessor index", mesh_name, pi))?
                    as usize,
            ),
            None => None,
        };

        let pos = read_f32_accessor(&doc, pos_acc, 3)?;
        let vertex_base = g.positions.len() as u32;
        for p in pos.chunks_exact(3) {
            let v = [p[0], p[1], p[2]];
            if !v.iter().all(|c| c.is_finite()) {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: POSITION carries a non-finite coordinate ({:?}) — the quantizer needs finite input",
                    mesh_name, pi, v
                ));
            }
            g.positions.push(v);
        }
        let local_count = (g.positions.len() as u32 - vertex_base) as usize;

        // glTF attributes are per-VERTEX (one shared index); the corner slots
        // therefore equal the position index — the OBJ door expresses the
        // same data through per-corner n_idx/uv_idx tables.
        if let Some(na) = nrm_acc {
            let nrm = read_f32_accessor(&doc, na, 3)?;
            if nrm.len() != local_count * 3 {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: NORMAL count {} != POSITION count {} (the spec requires equal counts per primitive)",
                    mesh_name,
                    pi,
                    nrm.len() / 3,
                    local_count
                ));
            }
            g.normals.extend(nrm.chunks_exact(3).map(|c| [c[0], c[1], c[2]]));
            n_prims_with_normals += 1;
        }
        if let Some(ta) = uv_acc {
            let uv = read_f32_accessor(&doc, ta, 2)?;
            if uv.len() != local_count * 2 {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: TEXCOORD_0 count {} != POSITION count {} (the spec requires equal counts per primitive)",
                    mesh_name,
                    pi,
                    uv.len() / 2,
                    local_count
                ));
            }
            g.uvs.extend(uv.chunks_exact(2).map(|c| [c[0], c[1]]));
            n_prims_with_uv += 1;
        }
        // v47: the skin attributes decode in lockstep with positions —
        // per-VERTEX in glTF, so they append in the same order the weld
        // seam expects. Count equality is the spec's own rule; the joint
        // ids index THIS SKIN's joints array (glTF's semantics, kept
        // verbatim so the landing can use them as direct row offsets).
        if let Some(ja) = j_acc {
            let joints_raw = read_joints_accessor(&doc, ja)?;
            if joints_raw.len() != local_count * 4 {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: JOINTS_0 count {} != POSITION count {} (the spec requires equal counts per primitive)",
                    mesh_name,
                    pi,
                    joints_raw.len() / 4,
                    local_count
                ));
            }
            let weights_raw = read_f32_accessor(&doc, w_acc.unwrap(), 4)?;
            if weights_raw.len() != local_count * 4 {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: WEIGHTS_0 count {} != POSITION count {} (the spec requires equal counts per primitive)",
                    mesh_name,
                    pi,
                    weights_raw.len() / 4,
                    local_count
                ));
            }
            for (v, (jr, wr)) in joints_raw
                .chunks_exact(4)
                .zip(weights_raw.chunks_exact(4))
                .enumerate()
            {
                for slot in 0..4 {
                    let jv = jr[slot] as usize;
                    if jv >= skin_joints_len || jr[slot] > 255 {
                        return Err(format!(
                            "gltf: mesh '{}' primitive {}: JOINTS_0[{}] slot {} = {} out of range ({} joints in the skin; the LILA per-vertex joint id lands u8-indexed)",
                            mesh_name, pi, vertex_base as usize + v, slot, jv, skin_joints_len
                        ));
                    }
                }
                // zero-weight slots may carry any in-range joint id (glTF
                // pads with repeats); a zero-weight OOB id would still
                // poison the landing row offset, so every slot is checked
                let w = [wr[0], wr[1], wr[2], wr[3]];
                if !w.iter().all(|c| c.is_finite()) || w.iter().any(|c| *c < 0.0) {
                    return Err(format!(
                        "gltf: mesh '{}' primitive {}: WEIGHTS_0[{}] carries a negative or non-finite weight {:?} — weights are non-negative by spec",
                        mesh_name, pi, vertex_base as usize + v, w
                    ));
                }
                let sum = w[0] + w[1] + w[2] + w[3];
                if (sum - 1.0).abs() > 1.0 / 1024.0 {
                    return Err(format!(
                        "gltf: mesh '{}' primitive {}: WEIGHTS_0[{}] sums to {} — the spec's normalization MUST (checked to 1/1024); re-export the skinned mesh",
                        mesh_name, pi, vertex_base as usize + v, sum
                    ));
                }
                // v48: remap the ids into the parents-first slot space (an
                // identity map when the file's order already held — flat rigs)
                g.joints.push([
                    joint_remap[jr[0] as usize] as u8,
                    joint_remap[jr[1] as usize] as u8,
                    joint_remap[jr[2] as usize] as u8,
                    joint_remap[jr[3] as usize] as u8,
                ]);
                g.weights.push(w);
            }
        } else if skin.is_some() {
            return Err(format!(
                "gltf: mesh '{}' primitive {}: the mesh declares a skin but this primitive carries no JOINTS_0/WEIGHTS_0 — a LILA rig skins EVERY primitive (the per-vertex jw landing has no hole representation)",
                mesh_name, pi
            ));
        }

        // ---- v57: the morph door, per primitive ----
        // The target deltas are per-VERTEX accessors parallel to this
        // primitive's POSITION — decoded in the same lockstep (count law,
        // finite law) and appended per-target at the vertex_base offset.
        // One target count per file, one resolved weight row per file.
        if let Some(tgts) = targets_arr {
            morph_declared = true;
            let nt = tgts.len();
            if nt == 0 {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: 'targets' is empty — a morph door opens for real targets",
                    mesh_name, pi
                ));
            }
            match morph_nt {
                None => morph_nt = Some(nt),
                Some(prev) if prev != nt => {
                    return Err(format!(
                        "gltf: mesh '{}' primitive {}: {} morph targets but an earlier primitive declared {} — a LILA morph landing is ONE target list (the per-vertex delta arrays concatenate across primitives in one space)",
                        mesh_name, pi, nt, prev
                    ));
                }
                _ => {}
            }
            for (ti, tgt) in tgts.iter().enumerate() {
                if !tgt.is_obj() {
                    return Err(format!(
                        "gltf: mesh '{}' primitive {}: targets[{}] is not an object",
                        mesh_name, pi, ti
                    ));
                }
                let mut pos_acc_t: Option<usize> = None;
                let mut nrm_acc_t: Option<usize> = None;
                for (k, _) in tgt.as_arr_of_pairs() {
                    match k.as_str() {
                        "POSITION" => {
                            pos_acc_t = Some(
                                tgt.get("POSITION")
                                    .and_then(|v| v.as_u32())
                                    .ok_or_else(|| {
                                        format!(
                                            "gltf: mesh '{}' primitive {}: targets[{}] POSITION is not an accessor index",
                                            mesh_name, pi, ti
                                        )
                                    })? as usize,
                            );
                        }
                        "NORMAL" => {
                            nrm_acc_t = Some(
                                tgt.get("NORMAL")
                                    .and_then(|v| v.as_u32())
                                    .ok_or_else(|| {
                                        format!(
                                            "gltf: mesh '{}' primitive {}: targets[{}] NORMAL is not an accessor index",
                                            mesh_name, pi, ti
                                        )
                                    })? as usize,
                            );
                        }
                        "TANGENT" => {
                            return Err(format!(
                                "gltf: mesh '{}' primitive {}: targets[{}] TANGENT is not claimed (FGM1 carries octahedral normals only)",
                                mesh_name, pi, ti
                            ));
                        }
                        other => {
                            return Err(format!(
                                "gltf: mesh '{}' primitive {}: targets[{}] attribute '{}' is not claimed (POSITION/NORMAL only — the consumer is the drawn vertex stream)",
                                mesh_name, pi, ti, other
                            ));
                        }
                    }
                }
                let pa = pos_acc_t.ok_or_else(|| {
                    format!(
                        "gltf: mesh '{}' primitive {}: targets[{}] carries no POSITION — the consumer is the drawn vertex stream; export POSITION deltas in every target",
                        mesh_name, pi, ti
                    )
                })?;
                let delta = read_f32_accessor(&doc, pa, 3)?;
                if delta.len() != local_count * 3 {
                    return Err(format!(
                        "gltf: mesh '{}' primitive {}: targets[{}] POSITION count {} != base POSITION count {} (target accessors are parallel to the base attributes per the spec)",
                        mesh_name,
                        pi,
                        ti,
                        delta.len() / 3,
                        local_count
                    ));
                }
                let mut row = Vec::with_capacity(local_count);
                for (vi, dv) in delta.chunks_exact(3).enumerate() {
                    let v = [dv[0], dv[1], dv[2]];
                    if !v.iter().all(|c| c.is_finite()) {
                        return Err(format!(
                            "gltf: mesh '{}' primitive {}: targets[{}] POSITION[{}] carries a non-finite delta ({:?}) — the Q24.8 quantizer needs finite input",
                            mesh_name, pi, ti, vertex_base as usize + vi, v
                        ));
                    }
                    row.push(v);
                }
                if let Some(na) = nrm_acc_t {
                    // validated, then dropped: the flat-shaded consumer
                    // recomputes normals from the blended positions, so the
                    // drop is lossless for THIS pipeline — but a payload lie
                    // (wrong count, non-finite cell) still fires.
                    let nrm = read_f32_accessor(&doc, na, 3)?;
                    if nrm.len() != local_count * 3 {
                        return Err(format!(
                            "gltf: mesh '{}' primitive {}: targets[{}] NORMAL count {} != base POSITION count {}",
                            mesh_name,
                            pi,
                            ti,
                            nrm.len() / 3,
                            local_count
                        ));
                    }
                    if !nrm.iter().all(|c| c.is_finite()) {
                        return Err(format!(
                            "gltf: mesh '{}' primitive {}: targets[{}] NORMAL carries a non-finite delta",
                            mesh_name, pi, ti
                        ));
                    }
                    target_normals_dropped += 1;
                }
                while g.morph_deltas.len() <= ti {
                    g.morph_deltas.push(Vec::new());
                }
                g.morph_deltas[ti].extend(row);
            }
            // the initial weights: primitive-level overrides the mesh row
            // (the glTF rule), neither present = all zeros. One resolved
            // row per file — the mw landing is a single array.
            let resolved: Vec<f32> = match (&prim_weights_raw, &mesh_weights_raw) {
                (Some(pw), _) => {
                    if pw.len() != nt {
                        return Err(format!(
                            "gltf: mesh '{}' primitive {}: {} primitive weights != {} morph targets (the spec's own count rule)",
                            mesh_name,
                            pi,
                            pw.len(),
                            nt
                        ));
                    }
                    pw.clone()
                }
                (None, Some(mw)) => {
                    if mw.len() != nt {
                        return Err(format!(
                            "gltf: mesh '{}' primitive {}: mesh weights count {} != {} morph targets (the spec's own count rule)",
                            mesh_name,
                            pi,
                            mw.len(),
                            nt
                        ));
                    }
                    mw.clone()
                }
                (None, None) => vec![0.0f32; nt],
            };
            match &first_weights {
                None => {
                    weights_source = if prim_weights_raw.is_some() {
                        "primitive weights"
                    } else if mesh_weights_raw.is_some() {
                        "mesh weights"
                    } else {
                        "default zeros"
                    };
                    first_weights = Some(resolved);
                }
                Some(fw) => {
                    if *fw != resolved {
                        return Err(format!(
                            "gltf: mesh '{}' primitive {}: the resolved initial weights differ from an earlier primitive's — a LILA morph landing is ONE weight row per file (mw); export identical weights or split the file",
                            mesh_name, pi
                        ));
                    }
                }
            }
        } else {
            if prim_weights_raw.is_some() {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: primitive 'weights' without 'targets' — malformed glTF (weights apply to morph targets)",
                    mesh_name, pi
                ));
            }
            if morph_declared {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: no targets but an earlier primitive declared them — a LILA morph landing morphs EVERY primitive (the per-vertex delta landing has no hole representation)",
                    mesh_name, pi
                ));
            }
        }

        let local: Vec<u32> = match idx_acc {
            Some(ia) => read_indices_accessor(&doc, ia)?,
            None => (0..local_count as u32).collect(),
        };
        if local.len() % 3 != 0 {
            return Err(format!(
                "gltf: mesh '{}' primitive {}: index count {} is not a multiple of 3 (mode 4 is triangles)",
                mesh_name,
                pi,
                local.len()
            ));
        }
        for &ix in &local {
            if ix as usize >= local_count {
                return Err(format!(
                    "gltf: mesh '{}' primitive {}: index {} out of range ({} vertices in this primitive)",
                    mesh_name,
                    pi,
                    ix,
                    local_count
                ));
            }
            g.indices.push(ix + vertex_base);
            g.n_idx.push(if nrm_acc.is_some() {
                ix + vertex_base
            } else {
                u32::MAX
            });
            g.uv_idx.push(if uv_acc.is_some() {
                ix + vertex_base
            } else {
                u32::MAX
            });
        }
        if prim.get("material").is_some() {
            materials_dropped += 1;
        }
    }
    if g.indices.is_empty() {
        return Err(format!(
            "gltf: mesh '{}': no triangles after decode",
            mesh_name
        ));
    }
    if prims.len() > 1 {
        g.notes.push(format!(
            "gltf: mesh '{}': {} primitives concatenated (material splits; OBJ-soup semantics)",
            mesh_name,
            prims.len()
        ));
    }
    if n_prims_with_normals == 0 {
        g.notes.push(format!(
            "gltf: mesh '{}': no NORMAL attribute — flat per-triangle normals are synthesized (the OBJ door's no-vn rule, shared)",
            mesh_name
        ));
    }
    if n_prims_with_uv == 0 {
        g.notes.push(format!(
            "gltf: mesh '{}': no TEXCOORD_0 — uv (0,0) applies (same as an OBJ without vt)",
            mesh_name
        ));
    }
    if materials_dropped > 0 {
        g.notes.push(format!(
            "gltf: {} material reference(s) dropped — the manifest decides rendering (FORGE's doctrine)",
            materials_dropped
        ));
    }
    if colors_dropped > 0 {
        g.notes.push(format!(
            "gltf: COLOR_0 dropped on {} primitive(s) — vertex color has no engine consumer",
            colors_dropped
        ));
    }
    // v57: the morph laws close after the loop — a mesh-level weights key
    // with no targets anywhere is a payload lie, and a declared morph
    // landing writes its note (what landed, what dropped, where the
    // weights resolved from).
    if !morph_declared {
        if mesh_weights_raw.is_some() {
            return Err(format!(
                "gltf: mesh '{}': mesh 'weights' without any 'targets' — malformed glTF (weights apply to morph targets)",
                mesh_name
            ));
        }
    } else {
        g.morph_weights = first_weights.unwrap_or_default();
        g.notes.push(format!(
            "gltf: the morph landing — {} target(s), POSITION deltas per vertex; initial weights from {} (the mw row lands Q0.8-of-256 at the synth){}",
            morph_nt.unwrap_or(0),
            weights_source,
            if target_normals_dropped > 0 {
                format!(
                    "; NORMAL deltas dropped on {} target(s) — the flat-shaded consumer recomputes normals from the blended positions",
                    target_normals_dropped
                )
            } else {
                String::new()
            }
        ));
    }
    // v47/v48: the rig notes — what landed, what the door deliberately does
    // not carry yet (the loud contract's honest half)
    if let Some(sk) = skin {
        g.joint_mats = skin_ibm.unwrap_or_default();
        g.joint_parents = joint_parents;
        g.joint_rest_tr = joint_rest_tr;
        g.joint_rest_rq = joint_rest_rq;
        g.clips = rig_clips;
        let jlist_len = sk
            .get("joints")
            .and_then(|a| a.as_arr())
            .map(|a| a.len())
            .unwrap_or(0);
        g.notes.push(format!(
            "gltf: the rig landed — {} joints (inverseBindMatrices carried), 4 influence slots per vertex; the LILA m4 layout is glTF's column-major order cell-for-cell (no transpose at landing)",
            jlist_len
        ));
        if sk.get("skeleton").is_some() {
            g.notes.push(
                "gltf: skin.skeleton accepted but unused — the rig's bind chain is the landed node rest TRS + parents; the DSL composes the poses".to_string(),
            );
        }
    } else if !rig_clips.is_empty() {
        // v60: the static morph door's clips (weights channels only — the
        // translation/rotation channels dropped with notes inside the
        // decode)
        g.clips = rig_clips;
    }
    g.notes.extend(chassis_notes.drain(..));
    // v48: clips ride the rig; v60 adds the static morph door. A SKINNED
    // file landed its clips above; a STATIC morph file landed its weights
    // channels (or dropped each clip with a note inside the decode); a
    // static file with NO morph targets has no clip consumer on either
    // door — the geometry-only contract, noted loudly.
    if skin.is_none() && morph_nt_hint == 0 {
        if let Some(anims) = doc.json.get("animations").and_then(|a| a.as_arr()) {
            if !anims.is_empty() {
                g.notes.push(format!(
                    "gltf: {} animation clip(s) dropped — clips ride the skinned rig door or the static morph door; this file carries neither (no skin, no morph targets)",
                    anims.len()
                ));
            }
        }
    }
    Ok(g)
}

impl Json {
    /// iterate an object's pairs (empty for non-objects) — used by the
    /// attribute whitelist walk
    fn as_arr_of_pairs(&self) -> &[(String, Json)] {
        match self {
            Json::Obj(pairs) => pairs,
            _ => &[],
        }
    }
}

// ============================================================================
// tests — the v46 discipline: every claimed surface proven, every loud
// rejection fired BY NAME, and the three container flavors (external .bin,
// data-URI, GLB) decoding to IDENTICAL geometry
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;

    // ---------- tiny builders (test-only) ----------

    fn b64(data: &[u8]) -> String {
        const T: &[u8] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut out = String::new();
        for chunk in data.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
            out.push(T[(n >> 18) as usize & 63] as char);
            out.push(T[(n >> 12) as usize & 63] as char);
            out.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
            out.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
        }
        out
    }

    fn f32s(v: &[f32]) -> Vec<u8> {
        let mut o = Vec::new();
        for x in v {
            o.extend_from_slice(&x.to_le_bytes());
        }
        o
    }
    fn u16s(v: &[u16]) -> Vec<u8> {
        let mut o = Vec::new();
        for x in v {
            o.extend_from_slice(&x.to_le_bytes());
        }
        o
    }

    fn data_uri(bytes: &[u8]) -> String {
        format!("data:application/octet-stream;base64,{}", b64(bytes))
    }

    /// The quad geometry: 4 verts (0,0,0),(1,0,0),(1,1,0),(0,1,0); normals
    /// all (0,0,1); uvs (0,0),(1,0),(1,1),(0,1); indices 0,1,2, 0,2,3.
    fn quad_payload() -> Vec<u8> {
        let mut b = f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0]);
        b.extend(f32s(&[0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0]));
        b.extend(f32s(&[0.0, 0.0, 1.0, 0.0, 1.0, 1.0, 0.0, 1.0]));
        b.extend(u16s(&[0, 1, 2, 0, 2, 3]));
        b
    }

    /// The quad as a complete valid .gltf (single data-URI buffer, four
    /// tight bufferViews: positions, normals, uvs, u16 indices).
    fn quad_gltf() -> String {
        let p = quad_payload();
        let pos_len = 4 * 12;
        let nrm_off = pos_len;
        let uv_off = nrm_off + 4 * 12;
        let idx_off = uv_off + 4 * 8;
        let idx_len = 6 * 2;
        format!(
            r#"{{"asset":{{"version":"2.0"}},
                "buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[
                  {{"buffer":0,"byteOffset":0,"byteLength":{}}},
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}},
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}},
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}}
                ],
                "accessors":[
                  {{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":1,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":2,"componentType":5126,"count":4,"type":"VEC2"}},
                  {{"bufferView":3,"componentType":5123,"count":6,"type":"SCALAR"}}
                ],
                "meshes":[{{"name":"Quad","primitives":[{{"mode":4,
                  "attributes":{{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2}},
                  "indices":3}}]}}]}}"#,
            p.len(),
            data_uri(&p),
            pos_len,
            nrm_off, pos_len,
            uv_off, 4 * 8,
            idx_off, idx_len
        )
    }

    fn expect_gltf_err(text: &str, needle: &str) {
        match load_geometry(text.as_bytes(), &|_| Err("resolver should not run".into())) {
            Ok(_) => panic!(
                "gltf decode should have fired '{}', got geometry",
                needle
            ),
            Err(e) => assert!(
                e.contains(needle),
                "error should name '{}' (the loud contract), got: {}",
                needle,
                e
            ),
        }
    }

    /// A container-VALID minimal doc (one resolved 36B buffer, empty
    /// bufferViews/accessors, the meshes JSON spliced in) — so the
    /// rejection battery exercises the DEEP errors, not container ones.
    fn min_doc(meshes_json: &str) -> String {
        let buf = f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0]);
        format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],"bufferViews":[],"accessors":[],"meshes":[{}]}}"#,
            buf.len(),
            data_uri(&buf),
            meshes_json
        )
    }

    // ---------- JSON ----------

    #[test]
    fn json_values_roundtrip() {
        let j = parse_json(
            r#"{"a":1,"b":-2.5,"c":"x\"y\u0041","d":[true,false,null],"e":{"f":1e3},"g":-0.25}"#,
        )
        .unwrap();
        assert_eq!(j.get("a").unwrap().as_u32(), Some(1));
        assert_eq!(j.get("b").unwrap().as_f64(), Some(-2.5));
        assert_eq!(j.get("c").unwrap().as_str(), Some("x\"yA"));
        assert_eq!(j.get("d").unwrap().as_arr().unwrap().len(), 3);
        assert!(matches!(j.get("d").unwrap().as_arr().unwrap()[2], Json::Null));
        assert_eq!(j.get("e").unwrap().get("f").unwrap().as_f64(), Some(1000.0));
        assert_eq!(j.get("g").unwrap().as_f64(), Some(-0.25));
    }

    #[test]
    fn json_surrogate_pairs_decode() {
        let j = parse_json(r#""😊""#).unwrap();
        assert_eq!(j.as_str(), Some("\u{1F60A}"));
        assert!(parse_json(r#""\ud83d""#).is_err(), "lone high surrogate");
        assert!(parse_json(r#""\ude0a""#).is_err(), "lone low surrogate");
    }

    #[test]
    fn json_rejects_garbage_by_name() {
        assert!(parse_json("{}x").is_err(), "trailing garbage");
        assert!(parse_json(r#"{"a":1,"a":2}"#).is_err(), "duplicate key");
        assert!(parse_json("\"raw\nctrl\"").is_err(), "control char in string");
        assert!(parse_json("01").is_err(), "leading zero");
        assert!(parse_json("1.").is_err(), "digits after '.'");
        assert!(parse_json("1e").is_err(), "exponent digits");
        let mut deep = String::new();
        for _ in 0..70 {
            deep.push('[');
        }
        assert!(parse_json(&deep).is_err(), "depth cap");
        assert!(parse_json("").is_err(), "empty input");
    }

    // ---------- base64 ----------

    #[test]
    fn base64_known_vectors() {
        assert_eq!(base64_decode("TWFu").unwrap(), b"Man");
        assert_eq!(base64_decode("TWE=").unwrap(), b"Ma");
        assert_eq!(base64_decode("TQ==").unwrap(), b"M");
        assert_eq!(base64_decode("AAAA").unwrap(), vec![0u8; 3]);
        assert!(base64_decode("A!").is_err(), "invalid char");
        assert!(base64_decode("AB=A").is_err(), "data after padding");
    }

    // ---------- door dispatch ----------

    #[test]
    fn door_dispatch_is_content_over_name() {
        let dir = std::env::temp_dir();
        assert_eq!(
            door_for(&dir.join("x.obj"), b"glTF...."),
            Door::Obj,
            ".obj extension is the user's stated door"
        );
        assert_eq!(door_for(&dir.join("x.gltf"), b"{"), Door::Gltf);
        assert_eq!(door_for(&dir.join("x.GLB"), b"{"), Door::Gltf, "case-folded");
        assert_eq!(door_for(&dir.join("x.bin"), b"glTF\x00"), Door::Gltf, "magic");
        assert_eq!(door_for(&dir.join("x"), b"  {"), Door::Gltf, "braced sniff");
        assert_eq!(door_for(&dir.join("x"), b"v 0 0 0"), Door::Obj);
        assert_eq!(
            door_for(&dir.join("x"), b""),
            Door::Obj,
            "empty -> the OBJ reader errors loudly"
        );
    }

    // ---------- geometry: the happy paths ----------

    #[test]
    fn quad_decodes_exactly() {
        let g = load_geometry(quad_gltf().as_bytes(), &|_| Err("no external".into())).unwrap();
        assert_eq!(
            g.positions,
            vec![[0.0, 0.0, 0.0], [1.0, 0.0, 0.0], [1.0, 1.0, 0.0], [0.0, 1.0, 0.0]]
        );
        assert_eq!(g.normals.len(), 4);
        assert_eq!(g.normals[0], [0.0, 0.0, 1.0]);
        assert_eq!(g.uvs.len(), 4);
        assert_eq!(g.uvs[3], [0.0, 1.0]);
        assert_eq!(g.indices, vec![0, 1, 2, 0, 2, 3]);
        // glTF's per-vertex model: corner slots == position slots
        assert_eq!(g.n_idx, g.indices);
        assert_eq!(g.uv_idx, g.indices);
        assert!(g.notes.is_empty(), "full attribute set: nothing to report");
    }

    #[test]
    fn non_indexed_primitive_fans_in_order() {
        let p = f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0]);
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":{}}}],
                "accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}}],
                "meshes":[{{"primitives":[{{"mode":4,"attributes":{{"POSITION":0}}}}]}}]}}"#,
            p.len(),
            data_uri(&p),
            p.len()
        );
        let g = load_geometry(doc.as_bytes(), &|_| Err("no external".into())).unwrap();
        assert_eq!(g.indices, vec![0, 1, 2]);
        assert_eq!(g.n_idx, vec![u32::MAX; 3], "no NORMAL -> absent slots");
        assert_eq!(g.uv_idx, vec![u32::MAX; 3]);
        assert!(g.normals.is_empty() && g.uvs.is_empty());
        assert!(g.notes.iter().any(|n| n.contains("no NORMAL")), "default noted");
        assert!(g.notes.iter().any(|n| n.contains("no TEXCOORD_0")));
    }

    #[test]
    fn interleaved_byte_stride_decodes() {
        // 3 verts x [pos(12B) + nrm(12B)] interleaved -> stride 24, the
        // normal accessor reading at byte 12 within each row
        let mut b = Vec::new();
        for (p, n) in [
            ([0.0f32, 0.0, 0.0], [0.0f32, 1.0, 0.0]),
            ([1.0, 0.0, 0.0], [0.0, 1.0, 0.0]),
            ([0.0, 1.0, 0.0], [0.0, 1.0, 0.0]),
        ] {
            b.extend(f32s(&p));
            b.extend(f32s(&n));
        }
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":{},"byteStride":24}}],
                "accessors":[
                  {{"bufferView":0,"byteOffset":0,"componentType":5126,"count":3,"type":"VEC3"}},
                  {{"bufferView":0,"byteOffset":12,"componentType":5126,"count":3,"type":"VEC3"}}
                ],
                "meshes":[{{"primitives":[{{"mode":4,"attributes":{{"POSITION":0,"NORMAL":1}}}}]}}]}}"#,
            b.len(),
            data_uri(&b),
            b.len()
        );
        let g = load_geometry(doc.as_bytes(), &|_| Err("no external".into())).unwrap();
        assert_eq!(g.positions[1], [1.0, 0.0, 0.0], "stride-0 read");
        assert_eq!(
            g.normals[1],
            [0.0, 1.0, 0.0],
            "stride-12 read (interleave honored)"
        );
    }

    #[test]
    fn multi_primitive_concatenates_like_obj_soup() {
        // two single-triangle primitives sharing ONE tight view; prim 1's
        // accessor rides the view at byteOffset 36 (also exercises
        // accessor.byteOffset)
        let mut b = f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0]);
        b.extend(f32s(&[5.0, 0.0, 0.0, 6.0, 0.0, 0.0, 5.0, 1.0, 0.0]));
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":{}}}],
                "accessors":[
                  {{"bufferView":0,"byteOffset":0,"componentType":5126,"count":3,"type":"VEC3"}},
                  {{"bufferView":0,"byteOffset":36,"componentType":5126,"count":3,"type":"VEC3"}}
                ],
                "meshes":[{{"primitives":[
                  {{"mode":4,"attributes":{{"POSITION":0}}}},
                  {{"mode":4,"attributes":{{"POSITION":1}}}}]}}]}}"#,
            b.len(),
            data_uri(&b),
            b.len()
        );
        let g = load_geometry(doc.as_bytes(), &|_| Err("no external".into())).unwrap();
        assert_eq!(g.positions.len(), 6);
        assert_eq!(g.positions[3], [5.0, 0.0, 0.0], "prim 1's local origin");
        assert_eq!(g.indices, vec![0, 1, 2, 3, 4, 5], "prim 1 re-based by 3");
        assert!(g.notes.iter().any(|n| n.contains("2 primitives concatenated")));
    }

    #[test]
    fn external_bin_data_uri_and_glb_decode_identically() {
        // the three container flavors of the SAME quad
        let payload = quad_payload();
        let pos_len = 4 * 12;
        let nrm_off = pos_len;
        let uv_off = nrm_off + 4 * 12;
        let idx_off = uv_off + 4 * 8;
        let idx_len = 6 * 2;

        // (a) external .bin
        let ext = format!(
            r#"{{"asset":{{"version":"2.0"}},
                "buffers":[{{"byteLength":{},"uri":"quad.bin"}}],
                "bufferViews":[
                  {{"buffer":0,"byteOffset":0,"byteLength":{}}},
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}},
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}},
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}}
                ],
                "accessors":[
                  {{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":1,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":2,"componentType":5126,"count":4,"type":"VEC2"}},
                  {{"bufferView":3,"componentType":5123,"count":6,"type":"SCALAR"}}
                ],
                "meshes":[{{"name":"Quad","primitives":[{{"mode":4,
                  "attributes":{{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2}},"indices":3}}]}}]}}"#,
            payload.len(), pos_len,
            nrm_off, pos_len, uv_off, 4 * 8, idx_off, idx_len
        );
        let g_ext = load_geometry(ext.as_bytes(), &|uri| {
            assert_eq!(uri, "quad.bin");
            Ok(payload.clone())
        })
        .unwrap();

        // (b) data URI (quad_gltf)
        let g_uri =
            load_geometry(quad_gltf().as_bytes(), &|_| Err("no external".into())).unwrap();

        // (c) GLB: 12B header + JSON chunk (padded to 4) + BIN chunk
        let mut json_bytes = quad_gltf()
            .replace(
                &format!(
                    r#""byteLength":{},"uri":"{}""#,
                    payload.len(),
                    data_uri(&payload)
                ),
                &format!(r#""byteLength":{}"#, payload.len()),
            )
            .into_bytes();
        while json_bytes.len() % 4 != 0 {
            json_bytes.push(b' ');
        }
        let mut glb: Vec<u8> = Vec::new();
        glb.extend(b"glTF");
        glb.extend(2u32.to_le_bytes());
        glb.extend(0u32.to_le_bytes()); // total, patched below
        glb.extend((json_bytes.len() as u32).to_le_bytes());
        glb.extend(CHUNK_JSON.to_le_bytes());
        glb.extend(json_bytes);
        glb.extend((payload.len() as u32).to_le_bytes());
        glb.extend(CHUNK_BIN.to_le_bytes());
        glb.extend(&payload);
        let total = glb.len() as u32;
        glb[8..12].copy_from_slice(&total.to_le_bytes());
        let g_glb = load_geometry(&glb, &|_| Err("GLB carries its buffer inline".into())).unwrap();

        assert_eq!(g_ext, g_uri, "external .bin == data URI");
        assert_eq!(g_ext, g_glb, "external .bin == GLB");
    }

    #[test]
    fn glb_unknown_chunk_is_skipped_per_spec() {
        let payload = f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0]);
        let json = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{}}}],
                "bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":{}}}],
                "accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}}],
                "meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}}}}]}}]}}"#,
            payload.len(),
            payload.len()
        );
        let mut jb = json.into_bytes();
        while jb.len() % 4 != 0 {
            jb.push(b' ');
        }
        let mut glb: Vec<u8> = Vec::new();
        glb.extend(b"glTF");
        glb.extend(2u32.to_le_bytes());
        glb.extend(0u32.to_le_bytes());
        glb.extend((jb.len() as u32).to_le_bytes());
        glb.extend(CHUNK_JSON.to_le_bytes());
        glb.extend(jb);
        // a future-chunk: unknown type, skipped per spec
        glb.extend(4u32.to_le_bytes());
        glb.extend(0x55555555u32.to_le_bytes());
        glb.extend([9, 9, 9, 9]);
        glb.extend((payload.len() as u32).to_le_bytes());
        glb.extend(CHUNK_BIN.to_le_bytes());
        glb.extend(&payload);
        let total = glb.len() as u32;
        glb[8..12].copy_from_slice(&total.to_le_bytes());
        let g = load_geometry(&glb, &|_| Err("inline".into())).unwrap();
        assert_eq!(g.indices, vec![0, 1, 2]);
    }

    // ---------- the loud rejection battery ----------

    #[test]
    fn rejections_fire_by_name() {
        // not glTF at all
        expect_gltf_err("{}", "no 'asset' member");
        // bad version
        expect_gltf_err(
            r#"{"asset":{"version":"1.0"},"meshes":[]}"#,
            "only the 2.x core profile",
        );
        // extensionsRequired
        expect_gltf_err(
            r#"{"asset":{"version":"2.0","extensionsRequired":["KHR_draco_mesh_compression"]},"meshes":[]}"#,
            "extensionsRequired [KHR_draco_mesh_compression]",
        );
        // no meshes
        expect_gltf_err(&min_doc(""), "'meshes' is empty");
        // multi-mesh
        expect_gltf_err(
            &min_doc(
                r#"{"name":"A","primitives":[{"attributes":{"POSITION":0}}]},{"name":"B","primitives":[{"attributes":{"POSITION":0}}]}"#,
            ),
            "2 meshes in one file ('A', 'B')",
        );
        // skin: v47 turned the rejection into a door — the pair without
        // a mesh 'skin' still fires, BY NAME, on the new door
        expect_gltf_err(
            &min_doc(
                r#"{"primitives":[{"attributes":{"POSITION":0,"JOINTS_0":1,"WEIGHTS_0":2}}]}"#,
            ),
            "JOINTS_0/WEIGHTS_0 present but the mesh declares no 'skin'",
        );
        // morph: v57 turned the rejection into a door — an EMPTY targets
        // array still fires (a morph door opens for real targets), and the
        // full morph battery lives in the v57 tests below. The base
        // POSITION accessor must resolve (the fire checks run AFTER the
        // base decode), so this rides morph_min_doc, not min_doc.
        expect_gltf_err(
            &morph_min_doc(r#"{"primitives":[{"attributes":{"POSITION":0},"targets":[]}]}"#),
            "'targets' is empty",
        );
        // bad mode
        expect_gltf_err(
            &min_doc(r#"{"primitives":[{"mode":1,"attributes":{"POSITION":0}}]}"#),
            "draw mode 1",
        );
        // unclaimed attribute
        expect_gltf_err(
            &min_doc(
                r#"{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_1":1}}]}"#,
            ),
            "attribute 'TEXCOORD_1'",
        );
        // integer POSITION
        let p = f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0]);
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":{}}}],
                "accessors":[{{"bufferView":0,"componentType":5123,"count":3,"type":"VEC3"}}],
                "meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}}}}]}}]}}"#,
            p.len(),
            data_uri(&p),
            p.len()
        );
        expect_gltf_err(&doc, "f32 (5126) width only");
        // OOB index
        let idx = u16s(&[0, 1, 9]);
        let mut both = p.clone();
        both.extend(idx.clone());
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":{}}},{{"buffer":0,"byteOffset":{},"byteLength":{}}}],
                "accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":3,"type":"SCALAR"}}],
                "meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}},"indices":1}}]}}]}}"#,
            both.len(),
            data_uri(&both),
            p.len(),
            p.len(),
            idx.len()
        );
        expect_gltf_err(&doc, "index 9 out of range (3 vertices");
        // bufferView OOB
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":9999}}],
                "accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}}],
                "meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}}}}]}}]}}"#,
            p.len(),
            data_uri(&p)
        );
        expect_gltf_err(&doc, "holds only");
        // sparse (accessor array present, carrying the sparse entry)
        expect_gltf_err(
            &min_doc(r#"{"primitives":[{"attributes":{"POSITION":0}}]}"#).replace(
                r#""accessors":[]"#,
                r#""accessors":[{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3","sparse":{"count":0}}]"#,
            ),
            "sparse accessors are not claimed",
        );
        // indices byteStride (spec-forbidden interleave): view 0 is a legal
        // 16B-stride position interleave; view 1 is the indices view with a
        // stride — the spec forbids that
        let mut pv = Vec::new();
        for p in [[0.0f32, 0.0, 0.0], [1.0, 0.0, 0.0], [0.0, 1.0, 0.0]] {
            pv.extend(f32s(&p));
            pv.extend([0u8; 4]);
        }
        pv.extend(u16s(&[0, 1, 2])); // indices at byte 48
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":48,"byteStride":16}},{{"buffer":0,"byteOffset":48,"byteLength":6,"byteStride":6}}],
                "accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":3,"type":"SCALAR"}}],
                "meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}},"indices":1}}]}}]}}"#,
            pv.len(),
            data_uri(&pv)
        );
        expect_gltf_err(&doc, "the spec forbids interleaved index data");
        // percent-encoded URI
        expect_gltf_err(
            r#"{"asset":{"version":"2.0"},"buffers":[{"byteLength":4,"uri":"a%20b.bin"}],"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]}"#,
            "percent-encoded URIs are not claimed",
        );
        // non-base64 data URI
        expect_gltf_err(
            r#"{"asset":{"version":"2.0"},"buffers":[{"byteLength":4,"uri":"data:text/plain,AAAA"}],"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]}"#,
            "only base64 buffers",
        );
        // byteLength lie
        expect_gltf_err(
            r#"{"asset":{"version":"2.0"},"buffers":[{"byteLength":100,"uri":"data:application/octet-stream;base64,AAAA"}],"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]}"#,
            "resolved 3 bytes but byteLength says 100",
        );
        // accessor OOB (points past the empty accessors array)
        expect_gltf_err(
            &min_doc(r#"{"primitives":[{"attributes":{"POSITION":7}}]}"#),
            "accessor index 7 out of range",
        );
        // TANGENT
        expect_gltf_err(
            &min_doc(r#"{"primitives":[{"attributes":{"POSITION":0,"TANGENT":1}}]}"#),
            "TANGENT",
        );
        // primitive without POSITION
        expect_gltf_err(
            &min_doc(r#"{"primitives":[{"attributes":{"NORMAL":0}}]}"#),
            "POSITION accessor missing",
        );
        // non-indexed degenerate: 0 vertices, no triangles
        expect_gltf_err(
            &min_doc(r#"{"primitives":[{"attributes":{}}]}"#),
            "POSITION accessor missing",
        );
    }

    #[test]
    fn glb_container_errors_by_name() {
        assert!(is_glb(b"glTF"));
        assert!(!is_glb(b"{"));
        assert!(parse_glb(b"glT").is_err(), "shorter than the header");
        // bad version
        let mut bad = b"glTF".to_vec();
        bad.extend(3u32.to_le_bytes());
        bad.extend(12u32.to_le_bytes());
        let e = parse_glb(&bad).unwrap_err();
        assert!(e.contains("container version 3"), "{}", e);
        // truncated chunk (total honest: the chunk header lies)
        let mut tr = b"glTF".to_vec();
        tr.extend(2u32.to_le_bytes());
        tr.extend(20u32.to_le_bytes()); // 12 header + 8 chunk header
        tr.extend(100u32.to_le_bytes()); // claims 100 bytes of payload
        tr.extend(CHUNK_JSON.to_le_bytes());
        let e = parse_glb(&tr).unwrap_err();
        assert!(e.contains("claims"), "{}", e);
        // total-length lie
        let mut lie = b"glTF".to_vec();
        lie.extend(2u32.to_le_bytes());
        lie.extend(999u32.to_le_bytes());
        let e = parse_glb(&lie).unwrap_err();
        assert!(e.contains("header says"), "{}", e);
        // JSON chunk without BIN is legal only if buffers[0].uri exists;
        // a JSON-only GLB with a uri-less buffer says so by name
        let mut glb: Vec<u8> = Vec::new();
        let json = r#"{"asset":{"version":"2.0"},"buffers":[{"byteLength":4}],"meshes":[{"primitives":[{"attributes":{"POSITION":0}}]}]}"#;
        let mut jb = json.as_bytes().to_vec();
        while jb.len() % 4 != 0 {
            jb.push(b' ');
        }
        glb.extend(b"glTF");
        glb.extend(2u32.to_le_bytes());
        glb.extend(0u32.to_le_bytes());
        glb.extend((jb.len() as u32).to_le_bytes());
        glb.extend(CHUNK_JSON.to_le_bytes());
        glb.extend(jb);
        let total = glb.len() as u32;
        glb[8..12].copy_from_slice(&total.to_le_bytes());
        let e = load_geometry(&glb, &|_| Err("inline".into())).unwrap_err();
        assert!(e.contains("no uri and this is not a GLB"), "{}", e);
    }

    // ---------- the rung's gate: the two-door proof ----------

    #[test]
    fn two_doors_meet_byte_identical_fgm1() {
        // THE RUNG'S CONTRACT: the same geometry entering through the OBJ
        // text door and the glTF data-URI door must weld to the same tables
        // and forge BYTE-IDENTICAL FGM1 sections — the meshlet/LOD chain
        // has never seen a filename.
        use crate::forge::mesh::{self, MeshPolicy};

        // the OBJ door: split vt/vn tables, per-corner indices (v23.2)
        let obj_text = "v 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nvn 0 0 1\nvt 0 0\nvt 1 0\nvt 1 1\nvt 0 1\nf 1/1/1 2/2/1 3/3/1\nf 1/1/1 3/3/1 4/4/1\n";
        let m_obj = mesh::parse_obj(obj_text).unwrap();

        // the glTF door: per-vertex attributes, one shared index
        let g = load_geometry(quad_gltf().as_bytes(), &|_| Err("inline".into())).unwrap();
        let m_gltf = mesh::gltf_to_mesh_in(g);

        // the source layouts genuinely differ (different door models)...
        assert_ne!(m_obj, m_gltf, "the doors speak different layouts");
        // ...and meet at the weld seam: identical forged output, byte-exact
        let policy = MeshPolicy::default();
        let f_obj = mesh::forge_mesh("Quad", &m_obj, None, &policy).unwrap();
        let f_gltf = mesh::forge_mesh("Quad", &m_gltf, None, &policy).unwrap();
        assert_eq!(
            mesh::emit(&f_obj),
            mesh::emit(&f_gltf),
            "the two doors must forge byte-identical FGM1"
        );
        assert_eq!(
            f_obj.packed.len() / mesh::VERT_BYTES,
            4,
            "the quad welds to 4 verts"
        );
        assert_eq!(f_obj.indices.len(), 6, "two triangles");
    }

    #[test]
    fn two_doors_position_only_synthesize_identical_fgm1() {
        // THE NO-NORMALS RULE IS SHARED: an OBJ without vn and a glTF
        // without a NORMAL attribute synthesize the same flat per-triangle
        // normals (mesh.rs::synthesize_flat_normals — the 0.71-deg class
        // first caught at forge scale on the lattice fixture) and forge
        // byte-identical FGM1.
        use crate::forge::mesh::{self, MeshPolicy};
        let obj_text = "v 0 0 0\nv 16 0 0\nv 16 16 0\nv 0 16 0\nv 8 8 8\nf 1 2 3\nf 1 3 4\nf 1 2 5\n";
        let m_obj = mesh::parse_obj(obj_text).unwrap();
        assert!(!m_obj.normals.is_empty(), "OBJ synthesized flat normals");

        // the glTF twin: same positions, same triangle order, NO NORMAL
        let positions: Vec<f32> = vec![
            0.0, 0.0, 0.0, 16.0, 0.0, 0.0, 16.0, 16.0, 0.0, 0.0, 16.0, 0.0, 8.0, 8.0, 8.0,
        ];
        let indices: Vec<u16> = vec![0, 1, 2, 0, 2, 3, 0, 1, 4];
        let mut buf: Vec<u8> = Vec::new();
        for x in &positions {
            buf.extend_from_slice(&x.to_le_bytes());
        }
        for x in &indices {
            buf.extend_from_slice(&x.to_le_bytes());
        }
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":60}},{{"buffer":0,"byteOffset":60,"byteLength":18}}],
                "accessors":[{{"bufferView":0,"componentType":5126,"count":5,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":9,"type":"SCALAR"}}],
                "meshes":[{{"primitives":[{{"mode":4,"attributes":{{"POSITION":0}},"indices":1}}]}}]}}"#,
            buf.len(),
            data_uri(&buf)
        );
        let g = load_geometry(doc.as_bytes(), &|_| Err("inline".into())).unwrap();
        assert!(g.normals.is_empty(), "geometry level: no normals decoded");
        assert!(g.notes.iter().any(|n| n.contains("flat per-triangle normals")));
        let m_gltf = mesh::gltf_to_mesh_in(g);
        assert_eq!(m_gltf.normals.len(), 5, "the bridge synthesized");
        assert_eq!(m_gltf.n_idx, m_gltf.indices);

        let policy = MeshPolicy::default();
        let f_obj = mesh::forge_mesh("T", &m_obj, None, &policy).unwrap();
        let f_gltf = mesh::forge_mesh("T", &m_gltf, None, &policy).unwrap();
        assert_eq!(
            mesh::emit(&f_obj),
            mesh::emit(&f_gltf),
            "position-only geometry must forge byte-identically through both doors"
        );
    }

    // ---------- v47: the skinned door ----------

    fn u8s(v: &[u8]) -> Vec<u8> {
        v.to_vec()
    }

    /// The two-joint skinned quad's canonical buffer, regions at fixed
    /// offsets: positions 4x VEC3 f32 @0 (48B), indices 6x u16 @48 (12B),
    /// JOINTS_0 4x VEC4 u8 @60 (16B), WEIGHTS_0 4x VEC4 f32 @76 (64B),
    /// IBM 2x MAT4 f32 @140 (128B). Vert 2 is the 50/50 blend class.
    const SK_IDX_OFF: usize = 48;
    const SK_JNT_OFF: usize = 60;
    const SK_WGT_OFF: usize = 76;
    const SK_IBM_OFF: usize = 140;

    fn skinned_quad_payload() -> Vec<u8> {
        let mut b = f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0]);
        b.extend(u16s(&[0, 1, 2, 0, 2, 3]));
        b.extend(u8s(&[
            0, 0, 0, 0, // vert 0 -> joint 0
            0, 0, 0, 0, // vert 1 -> joint 0
            0, 1, 0, 0, // vert 2 -> joints 0,1 (the blend)
            1, 1, 1, 1, // vert 3 -> joint 1 (padded slots repeat the id)
        ]));
        b.extend(f32s(&[
            1.0, 0.0, 0.0, 0.0, // vert 0
            1.0, 0.0, 0.0, 0.0, // vert 1
            0.5, 0.5, 0.0, 0.0, // vert 2 (the blend)
            1.0, 0.0, 0.0, 0.0, // vert 3
        ]));
        for _ in 0..2 {
            b.extend(f32s(&[
                1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
            ]));
        }
        debug_assert_eq!(b.len(), SK_IBM_OFF + 128);
        b
    }

    /// The skinned quad wrapped as a .gltf doc. `variant` tweaks DOC fields
    /// only ("", "no_ibm", "ibm_short", "two_skins", "skin_oob",
    /// "skin1_no_ibm", "no_nodes", "no_mesh_skin", "prim_unskinned",
    /// "joints_only", "joints1", "joints_short", "joints_f32",
    /// "weights_u8", "no_skins_array", "with_anims", "u16_joints");
    /// payload-level lies (weights that do not sum, OOB joint ids, NaN
    /// IBMs, u16 joint data) are patched by the tests before calling this.
    /// v62: "two_skins" is now the POSITIVE multi-skin doc (the mesh rigs
    /// skin 0; skin 1's differently-shaped presence is inert);
    /// "skin_oob" (index 2 over 2 skins) and "skin1_no_ibm" (the label
    /// law) are the multi-skin class's own fires.
    fn skin_doc(payload: &[u8], variant: &str) -> String {
        let ibm_len = 128;
        let (jnt_ct, jnt_type, jnt_view_len) = match variant {
            "joints_short" => (3, 5121, 12),
            "joints_f32" => (4, 5126, 16),
            "u16_joints" => (4, 5123, 32),
            _ => (4, 5121, 16),
        };
        let (wgt_type, wgt_view_len) = match variant {
            "weights_u8" => (5121, 16),
            _ => (5126, 64),
        };
        let ibm_acc_count = if variant == "ibm_short" { 1 } else { 2 };
        let ibm_view_len = if variant == "ibm_short" { 64 } else { ibm_len };
        let skin_json = match variant {
            "no_ibm" => r#"{"joints":[0,1],"skeleton":0}"#.to_string(),
            _ => r#"{"joints":[0,1],"skeleton":0,"inverseBindMatrices":4}"#.to_string(),
        };
        let skins_field = match variant {
            "no_skins_array" => "".to_string(),
            "two_skins" | "skin_oob" => format!(
                r#""skins":[{},{{"joints":[0],"inverseBindMatrices":4}}],"#,
                skin_json
            ),
            "skin1_no_ibm" => format!(r#""skins":[{},{{"joints":[0]}}],"#, skin_json),
            _ => format!(r#""skins":[{}],"#, skin_json),
        };
        let nodes_json = match variant {
            "no_nodes" => r#"[{"name":"only"}]"#,
            _ => r#"[{"name":"j0"},{"name":"j1"}]"#,
        };
        let mesh_skin_field = match variant {
            "no_mesh_skin" => "",
            "skin_oob" => r#""skin":2,"#,
            "skin1_no_ibm" => r#""skin":1,"#,
            _ => r#""skin":0,"#,
        };
        let attrs_json = match variant {
            "prim_unskinned" => r#""POSITION":0"#.to_string(),
            "joints_only" => r#""POSITION":0,"JOINTS_0":2"#.to_string(),
            "joints1" => r#""POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3,"JOINTS_1":2"#.to_string(),
            _ => r#""POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3"#.to_string(),
        };
        let anims_field = match variant {
            "with_anims" => r#""animations":[{"channels":[]}],"#,
            _ => "",
        };
        format!(
            r#"{{"asset":{{"version":"2.0"}},{}{}"nodes":{},
                "buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[
                  {{"buffer":0,"byteOffset":0,"byteLength":48}},
                  {{"buffer":0,"byteOffset":{},"byteLength":12}},
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}},
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}},
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}}
                ],
                "accessors":[
                  {{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},
                  {{"bufferView":2,"componentType":{},"count":{},"type":"VEC4"}},
                  {{"bufferView":3,"componentType":{},"count":4,"type":"VEC4"}},
                  {{"bufferView":4,"componentType":5126,"count":{},"type":"MAT4"}}
                ],
                "meshes":[{{"name":"SkinQuad",{}"primitives":[{{"mode":4,
                  "attributes":{{{}}},"indices":1}}]}}]}}"#,
            anims_field,
            skins_field,
            nodes_json,
            payload.len(),
            data_uri(payload),
            SK_IDX_OFF,
            SK_JNT_OFF, jnt_view_len,
            SK_WGT_OFF, wgt_view_len,
            SK_IBM_OFF, ibm_view_len,
            jnt_type, jnt_ct,
            wgt_type,
            ibm_acc_count,
            mesh_skin_field,
            attrs_json,
        )
    }

    fn skinned_quad_gltf(variant: &str) -> String {
        skin_doc(&skinned_quad_payload(), variant)
    }

    fn load_skin_doc(doc: &str) -> Result<GltfGeometry, String> {
        load_geometry(doc.as_bytes(), &|_| Err("inline".into()))
    }

    #[test]
    fn skin_decodes_two_joint_rig() {
        let g = load_skin_doc(&skinned_quad_gltf("")).unwrap();
        assert!(is_skinned(&g), "the rig landed");
        assert_eq!(g.joints.len(), 4, "per-vertex joints");
        assert_eq!(g.joints[0], [0, 0, 0, 0]);
        assert_eq!(g.joints[2], [0, 1, 0, 0], "vert 2 carries the blend pair");
        assert_eq!(g.joints[3], [1, 1, 1, 1], "padded slots repeat the id");
        assert_eq!(g.weights[0], [1.0, 0.0, 0.0, 0.0]);
        assert_eq!(g.weights[2], [0.5, 0.5, 0.0, 0.0], "the raw f32 blend");
        assert_eq!(g.joint_mats.len(), 2, "two IBMs");
        assert_eq!(g.joint_mats[0][0], 1.0, "identity IBM");
        assert_eq!(g.joint_mats[0][15], 1.0);
        assert_eq!(g.joint_mats[1][5], 1.0);
        assert!(
            g.notes.iter().any(|n| n.contains("the rig landed — 2 joints")),
            "rig note: {}",
            g.notes.join("; ")
        );
        assert!(g.notes.iter().any(|n| n.contains("skin.skeleton accepted but unused")));
    }

    #[test]
    fn two_skins_resolve_per_mesh_the_v62_landing() {
        // THE v62 PIN-MOVE: v61's wholesale "2 skins in one file" fire
        // retired — the mesh's own `skin` member resolves its rig. This
        // doc carries a second, differently-shaped skin (1 joint) that
        // the mesh never names: its presence is INERT (the landing is
        // field-for-field the single-skin doc's), and the resolution
        // note names skin 0 of 2.
        let g = load_skin_doc(&skinned_quad_gltf("two_skins")).unwrap();
        let solo = load_skin_doc(&skinned_quad_gltf("")).unwrap();
        assert!(is_skinned(&g), "the rig landed through the multi-skin file");
        assert_eq!(g.joints, solo.joints, "the per-vertex decode rides skin 0's joint list");
        assert_eq!(g.weights, solo.weights);
        assert_eq!(
            g.joint_mats, solo.joint_mats,
            "skin 0's 2-joint IBM table, not skin 1's 1-joint shape"
        );
        assert_eq!(g.joint_parents, solo.joint_parents);
        assert_eq!(g.joint_rest_tr, solo.joint_rest_tr);
        assert_eq!(g.joint_rest_rq, solo.joint_rest_rq);
        assert!(
            g.notes.iter().any(|n| n.contains(
                "the rig is skin 0 of 2 in this file (the mesh's own 'skin' member resolves it — the per-mesh skin law)"
            )),
            "the resolution note: {}",
            g.notes.join("; ")
        );
        assert!(
            !solo.notes.iter().any(|n| n.contains("skin 0 of 2")),
            "a 1-skin file carries no resolution note (nothing to name)"
        );
    }

    /// v62: the multi-mesh/multi-skin doc — THREE meshes over one quad
    /// payload: 'Arm' rigs skin 0 (2 joints, identity IBMs — the standing
    /// quad landing), 'Leg' rigs skin 1 (ONE joint, node 1, its OWN IBM
    /// accessor carrying a DISTINCT translation matrix), 'Prop' declares
    /// no skin at all (the mixed-file law: a static selection beside
    /// rigs lands static with the note). The si != 0 retirement's
    /// CONTENT pin: the Leg rig's fields are SKIN 1's, not skin 0's.
    fn two_mesh_two_skin_payload() -> Vec<u8> {
        let mut b = skinned_quad_payload(); // through SK_IBM_OFF + 128
        // JOINTS_B: all four verts rigid on skin 1's slot 0 (node 1)
        b.extend(u8s(&[0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]));
        // WEIGHTS_B: rigid [1, 0, 0, 0] x 4
        for _ in 0..4 {
            b.extend(f32s(&[1.0, 0.0, 0.0, 0.0]));
        }
        // IBM_B: ONE matrix, a DISTINCT translation (4, 0, 0) — cell 12
        // pins that skin 1's IBM (not skin 0's identity) landed
        b.extend(f32s(&[
            1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 4.0, 0.0, 0.0, 1.0,
        ]));
        b
    }

    fn two_mesh_two_skin_doc() -> String {
        let p = two_mesh_two_skin_payload();
        let jnt_b_off = SK_IBM_OFF + 128;
        let wgt_b_off = jnt_b_off + 16;
        let ibm_b_off = wgt_b_off + 64;
        format!(
            r#"{{"asset":{{"version":"2.0"}},
                "nodes":[{{"name":"j0"}},{{"name":"j1"}}],
                "skins":[{{"joints":[0,1],"skeleton":0,"inverseBindMatrices":4}},
                         {{"joints":[1],"inverseBindMatrices":7}}],
                "buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[
                  {{"buffer":0,"byteOffset":0,"byteLength":48}},
                  {{"buffer":0,"byteOffset":{},"byteLength":12}},
                  {{"buffer":0,"byteOffset":{},"byteLength":16}},
                  {{"buffer":0,"byteOffset":{},"byteLength":64}},
                  {{"buffer":0,"byteOffset":{},"byteLength":128}},
                  {{"buffer":0,"byteOffset":{},"byteLength":16}},
                  {{"buffer":0,"byteOffset":{},"byteLength":64}},
                  {{"buffer":0,"byteOffset":{},"byteLength":64}}
                ],
                "accessors":[
                  {{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},
                  {{"bufferView":2,"componentType":5121,"count":4,"type":"VEC4"}},
                  {{"bufferView":3,"componentType":5126,"count":4,"type":"VEC4"}},
                  {{"bufferView":4,"componentType":5126,"count":2,"type":"MAT4"}},
                  {{"bufferView":5,"componentType":5121,"count":4,"type":"VEC4"}},
                  {{"bufferView":6,"componentType":5126,"count":4,"type":"VEC4"}},
                  {{"bufferView":7,"componentType":5126,"count":1,"type":"MAT4"}}
                ],
                "meshes":[
                  {{"name":"Arm","skin":0,"primitives":[{{"mode":4,
                    "attributes":{{"POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3}},"indices":1}}]}},
                  {{"name":"Leg","skin":1,"primitives":[{{"mode":4,
                    "attributes":{{"POSITION":0,"JOINTS_0":5,"WEIGHTS_0":6}},"indices":1}}]}},
                  {{"name":"Prop","primitives":[{{"mode":4,
                    "attributes":{{"POSITION":0}},"indices":1}}]}}
                ]}}"#,
            p.len(),
            data_uri(&p),
            SK_IDX_OFF,
            SK_JNT_OFF,
            SK_WGT_OFF,
            SK_IBM_OFF,
            jnt_b_off,
            wgt_b_off,
            ibm_b_off,
        )
    }

    #[test]
    fn multi_skin_selection_lands_each_meshs_own_rig() {
        // THE v62 LANDING: one file, two skins, two skinned meshes — each
        // #mesh-name selection rigs ITS OWN skin (the per-mesh skin law).
        // 'Arm' (skin 0) lands the standing 2-joint quad rig; 'Leg'
        // (skin 1, si != 0 — the retired "only skin 0" fire) lands a
        // 1-joint rig whose IBM is skin 1's DISTINCT translation matrix.
        let doc = two_mesh_two_skin_doc();
        let arm = load_sel_doc(&doc, "Arm").unwrap();
        assert!(is_skinned(&arm), "Arm rigs");
        assert_eq!(arm.joint_mats.len(), 2, "skin 0's joint count");
        assert_eq!(arm.joints[2], [0, 1, 0, 0], "the standing quad blend pair");
        assert_eq!(arm.weights[2], [0.5, 0.5, 0.0, 0.0]);
        assert_eq!(arm.joint_mats[0][0], 1.0, "skin 0's identity IBM");
        assert_eq!(arm.joint_mats[1][15], 1.0);
        assert!(
            arm.notes.iter().any(|n| n.contains(
                "'Arm' selected by #mesh-name (1 of 3 meshes in this file)"
            )),
            "the selection note: {}",
            arm.notes.join("; ")
        );
        assert!(
            arm.notes.iter().any(|n| n.contains(
                "the rig is skin 0 of 2 in this file"
            )),
            "the resolution note names skin 0: {}",
            arm.notes.join("; ")
        );

        let leg = load_sel_doc(&doc, "Leg").unwrap();
        assert!(is_skinned(&leg), "Leg rigs");
        assert_eq!(leg.joint_mats.len(), 1, "skin 1's joint count (1), not skin 0's (2)");
        assert_eq!(leg.joints.len(), 4, "per-vertex decode on Leg's own prims");
        assert_eq!(leg.joints[0], [0, 0, 0, 0], "rigid on skin 1's slot 0");
        assert_eq!(leg.weights[0], [1.0, 0.0, 0.0, 0.0]);
        assert_eq!(
            leg.joint_mats[0][12], 4.0,
            "skin 1's DISTINCT translation IBM landed (cell 12), not skin 0's identity"
        );
        assert!(
            leg.notes.iter().any(|n| n.contains(
                "the rig is skin 1 of 2 in this file (the mesh's own 'skin' member resolves it — the per-mesh skin law)"
            )),
            "the resolution note names skin 1: {}",
            leg.notes.join("; ")
        );
        assert_ne!(arm.joint_mats.len(), leg.joint_mats.len(), "two genuinely different rigs");
    }

    #[test]
    fn mixed_file_static_selection_lands_static_with_the_note() {
        // THE MIXED-FILE LAW: 'Prop' declares no `skin` in a file carrying
        // two — a deliberate static mesh (the prop beside the rigs). It
        // lands STATIC with the note naming the law; the single-mesh
        // lost-binding class keeps its fire (pinned in the rejection
        // battery's no_mesh_skin row).
        let doc = two_mesh_two_skin_doc();
        let prop = load_sel_doc(&doc, "Prop").unwrap();
        assert!(!is_skinned(&prop), "the prop lands static");
        assert!(prop.joints.is_empty() && prop.weights.is_empty());
        assert!(prop.joint_mats.is_empty());
        assert_eq!(prop.positions.len(), 4, "the geometry still lands");
        assert_eq!(prop.indices.len(), 6);
        assert!(
            prop.notes.iter().any(|n| n.contains(
                "mesh 'Prop' carries no 'skin' in a file with 2 skin(s) — landing STATIC (the mixed-file law: skins bind per-mesh; this selection is the prop beside the rigs)"
            )),
            "the mixed-file note: {}",
            prop.notes.join("; ")
        );
    }

    #[test]
    fn skin_glb_flavor_decodes_identically() {
        let g_gltf = load_skin_doc(&skinned_quad_gltf("")).unwrap();
        let payload = skinned_quad_payload();
        let mut json_bytes = skinned_quad_gltf("")
            .replace(
                &format!(
                    r#""byteLength":{},"uri":"{}""#,
                    payload.len(),
                    data_uri(&payload)
                ),
                &format!(r#""byteLength":{}"#, payload.len()),
            )
            .into_bytes();
        while json_bytes.len() % 4 != 0 {
            json_bytes.push(b' ');
        }
        let mut glb: Vec<u8> = Vec::new();
        glb.extend(b"glTF");
        glb.extend(2u32.to_le_bytes());
        glb.extend(0u32.to_le_bytes());
        glb.extend((json_bytes.len() as u32).to_le_bytes());
        glb.extend(CHUNK_JSON.to_le_bytes());
        glb.extend(json_bytes);
        glb.extend((payload.len() as u32).to_le_bytes());
        glb.extend(CHUNK_BIN.to_le_bytes());
        glb.extend(&payload);
        let total = glb.len() as u32;
        glb[8..12].copy_from_slice(&total.to_le_bytes());
        let g_glb = load_geometry(&glb, &|_| Err("GLB carries its buffer inline".into())).unwrap();
        assert_eq!(g_gltf, g_glb, ".gltf == .glb for a skinned import");
    }

    #[test]
    fn skin_u16_joints_land_identically() {
        // rebuild the joints region as u16 VEC4 (8B/vertex), weights shift
        let mut p = skinned_quad_payload();
        p.truncate(SK_JNT_OFF);
        p.extend(u16s(&[0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 1, 1, 1, 1]));
        p.extend(f32s(&[
            1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.5, 0.5, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0,
        ]));
        for _ in 0..2 {
            p.extend(f32s(&[
                1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0,
            ]));
        }
        // the shifted weights/IBM views must follow the payload
        let doc = skin_doc(&p, "u16_joints")
            .replace(
                r#"{"buffer":0,"byteOffset":76,"byteLength":64}"#,
                r#"{"buffer":0,"byteOffset":92,"byteLength":64}"#,
            )
            .replace(
                r#"{"buffer":0,"byteOffset":140,"byteLength":128}"#,
                r#"{"buffer":0,"byteOffset":156,"byteLength":128}"#,
            );
        let g_u8 = load_skin_doc(&skinned_quad_gltf("")).unwrap();
        let g_u16 = load_skin_doc(&doc).unwrap();
        assert_eq!(g_u8, g_u16, "u8 and in-range u16 JOINTS_0 land the same");
    }

    #[test]
    fn skin_doc_rejection_battery_by_name() {
        expect_gltf_err(&skinned_quad_gltf("no_ibm"), "no 'inverseBindMatrices'");
        expect_gltf_err(&skinned_quad_gltf("ibm_short"), "inverseBindMatrices count 1 != joints count 2");
        // v62: the wholesale "2 skins in one file" fire RETIRED (the
        // per-mesh skin resolution — two_skins_resolve_per_mesh_the_v62_landing
        // is the positive pin). The multi-skin class's own fires keep
        // biting, each BY NAME:
        expect_gltf_err(
            &skinned_quad_gltf("skin_oob"),
            "'skin' index 2 out of range (2 skins)",
        );
        expect_gltf_err(
            &skinned_quad_gltf("skin1_no_ibm"),
            "skin 1: no 'inverseBindMatrices'",
        );
        expect_gltf_err(&skinned_quad_gltf("no_nodes"), "joints[1] = node 1 out of range (1 nodes)");
        expect_gltf_err(
            &skinned_quad_gltf("no_mesh_skin"),
            "skins present but mesh 'SkinQuad' declares no 'skin'",
        );
        expect_gltf_err(&skinned_quad_gltf("prim_unskinned"), "skins EVERY primitive");
        expect_gltf_err(&skinned_quad_gltf("joints_only"), "JOINTS_0 without WEIGHTS_0");
        expect_gltf_err(
            &skinned_quad_gltf("joints1"),
            "more than 4 influences per vertex is not claimed",
        );
        expect_gltf_err(&skinned_quad_gltf("joints_short"), "JOINTS_0 count 3 != POSITION count 4");
        expect_gltf_err(&skinned_quad_gltf("joints_f32"), "JOINTS_0 componentType 5126");
        expect_gltf_err(&skinned_quad_gltf("weights_u8"), "f32 (5126) width only");
        expect_gltf_err(
            &skinned_quad_gltf("no_skins_array"),
            "'skin' index 0 but the file has no 'skins' array",
        );
    }

    #[test]
    fn skin_payload_lies_fire_by_name() {
        // (a) unnormalized weights: vert 1 sums to 0.5
        let mut p = skinned_quad_payload();
        p.splice(SK_WGT_OFF + 16..SK_WGT_OFF + 32, f32s(&[0.25, 0.25, 0.0, 0.0]));
        expect_gltf_err(&skin_doc(&p, ""), "sums to 0.5");
        // (b) a negative weight that still sums to 1.0
        let mut p = skinned_quad_payload();
        p.splice(SK_WGT_OFF + 16..SK_WGT_OFF + 32, f32s(&[1.5, -0.5, 0.0, 0.0]));
        expect_gltf_err(&skin_doc(&p, ""), "negative or non-finite weight");
        // (c) a joint id beyond the skin's joint list (vert 3, slot 0)
        let mut p = skinned_quad_payload();
        p[SK_JNT_OFF + 12] = 2;
        expect_gltf_err(&skin_doc(&p, ""), "slot 0 = 2 out of range (2 joints");
        // (d) a non-finite IBM cell (joint 1, cell 0)
        let mut p = skinned_quad_payload();
        let nan = f32::NAN.to_le_bytes();
        p[SK_IBM_OFF + 64..SK_IBM_OFF + 68].copy_from_slice(&nan);
        expect_gltf_err(&skin_doc(&p, ""), "non-finite cell");
    }

    #[test]
    fn skin_over_256_joints_fires_by_name() {
        let joints: Vec<String> = (0..257).map(|i| i.to_string()).collect();
        let nodes: Vec<String> = (0..257).map(|_| "{}".to_string()).collect();
        let payload = skinned_quad_payload();
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"nodes":[{}],"skins":[{{"joints":[{}],"inverseBindMatrices":4}}],"buffers":[{{"byteLength":{},"uri":"{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":48}},{{"buffer":0,"byteOffset":48,"byteLength":12}},{{"buffer":0,"byteOffset":60,"byteLength":16}},{{"buffer":0,"byteOffset":76,"byteLength":64}},{{"buffer":0,"byteOffset":140,"byteLength":128}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},{{"bufferView":2,"componentType":5121,"count":4,"type":"VEC4"}},{{"bufferView":3,"componentType":5126,"count":4,"type":"VEC4"}},{{"bufferView":4,"componentType":5126,"count":2,"type":"MAT4"}}],"meshes":[{{"skin":0,"primitives":[{{"mode":4,"attributes":{{"POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3}},"indices":1}}]}}]}}"#,
            nodes.join(","),
            joints.join(","),
            payload.len(),
            data_uri(&payload),
        );
        expect_gltf_err(&doc, "the LILA rig claims <= 256");
    }

    #[test]
    fn skin_empty_clip_fires_by_name() {
        // v48: a clip with NO channels is degenerate content — it fired a
        // drop NOTE in v47 (clips were the follow-up); now that clips land,
        // an empty clip is a NAMED fire
        expect_gltf_err(&skinned_quad_gltf("with_anims"), "carries no channels");
    }

    // ---------- v48: the clips door — the chassis + clip landing battery ----------

    /// The clips payload: the skinned quad + the clip data (f32 LE, glTF
    /// byte order). Offsets are computed from the skin payload's own end.
    fn clips_payload(variant: &str) -> Vec<u8> {
        let mut b = skinned_quad_payload();
        let s45 = 0.70710678f32;
        let times0: Vec<f32> = match variant {
            "negative_time" => vec![-0.5, 1.0, 2.0],
            "flat_times" => vec![0.0, 1.0, 1.0],
            "nan_time" => vec![f32::NAN, 1.0, 2.0],
            _ => vec![0.0, 1.0, 2.0],
        };
        b.extend(f32s(&times0));
        let rot0: Vec<f32> = match variant {
            "nonunit_quat" => vec![0.9, 0.0, 0.0, 0.1, 0.9, 0.0, 0.0, 0.1, 0.9, 0.0, 0.0, 0.1],
            "nan_out" => vec![f32::NAN, 0.0, 0.0, 1.0, 0.0, s45, 0.0, s45, 0.0, 1.0, 0.0, 0.0],
            _ => vec![0.0, 0.0, 0.0, 1.0, 0.0, s45, 0.0, s45, 0.0, 1.0, 0.0, 0.0],
        };
        b.extend(f32s(&rot0));
        b.extend(f32s(&[-2.0, 0.0, 0.0, -2.0, 0.0, 0.0, -6.0, 0.0, 0.0]));
        b.extend(f32s(&[0.0, 2.0]));
        b.extend(f32s(&[4.0, 4.0, 0.0, 12.0, 4.0, 0.0]));
        if variant == "grid_diverge" {
            b.extend(f32s(&[0.0, 1.0, 3.0]));
        }
        b
    }

    /// The clips .gltf: the skinned quad + a node CHAIN (j1 child of j0, rest
    /// TRS on both) + TWO clips (c0 "swing" rotates+translates j0 with j1 as
    /// the constant track; c1 "shift" translates j1 on its own grid).
    /// `variant` tweaks DOC fields only; payload lies are patched by
    /// clips_payload.
    fn clips_doc(variant: &str) -> String {
        let payload = clips_payload(variant);
        let skin_len = skinned_quad_payload().len();
        let off = |n: usize| skin_len + n;
        let has_t2 = variant == "grid_diverge";
        let rot_acc_count = if variant == "outcount" { 2 } else { 3 };
        let nodes_json: &str = match variant {
            "matrix_joint" => r#"[{"translation":[-2,0,0],"children":[1],"matrix":[1,0,0,0,0,1,0,0,0,0,1,0,0,0,0,1]},{"translation":[4,4,0]}]"#,
            "scaled_joint" => r#"[{"translation":[-2,0,0],"children":[1],"scale":[2,1,1]},{"translation":[4,4,0]}]"#,
            "scaled_ancestor" => r#"[{"translation":[-2,0,0],"children":[1]},{"translation":[4,4,0]},{"scale":[2,1,1],"children":[0]}]"#,
            "identity_ancestor" | "nonrig_only" | "nonrig_mixed" => {
                r#"[{"translation":[-2,0,0],"children":[1]},{"translation":[4,4,0]},{"name":"scene_node"}]"#
            }
            "no_children" => r#"[{"translation":[-2,0,0]},{"translation":[4,4,0]}]"#,
            _ => r#"[{"translation":[-2,0,0],"children":[1]},{"translation":[4,4,0]}]"#,
        };
        let joints_json = if variant == "reorder" {
            r#""joints":[1,0]"#
        } else {
            r#""joints":[0,1]"#
        };
        // channels: the base clip c0 animates node 0 rotation + translation
        let (c0_ch0, c0_ch1): (&str, &str) = match variant {
            "path_scale" => (r#"{"sampler":0,"target":{"node":0,"path":"scale"}}"#, r#"{"sampler":1,"target":{"node":0,"path":"translation"}}"#),
            "path_weights" => (r#"{"sampler":0,"target":{"node":0,"path":"weights"}}"#, r#"{"sampler":1,"target":{"node":0,"path":"translation"}}"#),
            "path_bad" => (r#"{"sampler":0,"target":{"node":0,"path":"shear"}}"#, r#"{"sampler":1,"target":{"node":0,"path":"translation"}}"#),
            "sampler_oob" => (r#"{"sampler":5,"target":{"node":0,"path":"rotation"}}"#, r#"{"sampler":1,"target":{"node":0,"path":"translation"}}"#),
            "target_no_node" => (r#"{"sampler":0,"target":{"path":"rotation"}}"#, r#"{"sampler":1,"target":{"node":0,"path":"translation"}}"#),
            "dup_channel" => (r#"{"sampler":0,"target":{"node":0,"path":"rotation"}}"#, r#"{"sampler":0,"target":{"node":0,"path":"rotation"}}"#),
            "nonrig_only" => (r#"{"sampler":0,"target":{"node":2,"path":"rotation"}}"#, r#"{"sampler":1,"target":{"node":2,"path":"translation"}}"#),
            "nonrig_mixed" => (r#"{"sampler":0,"target":{"node":0,"path":"rotation"}}"#, r#"{"sampler":1,"target":{"node":2,"path":"translation"}}"#),
            _ => (r#"{"sampler":0,"target":{"node":0,"path":"rotation"}}"#, r#"{"sampler":1,"target":{"node":0,"path":"translation"}}"#),
        };
        let channels_json = match variant {
            "empty_clip" => r#""channels":[]"#.to_string(),
            "no_channels" => String::new(),
            _ => format!(r#""channels":[{},{}]"#, c0_ch0, c0_ch1),
        };
        let samp0_input = if variant == "grid_diverge" { 10 } else { 5 };
        let interp0 = match variant {
            "step" => r#","interpolation":"STEP""#,
            "cubicspline" => r#","interpolation":"CUBICSPLINE""#,
            _ => "",
        };
        let interp1 = if variant == "step" || variant == "cubicspline" {
            r#","interpolation":"STEP""#
        } else {
            ""
        };
        let samplers_json = if variant == "no_samplers" {
            String::new()
        } else {
            format!(
                r#""samplers":[{{"input":{},"output":6{}}},{{"input":5,"output":7{}}},{{"input":8,"output":9}}]"#,
                samp0_input, interp0, interp1
            )
        };
        let name_json = match variant {
            "no_name" => "",
            "bad_name" => r#""name":5"#,
            _ => r#""name":"swing""#,
        };
        // compose clip 0 from its present fields, comma-joined (no trailing
        // commas — the strict JSON reader rejects them)
        let parts: Vec<&str> = [name_json, &samplers_json, &channels_json]
            .iter()
            .filter(|p| !p.is_empty())
            .copied()
            .collect();
        let clip0 = format!("{{{}}}", parts.join(","));
        let clip1 = r#"{"name":"shift","channels":[{"sampler":0,"target":{"node":1,"path":"translation"}}],"samplers":[{"input":8,"output":9}]}"#;
        let anims_field = if variant == "static_anims" {
            r#""animations":[{"name":"lonely","channels":[{"sampler":0,"target":{"node":0,"path":"rotation"}}],"samplers":[{"input":5,"output":6}]}],"#.to_string()
        } else {
            format!(r#""animations":[{},{}],"#, clip0, clip1)
        };
        // the static variant drops the rig entirely
        let (skins_field, mesh_skin_field, attrs_json) = if variant == "static_anims" {
            (String::new(), String::new(), r#""POSITION":0"#.to_string())
        } else {
            (
                format!(r#""skins":[{{{},"skeleton":0,"inverseBindMatrices":4}}],"#, joints_json),
                r#""skin":0,"#.to_string(),
                r#""POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3"#.to_string(),
            )
        };
        let mut views = format!(
            r#"{{"buffer":0,"byteOffset":{},"byteLength":12}},{{"buffer":0,"byteOffset":{},"byteLength":48}},{{"buffer":0,"byteOffset":{},"byteLength":36}},{{"buffer":0,"byteOffset":{},"byteLength":8}},{{"buffer":0,"byteOffset":{},"byteLength":24}}"#,
            off(0), off(12), off(60), off(96), off(104)
        );
        if has_t2 {
            views.push_str(&format!(
                r#",{{"buffer":0,"byteOffset":{},"byteLength":12}}"#,
                off(128)
            ));
        }
        let mut accessors = format!(
            r#"{{"bufferView":5,"componentType":5126,"count":3,"type":"SCALAR"}},{{"bufferView":6,"componentType":5126,"count":{},"type":"VEC4"}},{{"bufferView":7,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":8,"componentType":5126,"count":2,"type":"SCALAR"}},{{"bufferView":9,"componentType":5126,"count":2,"type":"VEC3"}}"#,
            rot_acc_count
        );
        if has_t2 {
            accessors
                .push_str(
                    r#",{"bufferView":10,"componentType":5126,"count":3,"type":"SCALAR"}"#,
                );
        }
        format!(
            r#"{{"asset":{{"version":"2.0"}},{}{}"nodes":{},
                "buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[
                  {{"buffer":0,"byteOffset":0,"byteLength":48}},
                  {{"buffer":0,"byteOffset":48,"byteLength":12}},
                  {{"buffer":0,"byteOffset":60,"byteLength":16}},
                  {{"buffer":0,"byteOffset":76,"byteLength":64}},
                  {{"buffer":0,"byteOffset":140,"byteLength":128}},
                  {}
                ],
                "accessors":[
                  {{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},
                  {{"bufferView":2,"componentType":5121,"count":4,"type":"VEC4"}},
                  {{"bufferView":3,"componentType":5126,"count":4,"type":"VEC4"}},
                  {{"bufferView":4,"componentType":5126,"count":2,"type":"MAT4"}},
                  {}
                ],
                "meshes":[{{"name":"SkinQuad",{}"primitives":[{{"mode":4,
                  "attributes":{{{}}},"indices":1}}]}}]}}"#,
            anims_field,
            skins_field,
            nodes_json,
            payload.len(),
            data_uri(&payload),
            views,
            accessors,
            mesh_skin_field,
            attrs_json,
        )
    }

    #[test]
    fn clips_land_with_chassis_rest_and_constant_tracks() {
        let g = load_skin_doc(&clips_doc("")).unwrap();
        assert!(is_skinned(&g));
        // the chassis: j1 is j0's child — parent slot 0, root -1
        assert_eq!(g.joint_parents, vec![-1, 0], "the chain lands");
        assert_eq!(g.joint_rest_tr, vec![[-2.0, 0.0, 0.0], [4.0, 4.0, 0.0]]);
        assert_eq!(g.joint_rest_rq, vec![[0.0, 0.0, 0.0, 1.0]; 2]);
        // two clips
        assert_eq!(g.clips.len(), 2);
        let c0 = &g.clips[0];
        assert_eq!(c0.name.as_deref(), Some("swing"));
        assert_eq!(c0.times, vec![0.0, 1.0, 2.0]);
        assert_eq!(c0.tr.len(), 3 * 2, "3 keys x 2 joints");
        assert_eq!(c0.rq.len(), 3 * 2);
        // keyframe-major tracks: [k][j] = k*nj+j — j0 animated, j1 constant
        assert_eq!(c0.tr[0], [-2.0, 0.0, 0.0], "k0 j0 = its rest");
        assert_eq!(c0.tr[1], [4.0, 4.0, 0.0], "k0 j1 = the CONSTANT track (rest)");
        assert_eq!(c0.tr[2 * 2 + 0], [-6.0, 0.0, 0.0], "k2 j0 translated");
        assert_eq!(c0.tr[2 * 2 + 1], [4.0, 4.0, 0.0], "k2 j1 still constant");
        assert_eq!(c0.rq[1 * 2 + 0], [0.0, 0.70710678, 0.0, 0.70710678], "k1 j0 rotated");
        assert_eq!(c0.rq[2 * 2 + 0], [0.0, 1.0, 0.0, 0.0], "k2 j0 = 180 degrees");
        assert_eq!(c0.rq[2 * 2 + 1], [0.0, 0.0, 0.0, 1.0], "k2 j1 constant");
        // c1: its OWN grid, j1 animated, j0 constant
        let c1 = &g.clips[1];
        assert_eq!(c1.name.as_deref(), Some("shift"));
        assert_eq!(c1.times, vec![0.0, 2.0]);
        assert_eq!(c1.tr[0], [-2.0, 0.0, 0.0], "c1 k0 j0 = rest (constant)");
        assert_eq!(c1.tr[1], [4.0, 4.0, 0.0]);
        assert_eq!(c1.tr[1 * 2 + 1], [12.0, 4.0, 0.0], "c1 k1 j1 shifted");
        assert!(g.notes.iter().any(|n| n.contains("clip 0 'swing' landed — 3 keys")), "{}", g.notes.join("; "));
        assert!(g.notes.iter().any(|n| n.contains("clip 1 'shift' landed — 2 keys")), "{}", g.notes.join("; "));
    }

    #[test]
    fn clips_flat_rig_has_no_parents() {
        let g = load_skin_doc(&clips_doc("no_children")).unwrap();
        assert_eq!(g.joint_parents, vec![-1, -1], "no children -> both roots");
        assert_eq!(g.clips.len(), 2, "clips land identically on a flat rig");
    }

    #[test]
    fn clips_slots_reorder_parents_first() {
        // jlist [1,0]: node 1 (the CHILD) sits in slot 0 — the depth sort
        // must move node 0 to NEW slot 0, remapping jw + IBM + tracks
        let g = load_skin_doc(&clips_doc("reorder")).unwrap();
        assert_eq!(g.joint_parents, vec![-1, 0], "the chain lands in NEW slot space");
        assert_eq!(g.joint_rest_tr[0], [-2.0, 0.0, 0.0], "NEW slot 0 = node 0");
        assert_eq!(g.joint_rest_tr[1], [4.0, 4.0, 0.0], "NEW slot 1 = node 1");
        assert_eq!(g.joints[0], [1, 1, 1, 1], "vert 0's OLD slot 0 (node 1) remaps to NEW slot 1");
        assert_eq!(g.joints[2], [1, 0, 1, 1], "vert 2's blend pair remaps (0->1, 1->0)");
        assert!(g.notes.iter().any(|n| n.contains("joint slots re-ordered parents-first")), "{}", g.notes.join("; "));
        // the tracks follow the remap: c0's animated row is node 0 = NEW slot 0
        assert_eq!(g.clips[0].tr[0], [-2.0, 0.0, 0.0], "node 0's track row lands in NEW slot 0");
        assert_eq!(g.clips[0].rq[2 * 2 + 0], [0.0, 1.0, 0.0, 0.0]);
    }

    #[test]
    fn clips_identity_ancestor_is_skipped() {
        let g = load_skin_doc(&clips_doc("identity_ancestor")).unwrap();
        assert_eq!(g.joint_parents, vec![-1, 0], "the identity scene node between j0 and the root is skipped");
    }

    /// v61 (the rung's find): a NON-INVOLUTION reorder (a 3-cycle — joints
    /// listed [child, root, mid]) pins the IBM permutation's DIRECTION.
    /// The v48 form applied remap where it needed remap's INVERSE — a
    /// 2-swap (an involution) hid the bug; the 3-cycle lands each joint's
    /// IBM in the WRONG slot unless the permutation walks NEW slots back
    /// to OLD. Distinct IBM translations make the slot assignment legible.
    #[test]
    fn skin_three_cycle_ibm_permutation_direction() {
        // 3 verts, u8 joints, weights, 3 distinct-translation IBMs
        let mut b = f32s(&[0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 4.0, 0.0, 0.0]);
        b.extend(u16s(&[0, 1, 2]));
        b.extend(u8s(&[
            1, 0, 0, 0, // vert 0 -> old slot 1 (node0, the root)
            1, 2, 0, 0, // vert 1 -> old slots 1,2 (node0, node1)
            0, 1, 2, 0, // vert 2 -> old slots 0,1,2 (node2, node0, node1)
        ]));
        b.extend(f32s(&[
            1.0, 0.0, 0.0, 0.0,
            0.5, 0.5, 0.0, 0.0,
            0.34, 0.33, 0.33, 0.0,
        ]));
        // IBMs in OLD slot order: old0 (node2) tx=-30, old1 (node0) tx=-20,
        // old2 (node1) tx=-10
        for tx in [-30.0f32, -20.0, -10.0] {
            let mut m = [0f32; 16];
            m[0] = 1.0;
            m[5] = 1.0;
            m[10] = 1.0;
            m[15] = 1.0;
            m[12] = tx;
            b.extend(f32s(&m));
        }
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0,3]}}],"nodes":[{{"translation":[0,0,0],"children":[1]}},{{"translation":[2,0,0],"children":[2]}},{{"translation":[0,2,0]}},{{"mesh":0}}],"skins":[{{"joints":[2,0,1],"skeleton":0,"inverseBindMatrices":4}}],"buffers":[{{"byteLength":{},"uri":"{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}},{{"buffer":0,"byteOffset":36,"byteLength":6}},{{"buffer":0,"byteOffset":42,"byteLength":12}},{{"buffer":0,"byteOffset":54,"byteLength":48}},{{"buffer":0,"byteOffset":102,"byteLength":192}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":3,"type":"SCALAR"}},{{"bufferView":2,"componentType":5121,"count":3,"type":"VEC4"}},{{"bufferView":3,"componentType":5126,"count":3,"type":"VEC4"}},{{"bufferView":4,"componentType":5126,"count":3,"type":"MAT4"}}],"meshes":[{{"skin":0,"primitives":[{{"mode":4,"attributes":{{"POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3}},"indices":1}}]}}]}}"#,
            b.len(),
            data_uri(&b),
        );
        let g = load_skin_doc(&doc).unwrap();
        // the chassis: NEW slots are node0=0, node1=1, node2=2 (the file's
        // joints array was [2,0,1] — a 3-cycle, NOT an involution)
        assert_eq!(g.joint_parents, vec![-1, 0, 1]);
        assert_eq!(
            g.joint_rest_tr,
            vec![[0.0, 0.0, 0.0], [2.0, 0.0, 0.0], [0.0, 2.0, 0.0]]
        );
        // THE PIN: each NEW slot's IBM is ITS OWN joint's (old-slot) matrix
        // — new0=node0 -> tx=-20 (old1), new1=node1 -> tx=-10 (old2),
        // new2=node2 -> tx=-30 (old0). The v48 bug landed
        // [old2, old0, old1] = [-10, -30, -20].
        let tx_of = |m: &[f32; 16]| m[12];
        assert_eq!(tx_of(&g.joint_mats[0]), -20.0, "NEW slot 0 (node0) carries node0's IBM");
        assert_eq!(tx_of(&g.joint_mats[1]), -10.0, "NEW slot 1 (node1) carries node1's IBM");
        assert_eq!(tx_of(&g.joint_mats[2]), -30.0, "NEW slot 2 (node2) carries node2's IBM");
        // the jw ids remap too (old -> new: 0->2, 1->0, 2->1; the pads are
        // old slot 0 -> new slot 2, inert at weight 0)
        assert_eq!(g.joints[0], [0, 2, 2, 2]);
        assert_eq!(g.joints[1], [0, 1, 2, 2]);
        assert_eq!(g.joints[2], [2, 0, 1, 2]);
    }

    #[test]
    fn clips_glb_flavor_decodes_identically() {
        let doc = clips_doc("");
        let g_gltf = load_skin_doc(&doc).unwrap();
        let payload = clips_payload("");
        let mut json_bytes = doc
            .replace(
                &format!(r#""byteLength":{},"uri":"{}""#, payload.len(), data_uri(&payload)),
                &format!(r#""byteLength":{}"#, payload.len()),
            )
            .into_bytes();
        while json_bytes.len() % 4 != 0 {
            json_bytes.push(b' ');
        }
        let mut glb: Vec<u8> = Vec::new();
        glb.extend(b"glTF");
        glb.extend(2u32.to_le_bytes());
        glb.extend(0u32.to_le_bytes());
        glb.extend((json_bytes.len() as u32).to_le_bytes());
        glb.extend(CHUNK_JSON.to_le_bytes());
        glb.extend(json_bytes);
        glb.extend((payload.len() as u32).to_le_bytes());
        glb.extend(CHUNK_BIN.to_le_bytes());
        glb.extend(&payload);
        let total = glb.len() as u32;
        glb[8..12].copy_from_slice(&total.to_le_bytes());
        let g_glb = load_geometry(&glb, &|_| Err("GLB carries its buffer inline".into())).unwrap();
        assert_eq!(g_gltf, g_glb, ".gltf == .glb for the clips import");
    }

    #[test]
    fn clips_chassis_rejection_battery_by_name() {
        expect_gltf_err(&clips_doc("matrix_joint"), "carries 'matrix' — the rig lands node rest TRS");
        expect_gltf_err(&clips_doc("scaled_joint"), "scale is not claimed on the rig chain");
        expect_gltf_err(
            &clips_doc("scaled_ancestor"),
            "a non-joint ancestor of rig joint 0) carries a non-identity rest transform",
        );
    }

    #[test]
    fn clips_rejection_battery_by_name() {
        expect_gltf_err(&clips_doc("empty_clip"), "carries no channels — nothing to land");
        expect_gltf_err(&clips_doc("no_channels"), "has no 'channels' array");
        expect_gltf_err(&clips_doc("no_samplers"), "has no 'samplers' array");
        expect_gltf_err(&clips_doc("sampler_oob"), "sampler 5 out of range (3 samplers)");
        expect_gltf_err(&clips_doc("path_scale"), "target.path 'scale' — scale channels are not claimed");
        // v60 moved the pin: the weights channel LANDED — a channel on a
        // joint node (no `mesh` member) now fires the mesh-node law
        expect_gltf_err(&clips_doc("path_weights"), "target.path 'weights' — the target node 0 carries no 'mesh'");
        expect_gltf_err(&clips_doc("path_bad"), "only translation, rotation and weights are claimed");
        expect_gltf_err(&clips_doc("target_no_node"), "target has no 'node' — the spec requires it");
        expect_gltf_err(&clips_doc("dup_channel"), "two channels animate node 0 path 'rotation'");
        expect_gltf_err(&clips_doc("grid_diverge"), "a LILA clip is ONE shared keyframe grid");
        expect_gltf_err(&clips_doc("step"), "interpolation 'STEP' — LINEAR is the claimed mode");
        expect_gltf_err(&clips_doc("cubicspline"), "interpolation 'CUBICSPLINE' — LINEAR is the claimed mode");
        expect_gltf_err(&clips_doc("negative_time"), "negative — the grid runs from 0");
        expect_gltf_err(&clips_doc("flat_times"), "strictly increasing");
        expect_gltf_err(&clips_doc("nan_time"), "input time NaN (keyframe 0) is non-finite");
        expect_gltf_err(&clips_doc("outcount"), "output count 2 != input count 3");
        expect_gltf_err(&clips_doc("nonunit_quat"), "is not a unit quat");
        expect_gltf_err(&clips_doc("nan_out"), "output keyframe 0 carries a non-finite cell");
        expect_gltf_err(&clips_doc("bad_name"), "animations[0].name is not a string");
    }

    #[test]
    fn clips_nonrig_channels_drop_with_notes() {
        // every channel outside the rig -> THE CLIP drops with a note (its
        // c1 sibling on the rig still lands)
        let g = load_skin_doc(&clips_doc("nonrig_only")).unwrap();
        assert_eq!(g.clips.len(), 1, "clip 0 drops; clip 1 (rig-only) lands");
        assert_eq!(g.clips[0].name.as_deref(), Some("shift"));
        assert!(g.notes.iter().any(|n| n.contains("clip 0 'swing' dropped — every channel targets a node outside the rig")), "{}", g.notes.join("; "));
        // a MIXED clip lands its rig channels and notes the dropped ones
        // (c1 — all-rig — lands too, so the file carries 2 clips)
        let g = load_skin_doc(&clips_doc("nonrig_mixed")).unwrap();
        assert_eq!(g.clips.len(), 2, "both clips survive");
        assert_eq!(g.clips[0].rq.len(), 6, "c0's rotation track landed");
        assert_eq!(g.clips[0].name.as_deref(), Some("swing"));
        assert!(g.notes.iter().any(|n| n.contains("1 channel(s) targeting nodes outside the rig dropped")), "{}", g.notes.join("; "));
    }

    #[test]
    fn clips_static_file_drops_with_the_both_doors_note() {
        // v60 moved the note: clips now ride the skinned rig door OR the
        // static morph door — a static file with NO morph targets has no
        // clip consumer on either (the v48 test's fixture shape)
        let g = load_skin_doc(&clips_doc("static_anims")).unwrap();
        assert!(!is_skinned(&g), "no rig landed");
        assert_eq!(g.clips.len(), 0);
        assert!(g.notes.iter().any(|n| n.contains(
            "1 animation clip(s) dropped — clips ride the skinned rig door or the static morph door; this file carries neither"
        )), "{}", g.notes.join("; "));
    }

    // ---------- v57: the morph door ----------

    /// A minimal container-VALID doc with ONE real VEC3 accessor (3
    /// positions) — the shape the morph fire battery needs (the fire
    /// checks run AFTER the base POSITION decode, so the base accessor
    /// must resolve; min_doc's empty accessor list can't get that far).
    fn morph_min_doc(meshes_json: &str) -> String {
        let buf = f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0]);
        format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":{}}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}}],"meshes":[{}]}}"#,
            buf.len(),
            data_uri(&buf),
            buf.len(),
            meshes_json
        )
    }

    /// The quad + per-target POSITION delta buffers (and optional per-target
    /// NORMAL delta buffers). Delta values should be EVEN-INTEGER vec3s so
    /// the Q24.8 landing is exact. Payload layout:
    /// [pos 48 | nrm 48 | uv 32 | idx 12 | per target: dp 48 (+dn 48)]
    fn morph_payload(pos_deltas: &[Vec<f32>], nrm_deltas: &[Option<Vec<f32>>]) -> Vec<u8> {
        let mut b = quad_payload();
        for (i, d) in pos_deltas.iter().enumerate() {
            b.extend(f32s(d));
            if nrm_deltas[i].is_some() {
                let n = nrm_deltas[i].as_ref().unwrap();
                b.extend(f32s(n));
            }
        }
        b
    }

    /// The quad morph doc: base views/accessors 0..3 (pos/nrm/uv/idx),
    /// then per target a POSITION accessor (and optionally NORMAL). The
    /// weights strings are raw JSON (None = key absent) so count-lie
    /// variants ride the same builder.
    fn morph_gltf(
        pos_deltas: &[Vec<f32>],
        nrm_deltas: &[Option<Vec<f32>>],
        mesh_weights: Option<&str>,
        prim_weights: Option<&str>,
    ) -> String {
        let p = morph_payload(pos_deltas, nrm_deltas);
        let mut views = format!(
            r#"{{"buffer":0,"byteOffset":0,"byteLength":48}},
                  {{"buffer":0,"byteOffset":48,"byteLength":48}},
                  {{"buffer":0,"byteOffset":96,"byteLength":32}},
                  {{"buffer":0,"byteOffset":128,"byteLength":12}}"#
        );
        let mut accessors = String::from(
            r#"{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"},
                  {"bufferView":1,"componentType":5126,"count":4,"type":"VEC3"},
                  {"bufferView":2,"componentType":5126,"count":4,"type":"VEC2"},
                  {"bufferView":3,"componentType":5123,"count":6,"type":"SCALAR"}"#,
        );
        let mut off = 140usize;
        let mut acc_i = 4usize;
        let mut targets_json = Vec::new();
        for (i, d) in pos_deltas.iter().enumerate() {
            views.push_str(&format!(
                r#",
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}}"#,
                off,
                d.len() * 4
            ));
            accessors.push_str(&format!(
                r#",
                  {{"bufferView":{},"componentType":5126,"count":{},"type":"VEC3"}}"#,
                acc_i,
                d.len() / 3
            ));
            let pos_attr = format!(r#""POSITION":{}"#, acc_i);
            acc_i += 1;
            off += d.len() * 4;
            let nrm_attr = match &nrm_deltas[i] {
                Some(n) => {
                    views.push_str(&format!(
                        r#",
                  {{"buffer":0,"byteOffset":{},"byteLength":{}}}"#,
                        off,
                        n.len() * 4
                    ));
                    accessors.push_str(&format!(
                        r#",
                  {{"bufferView":{},"componentType":5126,"count":{},"type":"VEC3"}}"#,
                        acc_i,
                        n.len() / 3
                    ));
                    let s = format!(r#", "NORMAL":{}"#, acc_i);
                    acc_i += 1;
                    off += n.len() * 4;
                    s
                }
                None => String::new(),
            };
            targets_json.push(format!("{{{}}}", format!("{}{}", pos_attr, nrm_attr)));
        }
        let mesh_w = match mesh_weights {
            Some(w) => format!(r#","weights":{}"#, w),
            None => String::new(),
        };
        let prim_w = match prim_weights {
            Some(w) => format!(r#","weights":{}"#, w),
            None => String::new(),
        };
        format!(
            r#"{{"asset":{{"version":"2.0"}},
                "buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[{}],
                "accessors":[{}],
                "meshes":[{{"name":"MorphQuad"{},"primitives":[{{"mode":4,
                  "attributes":{{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2}},
                  "indices":3{},"targets":[{}]}}]}}]}}"#,
            p.len(),
            data_uri(&p),
            views,
            accessors,
            mesh_w,
            prim_w,
            targets_json.join(",")
        )
    }

    /// The happy-path two-target quad: d0 = +2 on x (every vert), d1 = +2
    /// on y; mesh weights [0.5, 0.25].
    fn morph_quad_gltf() -> String {
        let d0 = vec![2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0];
        let d1 = vec![0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0];
        morph_gltf(&[d0, d1], &[None, None], Some("[0.5, 0.25]"), None)
    }

    #[test]
    fn morph_targets_decode_per_vertex() {
        let g = load_skin_doc(&morph_quad_gltf()).unwrap();
        assert_eq!(g.morph_deltas.len(), 2, "two targets landed");
        assert_eq!(
            g.morph_deltas[0],
            vec![[2.0, 0.0, 0.0]; 4],
            "deltas parallel to positions"
        );
        assert_eq!(g.morph_deltas[1], vec![[0.0, 2.0, 0.0]; 4]);
        assert_eq!(g.morph_weights, vec![0.5, 0.25], "mesh weights resolved");
        assert!(
            g.notes.iter().any(|n| {
                n.contains("the morph landing — 2 target(s)")
                    && n.contains("initial weights from mesh weights")
            }),
            "morph note: {}",
            g.notes.join("; ")
        );
    }

    #[test]
    fn morph_glb_flavor_decodes_identically() {
        let doc = morph_quad_gltf();
        let g_gltf = load_skin_doc(&doc).unwrap();
        let d0 = vec![2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0];
        let d1 = vec![0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0];
        let payload = morph_payload(&[d0, d1], &[None, None]);
        let mut json_bytes = doc
            .replace(
                &format!(
                    r#""byteLength":{},"uri":"{}""#,
                    payload.len(),
                    data_uri(&payload)
                ),
                &format!(r#""byteLength":{}"#, payload.len()),
            )
            .into_bytes();
        while json_bytes.len() % 4 != 0 {
            json_bytes.push(b' ');
        }
        let mut glb: Vec<u8> = Vec::new();
        glb.extend(b"glTF");
        glb.extend(2u32.to_le_bytes());
        glb.extend(0u32.to_le_bytes());
        glb.extend((json_bytes.len() as u32).to_le_bytes());
        glb.extend(CHUNK_JSON.to_le_bytes());
        glb.extend(&json_bytes);
        glb.extend((payload.len() as u32).to_le_bytes());
        glb.extend(CHUNK_BIN.to_le_bytes());
        glb.extend(&payload);
        let total = glb.len() as u32;
        glb[8..12].copy_from_slice(&total.to_le_bytes());
        let g_glb =
            load_geometry(&glb, &|_| Err("GLB carries its buffer inline".into())).unwrap();
        assert_eq!(g_gltf, g_glb, ".gltf == .glb for a morph import");
    }

    #[test]
    fn primitive_weights_override_mesh_weights() {
        let d0 = vec![2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0];
        let d1 = vec![0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0];
        let g = load_skin_doc(&morph_gltf(
            &[d0, d1],
            &[None, None],
            Some("[0.5, 0.5]"),
            Some("[1.0, 0.0]"),
        ))
        .unwrap();
        assert_eq!(
            g.morph_weights,
            vec![1.0, 0.0],
            "primitive weights win (the glTF rule)"
        );
        assert!(
            g.notes
                .iter()
                .any(|n| n.contains("initial weights from primitive weights")),
            "the note names the source: {}",
            g.notes.join("; ")
        );
    }

    #[test]
    fn default_weights_are_zeros() {
        let d0 = vec![2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0];
        let g = load_skin_doc(&morph_gltf(&[d0], &[None], None, None)).unwrap();
        assert_eq!(g.morph_weights, vec![0.0], "absent weights = zeros");
        assert!(
            g.notes
                .iter()
                .any(|n| n.contains("initial weights from default zeros")),
            "{}",
            g.notes.join("; ")
        );
    }

    #[test]
    fn target_normal_deltas_drop_with_note() {
        let d0 = vec![2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0];
        let n0 = vec![0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 0.0];
        let g = load_skin_doc(&morph_gltf(
            &[d0.clone()],
            &[Some(n0)],
            Some("[0.5]"),
            None,
        ))
        .unwrap();
        assert_eq!(g.morph_deltas[0], vec![[2.0, 0.0, 0.0]; 4], "POSITION landed");
        assert!(g.notes.iter().any(|n| n.contains(
            "NORMAL deltas dropped on 1 target(s) — the flat-shaded consumer recomputes normals from the blended positions"
        )), "{}", g.notes.join("; "));
    }

    #[test]
    fn morph_rejections_fire_by_name() {
        // empty targets
        expect_gltf_err(
            &morph_min_doc(r#"{"primitives":[{"attributes":{"POSITION":0},"targets":[]}]}"#),
            "'targets' is empty",
        );
        // target without POSITION (normal-only)
        expect_gltf_err(
            &morph_min_doc(
                r#"{"primitives":[{"attributes":{"POSITION":0},"targets":[{"NORMAL":0}]}]}"#,
            ),
            "targets[0] carries no POSITION",
        );
        // target TANGENT (mirrors the base attribute's fire)
        expect_gltf_err(
            &morph_min_doc(
                r#"{"primitives":[{"attributes":{"POSITION":0},"targets":[{"TANGENT":0}]}]}"#,
            ),
            "targets[0] TANGENT is not claimed",
        );
        // target unknown attribute
        expect_gltf_err(
            &morph_min_doc(
                r#"{"primitives":[{"attributes":{"POSITION":0},"targets":[{"COLOR_0":0}]}]}"#,
            ),
            "targets[0] attribute 'COLOR_0' is not claimed",
        );
        // primitive weights without targets (malformed glTF)
        expect_gltf_err(
            &morph_min_doc(r#"{"primitives":[{"attributes":{"POSITION":0},"weights":[0.5]}]}"#),
            "primitive 'weights' without 'targets'",
        );
        // mesh weights without any targets
        expect_gltf_err(
            &morph_min_doc(
                r#"{"weights":[0.5],"primitives":[{"attributes":{"POSITION":0}}]}"#,
            ),
            "mesh 'weights' without any 'targets'",
        );
        // weights-count lies (the spec's own count rule; shared-view deltas)
        expect_gltf_err(
            &morph_min_doc(
                r#"{"primitives":[{"attributes":{"POSITION":0},"targets":[{"POSITION":0},{"POSITION":0}],"weights":[0.5]}]}"#,
            ),
            "1 primitive weights != 2 morph targets",
        );
        expect_gltf_err(
            &morph_min_doc(
                r#"{"weights":[0.5],"primitives":[{"attributes":{"POSITION":0},"targets":[{"POSITION":0},{"POSITION":0}]}]}"#,
            ),
            "mesh weights count 1 != 2 morph targets",
        );
        // non-finite weight
        expect_gltf_err(
            &morph_min_doc(
                r#"{"weights":[null],"primitives":[{"attributes":{"POSITION":0},"targets":[{"POSITION":0}]}]}"#,
            ),
            "weights[0] is not a number",
        );
        // cross-primitive target-count drift
        expect_gltf_err(
            &morph_min_doc(
                r#"{"primitives":[{"attributes":{"POSITION":0},"targets":[{"POSITION":0}]},{"attributes":{"POSITION":0},"targets":[{"POSITION":0},{"POSITION":0}]}]}"#,
            ),
            "ONE target list",
        );
        // cross-primitive weight-row drift
        expect_gltf_err(
            &morph_min_doc(
                r#"{"primitives":[{"attributes":{"POSITION":0},"targets":[{"POSITION":0},{"POSITION":0}],"weights":[0.5,0.5]},{"attributes":{"POSITION":0},"targets":[{"POSITION":0},{"POSITION":0}],"weights":[1.0,0.0]}]}"#,
            ),
            "ONE weight row per file",
        );
        // a primitive without targets in a morph file (the rig hole law's twin)
        expect_gltf_err(
            &morph_min_doc(
                r#"{"primitives":[{"attributes":{"POSITION":0},"targets":[{"POSITION":0}]},{"attributes":{"POSITION":0}}]}"#,
            ),
            "morphs EVERY primitive",
        );
    }

    #[test]
    fn morph_payload_lies_fire_by_name() {
        // delta count != base POSITION count (a second, short accessor)
        let buf = f32s(&[
            0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 5.0, 0.0, 0.0, 5.0, 0.0, 0.0,
        ]);
        let doc = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}},{{"buffer":0,"byteOffset":36,"byteLength":24}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5126,"count":2,"type":"VEC3"}}],"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}},"targets":[{{"POSITION":1}}]}}]}}]}}"#,
            buf.len(),
            data_uri(&buf)
        );
        expect_gltf_err(&doc, "count 2 != base POSITION count 3");
        // non-finite delta (the NaN rides the accessor's 9th float)
        let buf2 = f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0]);
        let mut nan = f32s(&[2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0]);
        nan.extend(f32::NAN.to_le_bytes());
        let mut payload = buf2.clone();
        payload.extend(&nan);
        let doc2 = format!(
            r#"{{"asset":{{"version":"2.0"}},"buffers":[{{"byteLength":{},"uri":"{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":36}},{{"buffer":0,"byteOffset":36,"byteLength":36}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":3,"type":"VEC3"}},{{"bufferView":1,"componentType":5126,"count":3,"type":"VEC3"}}],"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}},"targets":[{{"POSITION":1}}]}}]}}]}}"#,
            payload.len(),
            data_uri(&payload)
        );
        expect_gltf_err(&doc2, "non-finite delta");
    }

    #[test]
    fn weights_channel_on_a_meshless_node_fires() {
        // the v57-era pin ("the v57 morph landing is static") is dead: the
        // door LANDED in v60. A weights channel on a node with no `mesh`
        // member is malformed glTF and fires the mesh-node law
        expect_gltf_err(
            &clips_doc("path_weights"),
            "target.path 'weights' — the target node 0 carries no 'mesh'",
        );
        expect_gltf_err(&clips_doc("path_weights"), "glTF requires the target to instantiate the mesh");
    }

    // ---------- v60: the weights ANIMATION channel ----------

    /// The STATIC morph quad + ONE weights-channel animation — the v60
    /// door's static test family. Fixed payload layout (every block always
    /// present, so variants only tweak DOC fields):
    /// [quad 140 | d0 48 | d1 48 | times 12 | wout 24 | tr-out 36 | times2 12]
    /// The clip: 3 keys (0/1/2 s), the weight rows k0 [0.25, 0.5] (== the
    /// mesh's rest weights — the disciplined export), k1 [0.5, 0.25],
    /// k2 [0.75, 0.0]. Payload lies (the NaN weight) patch the payload.
    fn morphclip_payload(variant: &str) -> Vec<u8> {
        let mut b = quad_payload();
        // d0: every vert +2 x; d1: verts 2,3 +2 x (even integers — exact)
        b.extend(f32s(&[2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        b.extend(f32s(&[0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        b.extend(f32s(&[0.0, 1.0, 2.0]));
        let wout: Vec<f32> = match variant {
            "wt_nonfinite" => vec![f32::NAN, 0.5, 0.5, 0.25, 0.75, 0.0],
            _ => vec![0.25, 0.5, 0.5, 0.25, 0.75, 0.0],
        };
        b.extend(f32s(&wout));
        b.extend(f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        b.extend(f32s(&[0.0, 1.0, 3.0]));
        b
    }

    /// The static family's .gltf: the quad + two morph targets + ONE
    /// animation ("wob"). `variant` tweaks the nodes, channels, samplers,
    /// and the wout accessor's count/type.
    fn morphclip_doc(variant: &str) -> String {
        let p = morphclip_payload(variant);
        let nodes_json: &str = match variant {
            "wt_meshless" => r#"[{"mesh":0,"name":"Quad"},{"name":"other"}]"#,
            "wt_other_mesh" | "wt_other_mesh_only" => r#"[{"mesh":0,"name":"Quad"},{"mesh":1,"name":"Other"}]"#,
            _ => r#"[{"mesh":0,"name":"Quad"}]"#,
        };
        let wt_node: u32 = match variant {
            "wt_meshless" | "wt_other_mesh" | "wt_other_mesh_only" => 1,
            _ => 0,
        };
        let wt_ch = format!(r#"{{"sampler":0,"target":{{"node":{},"path":"weights"}}}}"#, wt_node);
        let wt_ch2 = format!(r#"{{"sampler":0,"target":{{"node":{},"path":"weights"}}}}"#, 0);
        let tr_ch = r#"{"sampler":1,"target":{"node":0,"path":"translation"}}"#;
        let channels_json: String = match variant {
            "wt_dup" => format!(r#"[{},{}]"#, wt_ch, wt_ch2),
            "wt_static_mixed" => format!(r#"[{},{}]"#, wt_ch, tr_ch),
            "wt_static_tr_only" => format!(r#"[{}]"#, tr_ch),
            "wt_other_mesh" => format!(r#"[{},{}]"#, wt_ch2, wt_ch),
            "wt_other_mesh_only" => format!(r#"[{}]"#, wt_ch),
            _ => format!(r#"[{}]"#, wt_ch),
        };
        let interp0 = if variant == "wt_step" { r#","interpolation":"STEP""# } else { "" };
        let samplers_arr: String = match variant {
            "wt_static_mixed" | "wt_static_tr_only" => format!(
                r#"[{{"input":6,"output":7{}}},{{"input":6,"output":8}}]"#,
                interp0
            ),
            _ => format!(r#"[{{"input":6,"output":7{}}}]"#, interp0),
        };
        // the wout accessor: SCALAR count 6 (3 keys x 2 targets — the
        // count is ELEMENTS, one float each) normally; the count-lie
        // patches 5; the vec-lie patches type VEC3 count 2 (6 floats,
        // but the arity law fires before any read)
        let wout_acc: String = match variant {
            "wt_count_lie" => {
                r#"{"bufferView":7,"componentType":5126,"count":5,"type":"SCALAR"}"#.to_string()
            }
            "wt_vec" => {
                r#"{"bufferView":7,"componentType":5126,"count":2,"type":"VEC3"}"#.to_string()
            }
            _ => r#"{"bufferView":7,"componentType":5126,"count":6,"type":"SCALAR"}"#.to_string(),
        };
        // the second mesh for the other-mesh drop (a plain quad reusing
        // the first quad's accessors — legal glTF)
        let meshes_json: String = match variant {
            "wt_other_mesh" | "wt_other_mesh_only" => r#"{"name":"Quad","weights":[0.25,0.5],"primitives":[{"mode":4,"attributes":{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2},"indices":3,"targets":[{"POSITION":4},{"POSITION":5}]}]},{"name":"Other","primitives":[{"mode":4,"attributes":{"POSITION":0},"indices":3}]}"#.to_string(),
            _ => r#"{"name":"Quad","weights":[0.25,0.5],"primitives":[{"mode":4,"attributes":{"POSITION":0,"NORMAL":1,"TEXCOORD_0":2},"indices":3,"targets":[{"POSITION":4},{"POSITION":5}]}]}"#.to_string(),
        };
        format!(
            r#"{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],
                "nodes":{},
                "animations":[{{"name":"wob","channels":{},"samplers":{}}}],
                "buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[
                  {{"buffer":0,"byteOffset":0,"byteLength":48}},
                  {{"buffer":0,"byteOffset":48,"byteLength":48}},
                  {{"buffer":0,"byteOffset":96,"byteLength":32}},
                  {{"buffer":0,"byteOffset":128,"byteLength":12}},
                  {{"buffer":0,"byteOffset":140,"byteLength":48}},
                  {{"buffer":0,"byteOffset":188,"byteLength":48}},
                  {{"buffer":0,"byteOffset":236,"byteLength":12}},
                  {{"buffer":0,"byteOffset":248,"byteLength":24}},
                  {{"buffer":0,"byteOffset":272,"byteLength":36}},
                  {{"buffer":0,"byteOffset":308,"byteLength":12}}
                ],
                "accessors":[
                  {{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":1,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":2,"componentType":5126,"count":4,"type":"VEC2"}},
                  {{"bufferView":3,"componentType":5123,"count":6,"type":"SCALAR"}},
                  {{"bufferView":4,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":5,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":6,"componentType":5126,"count":3,"type":"SCALAR"}},
                  {},
                  {{"bufferView":8,"componentType":5126,"count":3,"type":"VEC3"}},
                  {{"bufferView":9,"componentType":5126,"count":3,"type":"SCALAR"}}
                ],
                "meshes":[{}]}}"#,
            nodes_json,
            channels_json,
            samplers_arr,
            p.len(),
            data_uri(&p),
            wout_acc,
            meshes_json,
        )
    }

    /// load through the #mesh-name selector (the other-mesh family needs it)
    fn load_sel_doc(doc: &str, sel: &str) -> Result<GltfGeometry, String> {
        load_geometry_sel(
            doc.as_bytes(),
            &|_| Err("resolver should not run".into()),
            Some(sel),
        )
    }

    #[test]
    fn weights_channel_lands_the_static_morph_track() {
        // THE DOOR: a static morph file's weights channel lands the clip's
        // weight track — keyframe-major [k*nt+t], raw f32 (Q0.8 is the
        // synth's)
        let g = load_geometry(
            morphclip_doc("").as_bytes(),
            &|_| Err("resolver should not run".into()),
        )
        .unwrap();
        assert!(!is_skinned(&g));
        assert_eq!(g.morph_deltas.len(), 2, "two targets landed");
        assert_eq!(g.clips.len(), 1, "the weights clip lands on the static door");
        let c = &g.clips[0];
        assert_eq!(c.name.as_deref(), Some("wob"));
        assert_eq!(c.times, vec![0.0, 1.0, 2.0]);
        assert!(c.tr.is_empty() && c.rq.is_empty(), "no rig tracks on the static door");
        assert_eq!(c.mw, vec![0.25, 0.5, 0.5, 0.25, 0.75, 0.0], "3 keys x 2 targets, keyframe-major");
        // the landed note names the track; the static mw row is untouched
        // (the INITIAL state, the v57 law)
        assert!(
            g.notes.iter().any(|n| n.contains(
                "clip 0 'wob' landed — 3 keys (0.000..2.000 s), the morph weight track (2 targets)"
            )),
            "{}",
            g.notes.join("; ")
        );
        assert_eq!(g.morph_weights, vec![0.25, 0.5], "the initial row stays the mesh's rest weights");
        // the GLB flavor decodes identically (the two-container law)
        let doc = morphclip_doc("");
        let p = morphclip_payload("");
        let mut js = doc
            .replace(
                &format!(r#""byteLength":{},"uri":"{}""#, p.len(), data_uri(&p)),
                &format!(r#""byteLength":{}"#, p.len()),
            )
            .into_bytes();
        while js.len() % 4 != 0 {
            js.push(b' ');
        }
        let mut glb: Vec<u8> = Vec::new();
        glb.extend(b"glTF");
        glb.extend(2u32.to_le_bytes());
        glb.extend(0u32.to_le_bytes());
        glb.extend((js.len() as u32).to_le_bytes());
        glb.extend(CHUNK_JSON.to_le_bytes());
        glb.extend(&js);
        glb.extend((p.len() as u32).to_le_bytes());
        glb.extend(CHUNK_BIN.to_le_bytes());
        glb.extend(&p);
        let total = glb.len() as u32;
        glb[8..12].copy_from_slice(&total.to_le_bytes());
        let g_glb = load_geometry(&glb, &|_| Err("GLB carries its buffer inline".into())).unwrap();
        let g_gltf = load_geometry(doc.as_bytes(), &|_| Err("resolver should not run".into())).unwrap();
        assert_eq!(g_gltf, g_glb, ".gltf == .glb for the weights-channel import");
    }

    #[test]
    fn weights_channel_static_mixed_clip_notes_the_tr_drops() {
        // a MIXED clip on the static door: the weights channel lands, the
        // translation channel drops with the note naming the rig as its
        // consumer (the materials doctrine)
        let g = load_geometry(
            morphclip_doc("wt_static_mixed").as_bytes(),
            &|_| Err("resolver should not run".into()),
        )
        .unwrap();
        assert_eq!(g.clips.len(), 1, "the clip survives on its weights channel");
        assert_eq!(g.clips[0].mw.len(), 6, "the track landed");
        assert!(
            g.notes.iter().any(|n| n.contains(
                "1 translation/rotation channel(s) dropped (the static morph door consumes weights channels only"
            )),
            "{}",
            g.notes.join("; ")
        );
    }

    #[test]
    fn weights_channel_static_tr_only_clip_drops() {
        // a static clip with NO weights channel has no consumer on this
        // door — the clip drops with the static note
        let g = load_geometry(
            morphclip_doc("wt_static_tr_only").as_bytes(),
            &|_| Err("resolver should not run".into()),
        )
        .unwrap();
        assert!(g.clips.is_empty(), "the tr-only clip drops");
        assert!(
            g.notes.iter().any(|n| n.contains(
                "clip 0 'wob' dropped — every channel has no consumer on the static morph door"
            )),
            "{}",
            g.notes.join("; ")
        );
    }

    #[test]
    fn weights_channel_on_another_meshs_node_drops_with_the_note() {
        // the multi-mesh + selector shape: the landed mesh's weights
        // channel lands; the OTHER mesh's weights channel has no consumer
        // (the selection landed one mesh) and drops with the note
        let g = load_sel_doc(&morphclip_doc("wt_other_mesh"), "Quad").unwrap();
        assert_eq!(g.clips.len(), 1, "the landed mesh's clip survives");
        assert_eq!(g.clips[0].mw.len(), 6);
        assert!(
            g.notes.iter().any(|n| n.contains(
                "1 weights channel(s) on the file's other mesh(es) dropped (the selection landed one mesh)"
            )),
            "{}",
            g.notes.join("; ")
        );
        // and with ONLY the other mesh's channel, the clip drops entirely
        let g2 = load_sel_doc(&morphclip_doc("wt_other_mesh_only"), "Quad").unwrap();
        assert!(g2.clips.is_empty(), "no consumer channel — the clip drops");
        assert!(
            g2.notes.iter().any(|n| n.contains("every channel has no consumer on the static morph door")),
            "{}",
            g2.notes.join("; ")
        );
    }

    #[test]
    fn weights_channel_fires_by_name() {
        // the mesh-less target (malformed glTF)
        expect_gltf_err(&morphclip_doc("wt_meshless"), "the target node 1 carries no 'mesh'");
        // the count lie: output != keys x targets (the spec's own MUST)
        expect_gltf_err(&morphclip_doc("wt_count_lie"), "weights output count 5 != keys 3 x targets 2");
        // the non-finite weight (the Q0.8 quantizer needs finite input)
        expect_gltf_err(&morphclip_doc("wt_nonfinite"), "weights keyframe 0 carries a non-finite cell");
        // two weights channels in one clip (one morph weight row)
        expect_gltf_err(&morphclip_doc("wt_dup"), "two weights channels — one morph weight row per clip");
        // STEP on the weights sampler (the LINEAR-only law rides the kept loop)
        expect_gltf_err(&morphclip_doc("wt_step"), "interpolation 'STEP' — LINEAR is the claimed mode");
        // a VEC output (the SCALAR type law rides read_f32_accessor)
        expect_gltf_err(&morphclip_doc("wt_vec"), "wanted 1 components");
    }

    /// The RIGGED morph quad + a weights+translation clip — the rig form
    /// of the same door. nodes: [mesh-node, j0 (children [j1]), j1];
    /// joints [1,2]. Payload:
    /// [skinned quad 268 | d0 48 | d1 48 | times 12 | wout 24 | tr-out 36 | times2 12]
    fn morphclip_rig_doc(variant: &str) -> String {
        let mut p = skinned_quad_payload();
        p.extend(f32s(&[2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        p.extend(f32s(&[0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        p.extend(f32s(&[0.0, 1.0, 2.0]));
        p.extend(f32s(&[0.25, 0.5, 0.5, 0.25, 0.75, 0.0]));
        p.extend(f32s(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        p.extend(f32s(&[0.0, 1.0, 3.0]));
        // the weights sampler rides accessor 7 (times) normally, accessor
        // 10 (times2, a DIFFERENT grid) for the divergence variant
        let wt_input = if variant == "wt_grid2" { 10 } else { 7 };
        // the morph-less variant drops targets + the mesh weights row
        let (mesh_weights, targets_json): (&str, &str) = match variant {
            "wt_nomorph" => ("", ""),
            _ => (r#""weights":[0.25,0.5],"#, r#","targets":[{"POSITION":5},{"POSITION":6}]"#),
        };
        format!(
            r#"{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],
                "nodes":[{{"mesh":0,"name":"Skin"}},{{"translation":[-2,0,0],"children":[2]}},{{"translation":[4,4,0]}}],
                "animations":[{{"name":"wob",
                  "channels":[{{"sampler":0,"target":{{"node":0,"path":"weights"}}}},{{"sampler":1,"target":{{"node":1,"path":"translation"}}}}],
                  "samplers":[{{"input":{},"output":8}},{{"input":7,"output":9}}]}}],
                "skins":[{{"joints":[1,2],"skeleton":1,"inverseBindMatrices":4}}],
                "buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[
                  {{"buffer":0,"byteOffset":0,"byteLength":48}},
                  {{"buffer":0,"byteOffset":48,"byteLength":12}},
                  {{"buffer":0,"byteOffset":60,"byteLength":16}},
                  {{"buffer":0,"byteOffset":76,"byteLength":64}},
                  {{"buffer":0,"byteOffset":140,"byteLength":128}},
                  {{"buffer":0,"byteOffset":268,"byteLength":48}},
                  {{"buffer":0,"byteOffset":316,"byteLength":48}},
                  {{"buffer":0,"byteOffset":364,"byteLength":12}},
                  {{"buffer":0,"byteOffset":376,"byteLength":24}},
                  {{"buffer":0,"byteOffset":400,"byteLength":36}},
                  {{"buffer":0,"byteOffset":436,"byteLength":12}}
                ],
                "accessors":[
                  {{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},
                  {{"bufferView":2,"componentType":5121,"count":4,"type":"VEC4"}},
                  {{"bufferView":3,"componentType":5126,"count":4,"type":"VEC4"}},
                  {{"bufferView":4,"componentType":5126,"count":2,"type":"MAT4"}},
                  {{"bufferView":5,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":6,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":7,"componentType":5126,"count":3,"type":"SCALAR"}},
                  {{"bufferView":8,"componentType":5126,"count":6,"type":"SCALAR"}},
                  {{"bufferView":9,"componentType":5126,"count":3,"type":"VEC3"}},
                  {{"bufferView":10,"componentType":5126,"count":3,"type":"SCALAR"}}
                ],
                "meshes":[{{"name":"SkinQuad","skin":0,{}"primitives":[{{"mode":4,
                  "attributes":{{"POSITION":0,"JOINTS_0":2,"WEIGHTS_0":3}},"indices":1{}}}]}}]}}"#,
            wt_input,
            p.len(),
            data_uri(&p),
            mesh_weights,
            targets_json,
        )
    }

    #[test]
    fn weights_channel_rig_form_lands_tracks_together() {
        // the RIG form: one clip, a weights channel (mesh node) + a
        // translation channel (joint) — BOTH tracks land on ONE grid
        let g = load_geometry(
            morphclip_rig_doc("").as_bytes(),
            &|_| Err("resolver should not run".into()),
        )
        .unwrap();
        assert!(is_skinned(&g));
        assert_eq!(g.morph_deltas.len(), 2, "the rig morph form landed too");
        assert_eq!(g.clips.len(), 1);
        let c = &g.clips[0];
        assert_eq!(c.mw, vec![0.25, 0.5, 0.5, 0.25, 0.75, 0.0], "the weight track");
        assert_eq!(c.tr.len(), 3 * 2, "the translation track rides the same grid");
        // slot 0 = node 1 (parents-first): animated rows; slot 1 constant
        assert_eq!(c.tr[0], [0.0, 0.0, 0.0], "k0 j0");
        assert_eq!(c.tr[1], [4.0, 4.0, 0.0], "k0 j1 = the CONSTANT track");
        assert_eq!(c.tr[2 * 2 + 0], [2.0, 0.0, 0.0], "k2 j0 walked to 2");
        assert!(
            g.notes.iter().any(|n| n.contains(
                "clip 0 'wob' landed — 3 keys (0.000..2.000 s), 2 animated channel(s), the rest constant rows, + the morph weight track (2 targets)"
            )),
            "{}",
            g.notes.join("; ")
        );
    }

    #[test]
    fn weights_channel_rig_fires_by_name() {
        // the morph-less rig: a consumer weights channel on a mesh with no
        // targets is a lie (unreachable on the static door — this is the
        // rig form's own fire)
        expect_gltf_err(&morphclip_rig_doc("wt_nomorph"), "the landed mesh carries no morph targets");
        // the weights sampler rides the SHARED-GRID law: a divergent input
        // fires exactly like a tr/rq sampler's
        expect_gltf_err(&morphclip_rig_doc("wt_grid2"), "a LILA clip is ONE shared keyframe grid");
    }

    // ---------- v58: the #mesh-name selector ----------

    /// Two named meshes in ONE file, distinct by construction: 'A' is the
    /// quad with x in [0,1], 'B' the same quad shifted +2 in x (a second
    /// POSITION accessor; normals/uv/indices shared — legal glTF, and the
    /// sharing proves the selection re-bases vertex slots per mesh).
    fn two_mesh_gltf() -> String {
        // payload layout: quad_payload() = [A pos(48) | A nrm(48) | A uv(32)
        // | A idx(12)] then B pos(48) appended — 188 bytes total. The shared
        // accessors (nrm/uv/idx) point INTO the first quad's blocks; B's own
        // POSITION accessor reads the appended tail.
        let mut p = quad_payload();
        p.extend(f32s(&[2.0, 0.0, 0.0, 3.0, 0.0, 0.0, 3.0, 1.0, 0.0, 2.0, 1.0, 0.0]));
        format!(
            r#"{{"asset":{{"version":"2.0"}},
                "buffers":[{{"byteLength":{},"uri":"{}"}}],
                "bufferViews":[
                  {{"buffer":0,"byteOffset":0,"byteLength":48}},
                  {{"buffer":0,"byteOffset":140,"byteLength":48}},
                  {{"buffer":0,"byteOffset":48,"byteLength":48}},
                  {{"buffer":0,"byteOffset":96,"byteLength":32}},
                  {{"buffer":0,"byteOffset":128,"byteLength":12}}
                ],
                "accessors":[
                  {{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":1,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":2,"componentType":5126,"count":4,"type":"VEC3"}},
                  {{"bufferView":3,"componentType":5126,"count":4,"type":"VEC2"}},
                  {{"bufferView":4,"componentType":5123,"count":6,"type":"SCALAR"}}
                ],
                "meshes":[
                  {{"name":"A","primitives":[{{"mode":4,
                    "attributes":{{"POSITION":0,"NORMAL":2,"TEXCOORD_0":3}},"indices":4}}]}},
                  {{"name":"B","primitives":[{{"mode":4,
                    "attributes":{{"POSITION":1,"NORMAL":2,"TEXCOORD_0":3}},"indices":4}}]}}
                ]}}"#,
            p.len(),
            data_uri(&p)
        )
    }

    #[test]
    fn mesh_name_selector_lands_the_named_mesh() {
        let doc = two_mesh_gltf();
        let sel = |name: &str| {
            load_geometry_sel(doc.as_bytes(), &|_| Err("inline".into()), Some(name)).unwrap()
        };
        // 'A' and 'B' land their OWN positions — the selector is a view
        let a = sel("A");
        assert_eq!(a.positions.len(), 4);
        assert_eq!(a.positions[0], [0.0, 0.0, 0.0]);
        assert_eq!(a.positions[1], [1.0, 0.0, 0.0]);
        assert_eq!(a.indices, vec![0, 1, 2, 0, 2, 3]);
        let b = sel("B");
        assert_eq!(b.positions[0], [2.0, 0.0, 0.0]);
        assert_eq!(b.positions[1], [3.0, 0.0, 0.0]);
        // both meshes share accessor 4's indices; the second mesh's local
        // ids re-base from ITS vertex_base (0 — the soup restarts per mesh)
        assert_eq!(b.indices, vec![0, 1, 2, 0, 2, 3]);
        // the note rides the report row: which of several landed
        assert!(a
            .notes
            .iter()
            .any(|n| n.contains("'A' selected by #mesh-name (1 of 2 meshes in this file)")));
        assert!(b
            .notes
            .iter()
            .any(|n| n.contains("'B' selected by #mesh-name (2 of 2 meshes in this file)")));
        // a MATCHING selector on a single-mesh file lands the mesh and
        // notes it (uniform law — a selection is always reported)
        let g = load_geometry_sel(
            quad_gltf().as_bytes(),
            &|_| Err("inline".into()),
            Some("Quad"),
        )
        .unwrap();
        assert_eq!(g.positions.len(), 4);
        assert!(g
            .notes
            .iter()
            .any(|n| n.contains("'Quad' selected by #mesh-name (1 of 1 meshes in this file)")));
        // the compat wrapper carries no selector: the v46 law verbatim
        assert!(load_geometry(doc.as_bytes(), &|_| Err("inline".into())).is_err());
    }

    #[test]
    fn mesh_name_selector_fires_by_name() {
        let doc = two_mesh_gltf();
        let run = |sel: Option<&str>| load_geometry_sel(doc.as_bytes(), &|_| Err("inline".into()), sel);
        // no selector: the v46 law (the head pins the v46/v57 needle; the
        // tail now points at the LANDED selector, not "wait for")
        let e = run(None).unwrap_err();
        assert!(e.contains("2 meshes in one file ('A', 'B')"), "{}", e);
        assert!(e.contains("select one with the '#mesh-name' selector"), "{}", e);
        // no match: the available meshes are listed
        let e = run(Some("C")).unwrap_err();
        assert!(e.contains("'#C' matches no mesh in this file (available: 'A', 'B')"), "{}", e);
        // a wrong selector on a single-mesh file is a no-match, not a pass
        let e = load_geometry_sel(quad_gltf().as_bytes(), &|_| Err("inline".into()), Some("Nope"))
            .unwrap_err();
        assert!(e.contains("'#Nope' matches no mesh in this file (available: 'Quad')"), "{}", e);
        // duplicate names fire — glTF names are not unique, never first-wins
        let dup = min_doc(
            r#"{"name":"Twin","primitives":[{"attributes":{"POSITION":0}}]},{"name":"Twin","primitives":[{"attributes":{"POSITION":0}}]}"#,
        );
        let e = load_geometry_sel(dup.as_bytes(), &|_| Err("inline".into()), Some("Twin"))
            .unwrap_err();
        assert!(e.contains("'#Twin' matches 2 meshes (indices 0, 1)"), "{}", e);
        // a no-match listing shows unnamed meshes as #N
        let un = min_doc(
            r#"{"name":"A","primitives":[{"attributes":{"POSITION":0}}]},{"primitives":[{"attributes":{"POSITION":0}}]}"#,
        );
        let e = load_geometry_sel(un.as_bytes(), &|_| Err("inline".into()), Some("B"))
            .unwrap_err();
        assert!(e.contains("(available: 'A', #1)"), "{}", e);
    }

    #[test]
    fn mesh_selector_split_is_loud() {
        use super::split_mesh_selector;
        // no selector: the declared path IS the file path, unchanged
        assert_eq!(split_mesh_selector("ship.gltf").unwrap(), ("ship.gltf".into(), None));
        assert_eq!(
            split_mesh_selector("a/b/ship.glb#wing").unwrap(),
            ("a/b/ship.glb".into(), Some("wing".into()))
        );
        // malformed selectors are named fires, never a bogus file-not-found
        assert!(split_mesh_selector("ship.gltf#")
            .unwrap_err()
            .contains("the '#mesh-name' selector is empty"));
        assert!(split_mesh_selector("ship.gltf#a#b")
            .unwrap_err()
            .contains("one '#mesh-name' selector per path"));
        assert!(split_mesh_selector("#wing")
            .unwrap_err()
            .contains("needs a file path before the '#'"));
    }

}
