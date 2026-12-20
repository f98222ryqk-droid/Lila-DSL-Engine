//! Slice 9: `.lilaskel` skeleton format (TOML subset), compile-time validation
//! and lowering. The skeleton bone list, parent indices and ALL clips from the
//! active `.lilaanim` file are baked into hidden global arrays; the pose lives
//! in hashed `__skel_state` in `c.mem`.
//!
//! Fixed bone cap: 8 bones. Weights/pose math use Q24.8 integer raw units for
//! blending and fixed f32 for 2-bone IK.

use crate::anim_format::AnimFile;

pub const MAX_BONES: usize = 8;
pub const MAX_CLIPS: usize = 8;
pub const MAX_TRACKS: usize = 4;
pub const MAX_KEYS: usize = 8;
pub const STATE_WORDS: usize = MAX_BONES * 4;

pub const E_SYNTAX: &str = "E_SKEL_SYNTAX";
pub const E_MISSING_FORMAT: &str = "E_SKEL_MISSING_FORMAT";
pub const E_BAD_FORMAT: &str = "E_SKEL_BAD_FORMAT";
pub const E_MISSING_VERSION: &str = "E_SKEL_MISSING_VERSION";
pub const E_BAD_VERSION: &str = "E_SKEL_BAD_VERSION";
pub const E_BAD_FIELD: &str = "E_SKEL_BAD_FIELD";
pub const E_MISSING_FIELD: &str = "E_SKEL_MISSING_FIELD";
pub const E_BAD_NUMBER: &str = "E_SKEL_BAD_NUMBER";
pub const E_BAD_NAME: &str = "E_SKEL_BAD_NAME";
pub const E_DUP_BONE: &str = "E_SKEL_DUP_BONE";
pub const E_NO_BONES: &str = "E_SKEL_NO_BONES";
pub const E_BONE_LIMIT: &str = "E_SKEL_BONE_LIMIT";
pub const E_MISSING_PARENT: &str = "E_SKEL_MISSING_PARENT";
pub const E_BAD_PARENT: &str = "E_SKEL_BAD_PARENT";
pub const E_PARENT_ORDER: &str = "E_SKEL_PARENT_ORDER";
pub const E_BAD_JOINT_COUNT: &str = "E_SKEL_BAD_JOINT_COUNT";
pub const E_DUP_FILE: &str = "E_SKEL_DUP_FILE";
pub const E_NO_ANIM: &str = "E_SKEL_NO_ANIM";
pub const E_BAD_CHANNEL: &str = "E_SKEL_BAD_CHANNEL";

pub const ERROR_CODES: &[&str] = &[
    E_SYNTAX, E_MISSING_FORMAT, E_BAD_FORMAT, E_MISSING_VERSION, E_BAD_VERSION,
    E_BAD_FIELD, E_MISSING_FIELD, E_BAD_NUMBER, E_BAD_NAME, E_DUP_BONE,
    E_NO_BONES, E_BONE_LIMIT, E_MISSING_PARENT, E_BAD_PARENT, E_PARENT_ORDER,
    E_BAD_JOINT_COUNT, E_DUP_FILE, E_NO_ANIM, E_BAD_CHANNEL,
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SkelBone {
    pub name: String,
    pub parent: i32,
    pub x_raw: i32,
    pub y_raw: i32,
    pub z_raw: i32,
    pub line: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SkelFile {
    pub name: String,
    pub bones: Vec<SkelBone>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SkelError {
    pub code: &'static str,
    pub line: u32,
    pub msg: String,
}

impl SkelError {
    fn new(code: &'static str, line: u32, msg: impl Into<String>) -> Self {
        SkelError { code, line, msg: msg.into() }
    }
    pub fn render(&self, file: &str) -> String {
        format!("{}:{}: error[{}]: {}", file, self.line, self.code, self.msg)
    }
    pub fn bare(&self) -> String {
        format!("error[{}]: {}", self.code, self.msg)
    }
}

fn is_ident(s: &str) -> bool {
    let mut ch = s.chars();
    match ch.next() {
        Some(c) if c.is_ascii_alphabetic() || c == '_' => {}
        _ => return false,
    }
    ch.all(|c| c.is_ascii_alphanumeric() || c == '_')
}

fn strip_comment(line: &str) -> String {
    let mut out = String::new();
    let mut in_q = false;
    for ch in line.chars() {
        if ch == '"' { in_q = !in_q; out.push(ch); }
        else if ch == '#' && !in_q { break; }
        else { out.push(ch); }
    }
    out
}

fn parse_str(v: &str, line: u32) -> Result<String, SkelError> {
    let t = v.trim();
    if t.len() < 2 || !t.starts_with('"') || !t.ends_with('"') {
        return Err(SkelError::new(E_SYNTAX, line, format!("expected quoted string, got '{}'", t)));
    }
    Ok(t[1..t.len() - 1].to_string())
}

fn parse_num(v: &str, line: u32) -> Result<i32, SkelError> {
    let t = v.trim();
    let f: f64 = t.parse().map_err(|_| SkelError::new(E_BAD_NUMBER, line, format!("bad number '{}'", t)))?;
    if !f.is_finite() || f.abs() > 1.0e6 {
        return Err(SkelError::new(E_BAD_NUMBER, line, format!("number out of range '{}'", t)));
    }
    Ok((f * 256.0).round() as i32)
}

fn parse_int(v: &str, line: u32) -> Result<i32, SkelError> {
    let t = v.trim();
    t.parse::<i32>().map_err(|_| SkelError::new(E_BAD_NUMBER, line, format!("bad integer '{}'", t)))
}

#[derive(Default)]
struct RawBone {
    line: u32,
    name: Option<String>,
    parent: Option<i32>,
    x: i32,
    y: i32,
    z: i32,
    seen_x: bool,
    seen_y: bool,
    seen_z: bool,
}

pub fn parse_skel(text: &str) -> Result<SkelFile, SkelError> {
    let mut format: Option<String> = None;
    let mut version: Option<i32> = None;
    let mut name: Option<String> = None;
    let mut raw: Vec<RawBone> = Vec::new();
    let mut in_bone = false;
    for (i, orig) in text.lines().enumerate() {
        let line_no = i as u32 + 1;
        let line = strip_comment(orig).trim().to_string();
        if line.is_empty() { continue; }
        if line.starts_with("[[") {
            if line == "[[bone]]" {
                raw.push(RawBone { line: line_no, ..Default::default() });
                in_bone = true;
                continue;
            }
            return Err(SkelError::new(E_BAD_FIELD, line_no, format!("unknown table '{}'", line)));
        }
        let eq = line.find('=').ok_or_else(|| SkelError::new(E_SYNTAX, line_no, format!("expected key = value, got '{}'", line)))?;
        let key = line[..eq].trim();
        let val = line[eq + 1..].trim();
        if !in_bone {
            match key {
                "format" => format = Some(parse_str(val, line_no)?),
                "version" => version = Some(parse_int(val, line_no)?),
                "name" => {
                    let s = parse_str(val, line_no)?;
                    if !is_ident(&s) { return Err(SkelError::new(E_BAD_NAME, line_no, format!("bad skeleton name '{}'", s))); }
                    name = Some(s);
                }
                _ => return Err(SkelError::new(E_BAD_FIELD, line_no, format!("unknown top-level key '{}'", key))),
            }
        } else {
            let b = raw.last_mut().unwrap();
            match key {
                "name" => {
                    let s = parse_str(val, line_no)?;
                    if !is_ident(&s) { return Err(SkelError::new(E_BAD_NAME, line_no, format!("bad bone name '{}'", s))); }
                    b.name = Some(s);
                }
                "parent" => b.parent = Some(parse_int(val, line_no)?),
                "x" => { b.x = parse_num(val, line_no)?; b.seen_x = true; }
                "y" => { b.y = parse_num(val, line_no)?; b.seen_y = true; }
                "z" => { b.z = parse_num(val, line_no)?; b.seen_z = true; }
                _ => return Err(SkelError::new(E_BAD_FIELD, line_no, format!("unknown bone key '{}'", key))),
            }
        }
    }
    if format.is_none() { return Err(SkelError::new(E_MISSING_FORMAT, 1, "missing top-level format")); }
    let fm = format.as_deref().unwrap();
    if fm != "lilaskel" { return Err(SkelError::new(E_BAD_FORMAT, 1, format!("format must be \"lilaskel\", got '{}'", fm))); }
    let ver = version.ok_or_else(|| SkelError::new(E_MISSING_VERSION, 1, "missing top-level version"))?;
    if ver != 1 { return Err(SkelError::new(E_BAD_VERSION, 1, format!("version must be 1, got {}", ver))); }
    if raw.is_empty() { return Err(SkelError::new(E_NO_BONES, 1, "skeleton has no [[bone]] entries")); }
    if raw.len() > MAX_BONES {
        return Err(SkelError::new(E_BONE_LIMIT, raw.last().unwrap().line, format!("{} bones exceeds cap {}", raw.len(), MAX_BONES)));
    }
    let mut bones: Vec<SkelBone> = Vec::new();
    for (idx, b) in raw.into_iter().enumerate() {
        let bname = b.name.ok_or_else(|| SkelError::new(E_MISSING_FIELD, b.line, "bone missing name"))?;
        if bones.iter().any(|x: &SkelBone| x.name == bname) {
            return Err(SkelError::new(E_DUP_BONE, b.line, format!("duplicate bone name '{}'", bname)));
        }
        if !b.seen_x || !b.seen_y || !b.seen_z {
            return Err(SkelError::new(E_MISSING_FIELD, b.line, format!("bone '{}' needs x, y and z", bname)));
        }
        let parent = b.parent.ok_or_else(|| SkelError::new(E_MISSING_PARENT, b.line, format!("bone '{}' missing parent", bname)))?;
        if parent < -1 {
            return Err(SkelError::new(E_BAD_PARENT, b.line, format!("bone '{}' parent {} is invalid", bname, parent)));
        }
        if idx == 0 && parent != -1 {
            return Err(SkelError::new(E_PARENT_ORDER, b.line, format!("root bone '{}' must have parent = -1 (cycle or parent after child)", bname)));
        }
        if idx > 0 && parent == -1 {
            return Err(SkelError::new(E_BAD_PARENT, b.line, format!("bone '{}' is not root; parent must be an earlier bone", bname)));
        }
        if parent >= idx as i32 {
            return Err(SkelError::new(E_PARENT_ORDER, b.line, format!("bone '{}' parent {} is after child or cycles", bname, parent)));
        }
        bones.push(SkelBone { name: bname, parent, x_raw: b.x, y_raw: b.y, z_raw: b.z, line: b.line });
    }
    if bones.len() < 3 {
        return Err(SkelError::new(E_BAD_JOINT_COUNT, bones[0].line, format!("2-bone IK needs at least 3 joints, got {}", bones.len())));
    }
    Ok(SkelFile { name: name.unwrap_or_else(|| "skel".to_string()), bones })
}

pub fn load_skel_file(path: &str) -> Result<SkelFile, SkelError> {
    let text = std::fs::read_to_string(path)
        .map_err(|e| SkelError::new(E_SYNTAX, 0, format!("cannot read '{}': {}", path, e)))?;
    parse_skel(&text)
}

fn channel_target(channel: &str, bones: &[SkelBone]) -> Option<usize> {
    for (bi, b) in bones.iter().enumerate() {
        for (ai, ax) in ["x", "y", "z"].iter().enumerate() {
            if channel == format!("{}{}", b.name, ax) {
                return Some(bi * 3 + ai);
            }
        }
    }
    None
}

pub fn lower_snippet(skel: &SkelFile, anim: Option<&AnimFile>) -> Result<String, SkelError> {
    let anim = anim.ok_or_else(|| SkelError::new(E_NO_ANIM, 1, "skel_file needs an anim_file with clips"))?;
    let mut data: Vec<i32> = Vec::new();
    data.push(skel.bones.len() as i32);
    data.push(anim.clips.len() as i32);
    for b in &skel.bones {
        data.push(b.parent);
        data.push(b.x_raw);
        data.push(b.y_raw);
        data.push(b.z_raw);
    }
    for clip in &anim.clips {
        data.push(clip.duration);
        data.push(if clip.looping { 1 } else { 0 });
        data.push(clip.tracks.len() as i32);
        for tr in &clip.tracks {
            let target = channel_target(&tr.channel, &skel.bones).ok_or_else(|| {
                SkelError::new(E_BAD_CHANNEL, tr.line, format!("track channel '{}' does not map to <bone>x/y/z", tr.channel))
            })?;
            data.push(target as i32);
            data.push(tr.keyframes.len() as i32);
            for kf in &tr.keyframes {
                data.push(kf.tick);
                data.push(kf.value_raw);
            }
        }
    }
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from the named .lilaskel — do not edit.\n");
    out.push_str("global {\n");
    out.push_str(&format!("  arr f32[{}] __skel_data\n", data.len()));
    out.push_str(&format!("  arr f32[{}] __skel_state\n", STATE_WORDS));
    out.push_str("}\n");
    out.push_str("fn __skel_init() {\n");
    for (i, v) in data.iter().enumerate() {
        out.push_str(&format!("  __skel_data[{}] = {}.0f;\n", i, v));
    }
    out.push_str("  let skel_ok = skel_load(__skel_data, __skel_state);\n");
    out.push_str("  let skel_keep = skel_ok;\n");
    out.push_str("}\n");
    Ok(out)
}
