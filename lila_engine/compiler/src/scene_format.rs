//! Slice 1 (Godot-parity roadmap): `.lilascene` — the human-readable scene
//! format, its tree model, compile-time validation and the save path.
//!
//! THE DOOR IS DEV-TIME ONLY. `lilac` parses and validates a `.lilascene`
//! file, then lowers the fixed tree into ordinary LILA (one `SceneNode`
//! entity type, one spawn per node in file order, one `drawq` row per visual
//! node). The normal compiler pipeline bakes that into a `.libyte` image.
//! The runtime never sees the text and never parses it; a cart that does not
//! name a scene file takes the old path byte-for-byte.
//!
//! FORMAT: TOML. It is line-oriented (so every diagnostic carries a line),
//! allows comments, has no punctuation noise around object members, and
//! repeated `[[node]]` tables keep the file order that is also spawn order.
//! The reader below is a strict, zero-dependency subset: top-level scalar
//! keys, repeated `[[node]]` tables, strings, decimal numbers and numeric
//! arrays. Unknown keys and duplicate keys are errors, never ignored.
//!
//! TRANSFORMS: parsed from decimal text into the locked Q32.32 value
//! (`raw = round(value * 2^32)`, the same rule as `runtime/src/q32.zig`), so
//! the scene model and the save file are exact and host-independent. The
//! bake quantizes each value once, round-to-nearest, into the runtime's
//! Q24.8 `fixed` cells (the existing entity transform representation).
//!
//! ERRORS: every bad input is a named `E_SCENE_*` code with file and line.
//! `SceneError::render(file)` prints `file:line: error[E_SCENE_*]: message`.

use std::collections::HashMap;

pub const E_SYNTAX: &str = "E_SCENE_SYNTAX";
pub const E_MISSING_VERSION: &str = "E_SCENE_MISSING_VERSION";
pub const E_BAD_VERSION: &str = "E_SCENE_BAD_VERSION";
pub const E_UNKNOWN_TYPE: &str = "E_SCENE_UNKNOWN_TYPE";
pub const E_DUP_NODE: &str = "E_SCENE_DUP_NODE";
pub const E_UNKNOWN_PARENT: &str = "E_SCENE_UNKNOWN_PARENT";
pub const E_CYCLE: &str = "E_SCENE_CYCLE";
pub const E_PARENT_ORDER: &str = "E_SCENE_PARENT_ORDER";
pub const E_BAD_NUMBER: &str = "E_SCENE_BAD_NUMBER";
pub const E_MISSING_FIELD: &str = "E_SCENE_MISSING_FIELD";
pub const E_BAD_FIELD: &str = "E_SCENE_BAD_FIELD";
pub const E_BAD_COLOR: &str = "E_SCENE_BAD_COLOR";
pub const E_BAD_VISUAL: &str = "E_SCENE_BAD_VISUAL";
pub const E_BAD_GAMEPLAY: &str = "E_SCENE_BAD_GAMEPLAY";
pub const E_BAD_JOINT: &str = "E_SCENE_BAD_JOINT";
pub const E_BAD_TRIGGER: &str = "E_SCENE_BAD_TRIGGER";

/// Every named error code this module can emit (the gate iterates this list).
pub const ERROR_CODES: &[&str] = &[
    E_SYNTAX,
    E_MISSING_VERSION,
    E_BAD_VERSION,
    E_UNKNOWN_TYPE,
    E_DUP_NODE,
    E_UNKNOWN_PARENT,
    E_CYCLE,
    E_PARENT_ORDER,
    E_BAD_NUMBER,
    E_MISSING_FIELD,
    E_BAD_FIELD,
    E_BAD_COLOR,
    E_BAD_VISUAL,
    E_BAD_GAMEPLAY,
    E_BAD_JOINT,
    E_BAD_TRIGGER,
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SceneError {
    pub code: &'static str,
    pub line: u32,
    pub msg: String,
}

impl SceneError {
    fn new(code: &'static str, line: u32, msg: impl Into<String>) -> Self {
        SceneError { code, line, msg: msg.into() }
    }
    pub fn render(&self, file: &str) -> String {
        format!("{}:{}: error[{}]: {}", file, self.line, self.code, self.msg)
    }
}

/// Q32.32 raw value: `value = raw / 2^32`, range `[-2^31, 2^31)`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Fix32(pub i64);

impl Fix32 {
    pub fn from_f64(v: f64, line: u32, what: &str) -> Result<Self, SceneError> {
        if !v.is_finite() || v < -2147483648.0 || v >= 2147483648.0 {
            return Err(SceneError::new(
                E_BAD_NUMBER,
                line,
                format!("{}: {} is outside the Q32.32 range [-2^31, 2^31)", what, v),
            ));
        }
        let rounded = (v * 4294967296.0).round();
        if rounded >= 9223372036854775808.0 {
            return Err(SceneError::new(
                E_BAD_NUMBER,
                line,
                format!("{}: {} is outside the Q32.32 range [-2^31, 2^31)", what, v),
            ));
        }
        Ok(Fix32(rounded as i64))
    }

    /// Canonical text: shortest up-to-10-decimal form that parses back to the
    /// same raw Q32.32 value. Always keeps at least one fractional digit.
    pub fn text(self) -> String {
        let neg = self.0 < 0;
        let a = (self.0 as i128).abs();
        let mut int = a >> 32;
        let frac = a & 0xFFFF_FFFF;
        const SCALE: i128 = 10_000_000_000;
        let prod = frac * SCALE;
        let mut dec = prod >> 32;
        let rem = prod & 0xFFFF_FFFF;
        if rem * 2 >= (1i128 << 32) {
            dec += 1;
        }
        if dec >= SCALE {
            int += 1;
            dec -= SCALE;
        }
        let mut digits = format!("{:010}", dec);
        while digits.len() > 1 && digits.ends_with('0') {
            digits.pop();
        }
        format!("{}{}.{}", if neg { "-" } else { "" }, int, digits)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NodeType {
    Node2D,
    Node3D,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Shape {
    Box,
    Circle,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Material {
    Unlit,
    Flat,
    Toon,
    Glow,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Collider {
    None,
    Box,
    Circle,
    Capsule,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Visual {
    pub shape: Option<Shape>,
    pub mesh: Option<String>,
    pub material: Option<Material>,
    pub color: Option<u32>, // 0xRRGGBB
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Gameplay {
    pub collider: Option<Collider>,
    pub tag: Option<String>,
    pub script: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BodyKind {
    Dynamic,
    Static,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BodyPhysics {
    pub kind: BodyKind,
    pub half: [Fix32; 3],
    pub mass: Fix32,
    pub restitution: Fix32,
    pub friction: Fix32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SceneNode {
    pub name: String,
    pub parent: Option<String>,
    pub kind: NodeType,
    pub position: [Fix32; 3],
    pub rotation: [Fix32; 3], // degrees, Q32.32
    pub scale: [Fix32; 3],
    pub visual: Option<Visual>,
    pub gameplay: Option<Gameplay>,
    pub physics: Option<BodyPhysics>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum JointType {
    Hinge,
    Slider,
    Spring,
    Distance,
    Ball,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SceneJoint {
    pub name: String,
    pub kind: JointType,
    pub a: String,
    pub b: String, // "world" or a body node name
    pub anchor_a: [Fix32; 3],
    pub anchor_b: [Fix32; 3],
    pub axis: [Fix32; 3],
    pub lower: Fix32,
    pub upper: Fix32,
    pub motor_speed: Fix32,
    pub motor_force: Fix32,
    pub stiffness: Fix32,
    pub damping: Fix32,
    pub length: Fix32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SceneTrigger {
    pub name: String,
    pub center: [Fix32; 3],
    pub half: [Fix32; 3],
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Scene {
    pub format: String,
    pub version: u32,
    pub name: String,
    pub width: u32,
    pub height: u32,
    pub nodes: Vec<SceneNode>,
    pub joints: Vec<SceneJoint>,
    pub triggers: Vec<SceneTrigger>,
}

// ---------------------------------------------------------------------------
// TOML subset reader
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
enum Val {
    Str(String),
    Num(f64),
    Arr(Vec<f64>),
}

fn strip_comment(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut in_q = false;
    let mut esc = false;
    for ch in line.chars() {
        if in_q {
            out.push(ch);
            if esc {
                esc = false;
            } else if ch == '\\' {
                esc = true;
            } else if ch == '"' {
                in_q = false;
            }
        } else if ch == '"' {
            in_q = true;
            out.push(ch);
        } else if ch == '#' {
            break;
        } else {
            out.push(ch);
        }
    }
    out
}

fn parse_string(tok: &str, line: u32, what: &str) -> Result<String, SceneError> {
    let t = tok.trim();
    if !t.starts_with('"') || !t.ends_with('"') || t.len() < 2 {
        return Err(SceneError::new(
            E_SYNTAX,
            line,
            format!("{}: expected a quoted string, got '{}'", what, t),
        ));
    }
    let body = &t[1..t.len() - 1];
    let mut out = String::new();
    let mut it = body.chars();
    while let Some(c) = it.next() {
        if c == '\\' {
            match it.next() {
                Some('"') => out.push('"'),
                Some('\\') => out.push('\\'),
                Some('n') => out.push('\n'),
                Some('t') => out.push('\t'),
                Some(o) => {
                    return Err(SceneError::new(
                        E_SYNTAX,
                        line,
                        format!("{}: bad escape '\\{}' in string", what, o),
                    ))
                }
                None => return Err(SceneError::new(E_SYNTAX, line, format!("{}: dangling escape", what))),
            }
        } else if c == '"' || (c as u32) < 0x20 {
            return Err(SceneError::new(
                E_SYNTAX,
                line,
                format!("{}: unescaped quote or control character in string", what),
            ));
        } else {
            out.push(c);
        }
    }
    Ok(out)
}

fn parse_num(tok: &str, line: u32, what: &str) -> Result<f64, SceneError> {
    let t = tok.trim();
    if t.is_empty() {
        return Err(SceneError::new(E_BAD_NUMBER, line, format!("{}: empty number", what)));
    }
    let b = t.as_bytes();
    let mut i = 0;
    if b[i] == b'+' || b[i] == b'-' {
        i += 1;
    }
    let mut digits = 0;
    while i < b.len() && b[i].is_ascii_digit() {
        i += 1;
        digits += 1;
    }
    if i < b.len() && b[i] == b'.' {
        i += 1;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
            digits += 1;
        }
    }
    if digits == 0 {
        return Err(SceneError::new(
            E_BAD_NUMBER,
            line,
            format!("{}: '{}' is not a decimal number", what, t),
        ));
    }
    if i < b.len() && (b[i] == b'e' || b[i] == b'E') {
        i += 1;
        if i < b.len() && (b[i] == b'+' || b[i] == b'-') {
            i += 1;
        }
        let mut ed = 0;
        while i < b.len() && b[i].is_ascii_digit() {
            i += 1;
            ed += 1;
        }
        if ed == 0 {
            return Err(SceneError::new(E_BAD_NUMBER, line, format!("{}: bad exponent in '{}'", what, t)));
        }
    }
    if i != b.len() {
        return Err(SceneError::new(
            E_BAD_NUMBER,
            line,
            format!("{}: '{}' is not a decimal number", what, t),
        ));
    }
    let v: f64 = t.parse().map_err(|_| {
        SceneError::new(E_BAD_NUMBER, line, format!("{}: bad number '{}'", what, t))
    })?;
    if !v.is_finite() {
        return Err(SceneError::new(E_BAD_NUMBER, line, format!("{}: '{}' is not finite", what, t)));
    }
    Ok(v)
}

fn parse_val(tok: &str, line: u32, what: &str) -> Result<Val, SceneError> {
    let t = tok.trim();
    if t.starts_with('"') {
        return Ok(Val::Str(parse_string(t, line, what)?));
    }
    if t.starts_with('[') {
        if !t.ends_with(']') {
            return Err(SceneError::new(
                E_SYNTAX,
                line,
                format!("{}: array is missing its closing ']'", what),
            ));
        }
        let inner = &t[1..t.len() - 1];
        let mut vals = Vec::new();
        if inner.trim().is_empty() {
            return Ok(Val::Arr(vals));
        }
        for part in inner.split(',') {
            if part.trim().is_empty() {
                return Err(SceneError::new(E_BAD_NUMBER, line, format!("{}: empty array element", what)));
            }
            vals.push(parse_num(part, line, what)?);
        }
        return Ok(Val::Arr(vals));
    }
    Ok(Val::Num(parse_num(t, line, what)?))
}

fn is_ident(s: &str) -> bool {
    let mut it = s.chars();
    match it.next() {
        Some(c) if c.is_ascii_alphabetic() || c == '_' => {}
        _ => return false,
    }
    it.all(|c| c.is_ascii_alphanumeric() || c == '_')
}

fn valid_ref(s: &str) -> bool {
    !s.is_empty()
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.' || c == '/' || c == '#')
}

fn parse_vec3(v: &Val, line: u32, what: &str) -> Result<[Fix32; 3], SceneError> {
    match v {
        Val::Arr(a) if a.len() == 3 => Ok([
            Fix32::from_f64(a[0], line, what)?,
            Fix32::from_f64(a[1], line, what)?,
            Fix32::from_f64(a[2], line, what)?,
        ]),
        Val::Arr(_) => Err(SceneError::new(
            E_BAD_NUMBER,
            line,
            format!("{}: expected exactly 3 numbers [x, y, z]", what),
        )),
        _ => Err(SceneError::new(
            E_BAD_NUMBER,
            line,
            format!("{}: expected an array of 3 numbers [x, y, z]", what),
        )),
    }
}

fn parse_hex_color(s: &str, line: u32) -> Result<u32, SceneError> {
    let t = s.trim();
    let hex = t.strip_prefix('#').unwrap_or("");
    if hex.len() != 6 || !hex.chars().all(|c| c.is_ascii_hexdigit()) {
        return Err(SceneError::new(
            E_BAD_COLOR,
            line,
            format!("color '{}': expected #RRGGBB (6 hex digits)", s),
        ));
    }
    u32::from_str_radix(hex, 16)
        .map_err(|_| SceneError::new(E_BAD_COLOR, line, format!("color '{}': bad hex", s)))
}

struct RawNode {
    line: u32,
    name: Option<(String, u32)>,
    parent: Option<(String, u32)>,
    kind: Option<(String, u32)>,
    position: Option<([Fix32; 3], u32)>,
    rotation: Option<([Fix32; 3], u32)>,
    scale: Option<([Fix32; 3], u32)>,
    shape: Option<(String, u32)>,
    mesh: Option<(String, u32)>,
    material: Option<(String, u32)>,
    color: Option<(String, u32)>,
    collider: Option<(String, u32)>,
    tag: Option<(String, u32)>,
    script: Option<(String, u32)>,
    body: Option<(String, u32)>,
    half: Option<([Fix32; 3], u32)>,
    mass: Option<(Fix32, u32)>,
    restitution: Option<(Fix32, u32)>,
    friction: Option<(Fix32, u32)>,
    seen: Vec<String>,
}

impl RawNode {
    fn new(line: u32) -> Self {
        RawNode {
            line,
            name: None,
            parent: None,
            kind: None,
            position: None,
            rotation: None,
            scale: None,
            shape: None,
            mesh: None,
            material: None,
            color: None,
            collider: None,
            tag: None,
            script: None,
            body: None,
            half: None,
            mass: None,
            restitution: None,
            friction: None,
            seen: Vec::new(),
        }
    }
    fn check_dup(&mut self, key: &str, line: u32) -> Result<(), SceneError> {
        if self.seen.iter().any(|k| k == key) {
            return Err(SceneError::new(
                E_BAD_FIELD,
                line,
                format!("duplicate node key '{}'", key),
            ));
        }
        self.seen.push(key.to_string());
        Ok(())
    }
}

struct RawJoint {
    line: u32,
    name: Option<(String, u32)>,
    kind: Option<(String, u32)>,
    a: Option<(String, u32)>,
    b: Option<(String, u32)>,
    anchor_a: Option<([Fix32; 3], u32)>,
    anchor_b: Option<([Fix32; 3], u32)>,
    axis: Option<([Fix32; 3], u32)>,
    lower: Option<(Fix32, u32)>,
    upper: Option<(Fix32, u32)>,
    motor_speed: Option<(Fix32, u32)>,
    motor_force: Option<(Fix32, u32)>,
    stiffness: Option<(Fix32, u32)>,
    damping: Option<(Fix32, u32)>,
    length: Option<(Fix32, u32)>,
    seen: Vec<String>,
}
impl RawJoint {
    fn new(line: u32) -> Self {
        RawJoint { line, name: None, kind: None, a: None, b: None, anchor_a: None, anchor_b: None,
            axis: None, lower: None, upper: None, motor_speed: None, motor_force: None,
            stiffness: None, damping: None, length: None, seen: Vec::new() }
    }
}
struct RawTrigger {
    line: u32,
    name: Option<(String, u32)>,
    center: Option<([Fix32; 3], u32)>,
    half: Option<([Fix32; 3], u32)>,
    seen: Vec<String>,
}
impl RawTrigger {
    fn new(line: u32) -> Self {
        RawTrigger { line, name: None, center: None, half: None, seen: Vec::new() }
    }
}
fn parse_fix_scalar(v: &Val, line: u32, what: &str, code: &'static str) -> Result<Fix32, SceneError> {
    match v {
        Val::Num(n) => Fix32::from_f64(*n, line, code).map_err(|mut e| { e.msg = format!("{}: {}", what, e.msg); e }),
        _ => Err(SceneError::new(code, line, format!("{}: expected a decimal number", what))),
    }
}
fn check_dup_seen(seen: &mut Vec<String>, key: &str, line: u32, code: &'static str, what: &str) -> Result<(), SceneError> {
    if seen.iter().any(|k| k == key) {
        return Err(SceneError::new(code, line, format!("duplicate {} key '{}'", what, key)));
    }
    seen.push(key.to_string());
    Ok(())
}

/// Parse and validate a `.lilascene` document. `file` is only used by the
/// caller to render the error; the line is stored in `SceneError`.
pub fn parse_scene(text: &str) -> Result<Scene, SceneError> {
    let mut format = "lilascene".to_string();
    let mut format_set = false;
    let mut version: Option<(u32, u32)> = None; // (value, line)
    let mut scene_name: Option<(String, u32)> = None;
    let mut width: Option<(u32, u32)> = None;
    let mut height: Option<(u32, u32)> = None;
    let mut raw_nodes: Vec<RawNode> = Vec::new();
    let mut raw_joints: Vec<RawJoint> = Vec::new();
    let mut raw_triggers: Vec<RawTrigger> = Vec::new();
    let mut cur: Option<RawNode> = None;
    let mut cur_joint: Option<RawJoint> = None;
    let mut cur_trigger: Option<RawTrigger> = None;
    let mut top_seen: Vec<String> = Vec::new();

    for (i, rawline) in text.lines().enumerate() {
        let ln = i as u32 + 1;
        let line = strip_comment(rawline);
        let t = line.trim();
        if t.is_empty() {
            continue;
        }
        if t == "[[node]]" || t == "[[joint]]" || t == "[[trigger]]" {
            if let Some(n) = cur.take() { raw_nodes.push(n); }
            if let Some(j) = cur_joint.take() { raw_joints.push(j); }
            if let Some(j) = cur_trigger.take() { raw_triggers.push(j); }
            if t == "[[node]]" { cur = Some(RawNode::new(ln)); }
            else if t == "[[joint]]" { cur_joint = Some(RawJoint::new(ln)); }
            else { cur_trigger = Some(RawTrigger::new(ln)); }
            continue;
        }
        if t.starts_with("[[") || t.starts_with('[') {
            return Err(SceneError::new(
                E_SYNTAX,
                ln,
                format!("unknown table '{}': allowed tables are [[node]], [[joint]] and [[trigger]]", t),
            ));
        }
        let eq = match line.find('=') {
            Some(p) => p,
            None => {
                return Err(SceneError::new(
                    E_SYNTAX,
                    ln,
                    format!("expected `key = value`, got '{}'", t),
                ))
            }
        };
        let key = line[..eq].trim();
        let val_txt = line[eq + 1..].trim();
        if !is_ident(key) {
            return Err(SceneError::new(E_SYNTAX, ln, format!("bad key '{}'", key)));
        }
        if val_txt.is_empty() {
            return Err(SceneError::new(E_SYNTAX, ln, format!("key '{}' has no value", key)));
        }
        if let Some(j) = cur_joint.as_mut() {
            check_dup_seen(&mut j.seen, key, ln, E_BAD_JOINT, "joint")?;
            match key {
                "name" => j.name = Some((parse_string(val_txt, ln, "joint name").map_err(|mut e| { e.code = E_BAD_JOINT.into(); e })?, ln)),
                "type" => j.kind = Some((parse_string(val_txt, ln, "joint type").map_err(|mut e| { e.code = E_BAD_JOINT.into(); e })?, ln)),
                "a" => j.a = Some((parse_string(val_txt, ln, "joint a").map_err(|mut e| { e.code = E_BAD_JOINT.into(); e })?, ln)),
                "b" => j.b = Some((parse_string(val_txt, ln, "joint b").map_err(|mut e| { e.code = E_BAD_JOINT.into(); e })?, ln)),
                "anchor_a" | "anchor_b" | "axis" => {
                    let val = parse_val(val_txt, ln, key).map_err(|mut e| { e.code = E_BAD_JOINT.into(); e })?;
                    let v = parse_vec3(&val, ln, key).map_err(|mut e| { e.code = E_BAD_JOINT.into(); e })?;
                    match key {
                        "anchor_a" => j.anchor_a = Some((v, ln)),
                        "anchor_b" => j.anchor_b = Some((v, ln)),
                        _ => j.axis = Some((v, ln)),
                    }
                }
                "lower" | "upper" | "motor_speed" | "motor_force" | "stiffness" | "damping" | "length" => {
                    let val = parse_val(val_txt, ln, key).map_err(|mut e| { e.code = E_BAD_JOINT.into(); e })?;
                    let v = parse_fix_scalar(&val, ln, key, E_BAD_JOINT)?;
                    match key {
                        "lower" => j.lower = Some((v, ln)),
                        "upper" => j.upper = Some((v, ln)),
                        "motor_speed" => j.motor_speed = Some((v, ln)),
                        "motor_force" => j.motor_force = Some((v, ln)),
                        "stiffness" => j.stiffness = Some((v, ln)),
                        "damping" => j.damping = Some((v, ln)),
                        _ => j.length = Some((v, ln)),
                    }
                }
                other => return Err(SceneError::new(E_BAD_JOINT, ln, format!("unknown joint key '{}'", other))),
            }
        } else if let Some(tr) = cur_trigger.as_mut() {
            check_dup_seen(&mut tr.seen, key, ln, E_BAD_TRIGGER, "trigger")?;
            match key {
                "name" => tr.name = Some((parse_string(val_txt, ln, "trigger name").map_err(|mut e| { e.code = E_BAD_TRIGGER.into(); e })?, ln)),
                "center" | "half" => {
                    let val = parse_val(val_txt, ln, key).map_err(|mut e| { e.code = E_BAD_TRIGGER.into(); e })?;
                    let v = parse_vec3(&val, ln, key).map_err(|mut e| { e.code = E_BAD_TRIGGER.into(); e })?;
                    if key == "center" { tr.center = Some((v, ln)); } else { tr.half = Some((v, ln)); }
                }
                other => return Err(SceneError::new(E_BAD_TRIGGER, ln, format!("unknown trigger key '{}'", other))),
            }
        } else if let Some(n) = cur.as_mut() {
            n.check_dup(key, ln)?;
            match key {
                "name" => {
                    let v = parse_string(val_txt, ln, "node name")?;
                    if v.trim().is_empty() {
                        return Err(SceneError::new(E_MISSING_FIELD, ln, "node name must not be empty"));
                    }
                    n.name = Some((v, ln));
                }
                "parent" => {
                    let v = parse_string(val_txt, ln, "parent")?;
                    n.parent = Some((v, ln));
                }
                "type" => {
                    let v = parse_string(val_txt, ln, "type")?;
                    n.kind = Some((v, ln));
                }
                "position" | "rotation" | "scale" => {
                    let val = parse_val(val_txt, ln, key)?;
                    let v = parse_vec3(&val, ln, key)?;
                    match key {
                        "position" => n.position = Some((v, ln)),
                        "rotation" => n.rotation = Some((v, ln)),
                        _ => n.scale = Some((v, ln)),
                    }
                }
                "shape" => n.shape = Some((parse_string(val_txt, ln, "shape")?, ln)),
                "mesh" => n.mesh = Some((parse_string(val_txt, ln, "mesh")?, ln)),
                "material" => n.material = Some((parse_string(val_txt, ln, "material")?, ln)),
                "color" => n.color = Some((parse_string(val_txt, ln, "color")?, ln)),
                "collider" => n.collider = Some((parse_string(val_txt, ln, "collider")?, ln)),
                "tag" => n.tag = Some((parse_string(val_txt, ln, "tag")?, ln)),
                "script" => n.script = Some((parse_string(val_txt, ln, "script")?, ln)),
                "body" => n.body = Some((parse_string(val_txt, ln, "body")?, ln)),
                "half" => {
                    let val = parse_val(val_txt, ln, key)?;
                    let v = parse_vec3(&val, ln, key)?;
                    n.half = Some((v, ln));
                }
                "mass" | "restitution" | "friction" => {
                    let val = parse_val(val_txt, ln, key)?;
                    let v = parse_fix_scalar(&val, ln, key, E_BAD_NUMBER)?;
                    match key {
                        "mass" => n.mass = Some((v, ln)),
                        "restitution" => n.restitution = Some((v, ln)),
                        _ => n.friction = Some((v, ln)),
                    }
                }
                other => {
                    return Err(SceneError::new(
                        E_BAD_FIELD,
                        ln,
                        format!(
                            "unknown node key '{}' (allowed: name parent type position rotation scale shape mesh material color collider tag script body half mass restitution friction)",
                            other
                        ),
                    ))
                }
            }
        } else {
            if top_seen.iter().any(|k| k == key) {
                return Err(SceneError::new(E_BAD_FIELD, ln, format!("duplicate top-level key '{}'", key)));
            }
            top_seen.push(key.to_string());
            match key {
                "format" => {
                    let v = parse_string(val_txt, ln, "format")?;
                    if v != "lilascene" {
                        return Err(SceneError::new(
                            E_BAD_FIELD,
                            ln,
                            format!("format must be \"lilascene\", got \"{}\"", v),
                        ));
                    }
                    format = v;
                    format_set = true;
                }
                "version" => {
                    let v = parse_val(val_txt, ln, "version")?;
                    match v {
                        Val::Num(n) if n.fract() == 0.0 && n >= 0.0 && n <= u32::MAX as f64 => {
                            version = Some((n as u32, ln))
                        }
                        _ => {
                            return Err(SceneError::new(
                                E_BAD_VERSION,
                                ln,
                                "version must be the integer 1",
                            ))
                        }
                    }
                }
                "name" => {
                    let v = parse_string(val_txt, ln, "scene name")?;
                    if v.trim().is_empty() {
                        return Err(SceneError::new(E_BAD_FIELD, ln, "scene name must not be empty"));
                    }
                    scene_name = Some((v, ln));
                }
                "width" | "height" => {
                    let v = parse_val(val_txt, ln, key)?;
                    let n = match v {
                        Val::Num(n) if n.fract() == 0.0 && n >= 16.0 && n <= 1024.0 => n as u32,
                        _ => {
                            return Err(SceneError::new(
                                E_BAD_NUMBER,
                                ln,
                                format!("{} must be an integer in 16..=1024", key),
                            ))
                        }
                    };
                    if key == "width" {
                        width = Some((n, ln));
                    } else {
                        height = Some((n, ln));
                    }
                }
                other => {
                    return Err(SceneError::new(
                        E_BAD_FIELD,
                        ln,
                        format!("unknown top-level key '{}' (allowed: format version name width height)", other),
                    ))
                }
            }
        }
    }
    if let Some(n) = cur.take() { raw_nodes.push(n); }
    if let Some(j) = cur_joint.take() { raw_joints.push(j); }
    if let Some(j) = cur_trigger.take() { raw_triggers.push(j); }
    let _ = format_set;
    let (ver, _ver_line) = match version {
        Some(v) => v,
        None => {
            return Err(SceneError::new(
                E_MISSING_VERSION,
                1,
                "missing required `version = 1` (version the schema from day one)",
            ))
        }
    };
    if ver != 1 {
        let ln = version.unwrap().1;
        return Err(SceneError::new(
            E_BAD_VERSION,
            ln,
            format!("unsupported scene version {} (this lilac reads version 1)", ver),
        ));
    }
    if raw_nodes.is_empty() {
        return Err(SceneError::new(E_MISSING_FIELD, 1, "scene has no [[node]] entries"));
    }
    let (sname, _) = scene_name.unwrap_or(("scene".to_string(), 1));
    let (w, _) = width.unwrap_or((128, 1));
    let (h, _) = height.unwrap_or((128, 1));

    let mut nodes: Vec<SceneNode> = Vec::with_capacity(raw_nodes.len());
    let mut names: HashMap<String, usize> = HashMap::new();
    for (idx, rn) in raw_nodes.iter().enumerate() {
        let (name, name_line) = match &rn.name {
            Some(v) => v.clone(),
            None => {
                return Err(SceneError::new(
                    E_MISSING_FIELD,
                    rn.line,
                    "node is missing `name = \"...\"`",
                ))
            }
        };
        if let Some(prev) = names.get(&name) {
            return Err(SceneError::new(
                E_DUP_NODE,
                name_line,
                format!("duplicate node name '{}' (first at node {})", name, prev),
            ));
        }
        names.insert(name.clone(), idx);
        let (kind_s, kind_line) = match &rn.kind {
            Some(v) => v.clone(),
            None => {
                return Err(SceneError::new(
                    E_MISSING_FIELD,
                    rn.line,
                    format!("node '{}' is missing `type = \"2D\"` or `\"3D\"`", name),
                ))
            }
        };
        let kind = match kind_s.as_str() {
            "2D" => NodeType::Node2D,
            "3D" => NodeType::Node3D,
            other => {
                return Err(SceneError::new(
                    E_UNKNOWN_TYPE,
                    kind_line,
                    format!("node '{}': unknown node type '{}' (want \"2D\" or \"3D\")", name, other),
                ))
            }
        };
        let need_vec = |v: &Option<([Fix32; 3], u32)>, what: &str| -> Result<[Fix32; 3], SceneError> {
            match v {
                Some((a, _)) => Ok(*a),
                None => Err(SceneError::new(
                    E_MISSING_FIELD,
                    rn.line,
                    format!("node '{}' is missing `{} = [x, y, z]`", name, what),
                )),
            }
        };
        let position = need_vec(&rn.position, "position")?;
        let rotation = need_vec(&rn.rotation, "rotation")?;
        let scale = need_vec(&rn.scale, "scale")?;

        // visual block validation
        let has_any_visual = rn.shape.is_some()
            || rn.mesh.is_some()
            || rn.material.is_some()
            || rn.color.is_some();
        let color = match &rn.color {
            Some((s, ln)) => Some(parse_hex_color(s, *ln)?),
            None => None,
        };
        let mut visual: Option<Visual> = None;
        if has_any_visual {
            if rn.shape.is_some() && rn.mesh.is_some() {
                let ln = rn.mesh.as_ref().unwrap().1;
                return Err(SceneError::new(
                    E_BAD_VISUAL,
                    ln,
                    format!("node '{}': give either `shape` or `mesh`, not both", name),
                ));
            }
            if rn.shape.is_none() && rn.mesh.is_none() {
                let ln = rn.material.as_ref().or(rn.color.as_ref()).map(|x| x.1).unwrap_or(rn.line);
                return Err(SceneError::new(
                    E_BAD_VISUAL,
                    ln,
                    format!("node '{}': visual properties need `shape` or `mesh`", name),
                ));
            }
            let shape = match &rn.shape {
                Some((s, ln)) => Some(match s.as_str() {
                    "box" => Shape::Box,
                    "circle" => Shape::Circle,
                    other => {
                        return Err(SceneError::new(
                            E_BAD_VISUAL,
                            *ln,
                            format!("node '{}': unknown shape '{}' (want box or circle)", name, other),
                        ))
                    }
                }),
                None => None,
            };
            let mesh = match &rn.mesh {
                Some((s, ln)) => {
                    if !valid_ref(s) || s.trim().is_empty() {
                        return Err(SceneError::new(
                            E_BAD_VISUAL,
                            *ln,
                            format!("node '{}': mesh reference '{}' is not a name", name, s),
                        ));
                    }
                    Some(s.clone())
                }
                None => None,
            };
            let material = match &rn.material {
                Some((s, ln)) => Some(match s.as_str() {
                    "unlit" => Material::Unlit,
                    "flat" => Material::Flat,
                    "toon" => Material::Toon,
                    "glow" => Material::Glow,
                    other => {
                        return Err(SceneError::new(
                            E_BAD_VISUAL,
                            *ln,
                            format!(
                                "node '{}': unknown material '{}' (want unlit, flat, toon or glow)",
                                name, other
                            ),
                        ))
                    }
                }),
                None => None,
            };
            visual = Some(Visual { shape, mesh, material, color });
        }

        // gameplay block validation
        let has_any_gameplay = rn.collider.is_some() || rn.tag.is_some() || rn.script.is_some();
        let mut gameplay: Option<Gameplay> = None;
        if has_any_gameplay {
            let collider = match &rn.collider {
                Some((s, ln)) => Some(match s.as_str() {
                    "none" => Collider::None,
                    "box" => Collider::Box,
                    "circle" => Collider::Circle,
                    "capsule" => Collider::Capsule,
                    other => {
                        return Err(SceneError::new(
                            E_BAD_GAMEPLAY,
                            *ln,
                            format!(
                                "node '{}': unknown collider '{}' (want none, box, circle or capsule)",
                                name, other
                            ),
                        ))
                    }
                }),
                None => None,
            };
            let tag = match &rn.tag {
                Some((s, ln)) => {
                    if !is_ident(s) {
                        return Err(SceneError::new(
                            E_BAD_GAMEPLAY,
                            *ln,
                            format!("node '{}': tag '{}' must be an identifier", name, s),
                        ));
                    }
                    Some(s.clone())
                }
                None => None,
            };
            let script = match &rn.script {
                Some((s, ln)) => {
                    if !is_ident(s) {
                        return Err(SceneError::new(
                            E_BAD_GAMEPLAY,
                            *ln,
                            format!("node '{}': script '{}' must be an identifier", name, s),
                        ));
                    }
                    Some(s.clone())
                }
                None => None,
            };
            gameplay = Some(Gameplay { collider, tag, script });
        }

        let has_any_physics = rn.body.is_some() || rn.half.is_some() || rn.mass.is_some()
            || rn.restitution.is_some() || rn.friction.is_some();
        let mut physics: Option<BodyPhysics> = None;
        if has_any_physics {
            let (bs, bline) = match &rn.body {
                Some(v) => v.clone(),
                None => return Err(SceneError::new(E_BAD_GAMEPLAY, rn.line, format!("node '{}': physics fields need `body = \"dynamic\"` or `\"static\"`", name))),
            };
            let bkind = match bs.as_str() {
                "dynamic" => BodyKind::Dynamic,
                "static" => BodyKind::Static,
                other => return Err(SceneError::new(E_BAD_GAMEPLAY, bline, format!("node '{}': unknown body '{}' (want dynamic or static)", name, other))),
            };
            let half = match &rn.half {
                Some((h, _)) => *h,
                None => return Err(SceneError::new(E_MISSING_FIELD, rn.line, format!("node '{}': body needs `half = [hx, hy, hz]`", name))),
            };
            if half.iter().any(|h| h.0 <= 0) {
                return Err(SceneError::new(E_BAD_GAMEPLAY, rn.line, format!("node '{}': half extents must be positive", name)));
            }
            let mass = rn.mass.map(|v| v.0).unwrap_or(Fix32(1i64 << 32));
            if bkind == BodyKind::Dynamic && mass.0 <= 0 {
                return Err(SceneError::new(E_BAD_GAMEPLAY, rn.line, format!("node '{}': dynamic body mass must be positive", name)));
            }
            let restitution = rn.restitution.map(|v| v.0).unwrap_or(Fix32(0));
            let friction = rn.friction.map(|v| v.0).unwrap_or(Fix32(1i64 << 31));
            if restitution.0 < 0 || restitution.0 > (1i64 << 32) {
                return Err(SceneError::new(E_BAD_GAMEPLAY, rn.line, format!("node '{}': restitution must be in 0..=1", name)));
            }
            if friction.0 < 0 {
                return Err(SceneError::new(E_BAD_GAMEPLAY, rn.line, format!("node '{}': friction must be non-negative", name)));
            }
            physics = Some(BodyPhysics { kind: bkind, half, mass, restitution, friction });
        }
        let parent = rn.parent.as_ref().map(|(p, _)| p.clone());
        nodes.push(SceneNode { name, parent, kind, position, rotation, scale, visual, gameplay, physics });
    }

    // parent existence
    for (idx, n) in nodes.iter().enumerate() {
        if let Some(p) = &n.parent {
            if !names.contains_key(p) {
                let ln = raw_nodes[idx].parent.as_ref().map(|x| x.1).unwrap_or(raw_nodes[idx].line);
                return Err(SceneError::new(
                    E_UNKNOWN_PARENT,
                    ln,
                    format!("node '{}': unknown parent '{}'", n.name, p),
                ));
            }
        }
    }
    // cycle detection (iterative follow from each node)
    for (idx, n) in nodes.iter().enumerate() {
        if n.parent.is_none() {
            continue;
        }
        let mut seen: Vec<usize> = Vec::new();
        let mut cur = idx;
        while let Some(p) = &nodes[cur].parent {
            if seen.contains(&cur) {
                let ln = raw_nodes[idx].parent.as_ref().map(|x| x.1).unwrap_or(raw_nodes[idx].line);
                return Err(SceneError::new(
                    E_CYCLE,
                    ln,
                    format!("node '{}': parent chain forms a cycle", n.name),
                ));
            }
            seen.push(cur);
            cur = *names.get(p).unwrap();
            if cur == idx {
                let ln = raw_nodes[idx].parent.as_ref().map(|x| x.1).unwrap_or(raw_nodes[idx].line);
                return Err(SceneError::new(
                    E_CYCLE,
                    ln,
                    format!("node '{}': parent chain forms a cycle", n.name),
                ));
            }
        }
    }
    // file order is spawn order: a parent must be spawned before its child
    for (idx, n) in nodes.iter().enumerate() {
        if let Some(p) = &n.parent {
            let pi = *names.get(p).unwrap();
            if pi > idx {
                let ln = raw_nodes[idx].parent.as_ref().map(|x| x.1).unwrap_or(raw_nodes[idx].line);
                return Err(SceneError::new(
                    E_PARENT_ORDER,
                    ln,
                    format!(
                        "node '{}': parent '{}' must appear before its child (file order is spawn order)",
                        n.name, p
                    ),
                ));
            }
        }
    }

    // Slice 7: joints and trigger volumes reference named physics body nodes.
    let mut body_index: HashMap<String, usize> = HashMap::new();
    for (i, n) in nodes.iter().enumerate() {
        if n.physics.is_some() { body_index.insert(n.name.clone(), i); }
    }
    let mut joints: Vec<SceneJoint> = Vec::with_capacity(raw_joints.len());
    for rj in &raw_joints {
        let (jname, jline) = match &rj.name {
            Some(v) => v.clone(),
            None => return Err(SceneError::new(E_BAD_JOINT, rj.line, "joint is missing `name = \"...\"`")),
        };
        if !is_ident(&jname) {
            return Err(SceneError::new(E_BAD_JOINT, jline, format!("joint name '{}' must be an identifier", jname)));
        }
        let (kind_s, kline) = match &rj.kind {
            Some(v) => v.clone(),
            None => return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}' is missing `type`", jname))),
        };
        let kind = match kind_s.as_str() {
            "hinge" => JointType::Hinge,
            "slider" => JointType::Slider,
            "spring" => JointType::Spring,
            "distance" => JointType::Distance,
            "ball" => JointType::Ball,
            other => return Err(SceneError::new(E_BAD_JOINT, kline, format!("joint '{}': unknown type '{}' (want hinge, slider, spring, distance or ball)", jname, other))),
        };
        let (a, aline) = match &rj.a {
            Some(v) => v.clone(),
            None => return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}' is missing `a`", jname))),
        };
        if !body_index.contains_key(&a) {
            return Err(SceneError::new(E_BAD_JOINT, aline, format!("joint '{}': body '{}' is not a physics body node", jname, a)));
        }
        let (b, bline) = match &rj.b {
            Some(v) => v.clone(),
            None => ("world".to_string(), rj.line),
        };
        if b != "world" {
            if !body_index.contains_key(&b) {
                return Err(SceneError::new(E_BAD_JOINT, bline, format!("joint '{}': body '{}' is not a physics body node", jname, b)));
            }
            if b == a {
                return Err(SceneError::new(E_BAD_JOINT, bline, format!("joint '{}': a and b must be different bodies", jname)));
            }
        }
        let (anchor_a, aaline) = match &rj.anchor_a {
            Some(v) => v.clone(),
            None => return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}' is missing `anchor_a = [x, y, z]`", jname))),
        };
        let (anchor_b, abline) = match &rj.anchor_b {
            Some(v) => v.clone(),
            None => return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}' is missing `anchor_b = [x, y, z]`", jname))),
        };
        let (axis, axline) = match &rj.axis {
            Some(v) => v.clone(),
            None => {
                if matches!(kind, JointType::Hinge | JointType::Slider) {
                    return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}' needs `axis = [x, y, z]`", jname)));
                }
                ([Fix32(0), Fix32(1i64 << 32), Fix32(0)], rj.line)
            }
        };
        if (kind == JointType::Hinge || kind == JointType::Slider)
            && axis.iter().all(|v| v.0 == 0) {
            return Err(SceneError::new(E_BAD_JOINT, axline, format!("joint '{}': axis must be non-zero", jname)));
        }
        let z = Fix32(0);
        let lower = rj.lower.map(|v| v.0).unwrap_or(z);
        let upper = rj.upper.map(|v| v.0).unwrap_or(z);
        let motor_speed = rj.motor_speed.map(|v| v.0).unwrap_or(z);
        let motor_force = rj.motor_force.map(|v| v.0).unwrap_or(z);
        let stiffness = rj.stiffness.map(|v| v.0).unwrap_or(z);
        let damping = rj.damping.map(|v| v.0).unwrap_or(z);
        let length = rj.length.map(|v| v.0).unwrap_or(z);
        match kind {
            JointType::Hinge | JointType::Slider => {
                if rj.lower.is_none() || rj.upper.is_none() {
                    return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}': {} needs `lower` and `upper` limits", jname, kind_s)));
                }
                if lower.0 > upper.0 {
                    return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}': lower limit must be <= upper", jname)));
                }
                if motor_force.0 < 0 {
                    return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}': motor_force must be non-negative", jname)));
                }
            }
            JointType::Spring => {
                if rj.stiffness.is_none() || rj.damping.is_none() || rj.length.is_none() {
                    return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}': spring needs `stiffness`, `damping` and `length`", jname)));
                }
                if stiffness.0 < 0 || damping.0 < 0 || length.0 <= 0 {
                    return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}': spring needs stiffness>=0, damping>=0, length>0", jname)));
                }
            }
            JointType::Distance => {
                if rj.length.is_none() || length.0 <= 0 {
                    return Err(SceneError::new(E_BAD_JOINT, rj.line, format!("joint '{}': distance needs `length > 0`", jname)));
                }
            }
            JointType::Ball => {}
        }
        joints.push(SceneJoint { name: jname, kind, a, b, anchor_a, anchor_b, axis,
            lower, upper, motor_speed, motor_force, stiffness, damping, length });
    }
    let mut triggers: Vec<SceneTrigger> = Vec::with_capacity(raw_triggers.len());
    for rt in &raw_triggers {
        let (tname, tline) = match &rt.name {
            Some(v) => v.clone(),
            None => return Err(SceneError::new(E_BAD_TRIGGER, rt.line, "trigger is missing `name = \"...\"`")),
        };
        if !is_ident(&tname) {
            return Err(SceneError::new(E_BAD_TRIGGER, tline, format!("trigger name '{}' must be an identifier", tname)));
        }
        let center = match &rt.center {
            Some(v) => v.0,
            None => return Err(SceneError::new(E_BAD_TRIGGER, rt.line, format!("trigger '{}' is missing `center = [x, y, z]`", tname))),
        };
        let half = match &rt.half {
            Some(v) => v.0,
            None => return Err(SceneError::new(E_BAD_TRIGGER, rt.line, format!("trigger '{}' is missing `half = [hx, hy, hz]`", tname))),
        };
        if half.iter().any(|h| h.0 <= 0) {
            return Err(SceneError::new(E_BAD_TRIGGER, rt.line, format!("trigger '{}': half extents must be positive", tname)));
        }
        triggers.push(SceneTrigger { name: tname, center, half });
    }

    Ok(Scene {
        format,
        version: ver,
        name: sname,
        width: w,
        height: h,
        nodes,
        joints,
        triggers,
    })
}

pub fn load_scene_file(path: &str) -> Result<Scene, SceneError> {
    let text = std::fs::read_to_string(path).map_err(|e| {
        SceneError::new(E_SYNTAX, 0, format!("cannot read '{}': {}", path, e))
    })?;
    parse_scene(&text)
}

// ---------------------------------------------------------------------------
// Canonical save
// ---------------------------------------------------------------------------

fn quote(s: &str) -> String {
    let mut out = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn vec3_text(v: &[Fix32; 3]) -> String {
    format!("[{}, {}, {}]", v[0].text(), v[1].text(), v[2].text())
}

fn shape_name(s: Shape) -> &'static str {
    match s {
        Shape::Box => "box",
        Shape::Circle => "circle",
    }
}

fn material_name(m: Material) -> &'static str {
    match m {
        Material::Unlit => "unlit",
        Material::Flat => "flat",
        Material::Toon => "toon",
        Material::Glow => "glow",
    }
}

fn collider_name(c: Collider) -> &'static str {
    match c {
        Collider::None => "none",
        Collider::Box => "box",
        Collider::Circle => "circle",
        Collider::Capsule => "capsule",
    }
}

/// Canonical text. Load -> save -> load -> save is byte-identical.
pub fn format_scene(scene: &Scene) -> String {
    let mut out = String::new();
    out.push_str("# lilascene v1 — generated by lilac scene save (canonical)\n");
    out.push_str("format = \"lilascene\"\n");
    out.push_str(&format!("version = {}\n", scene.version));
    out.push_str(&format!("name = {}\n", quote(&scene.name)));
    out.push_str(&format!("width = {}\n", scene.width));
    out.push_str(&format!("height = {}\n", scene.height));
    for n in &scene.nodes {
        out.push_str("\n[[node]]\n");
        out.push_str(&format!("name = {}\n", quote(&n.name)));
        if let Some(p) = &n.parent {
            out.push_str(&format!("parent = {}\n", quote(p)));
        }
        out.push_str(&format!(
            "type = {}\n",
            match n.kind {
                NodeType::Node2D => "\"2D\"",
                NodeType::Node3D => "\"3D\"",
            }
        ));
        out.push_str(&format!("position = {}\n", vec3_text(&n.position)));
        out.push_str(&format!("rotation = {}\n", vec3_text(&n.rotation)));
        out.push_str(&format!("scale = {}\n", vec3_text(&n.scale)));
        if let Some(v) = &n.visual {
            if let Some(s) = v.shape {
                out.push_str(&format!("shape = {}\n", quote(shape_name(s))));
            }
            if let Some(m) = &v.mesh {
                out.push_str(&format!("mesh = {}\n", quote(m)));
            }
            if let Some(m) = v.material {
                out.push_str(&format!("material = {}\n", quote(material_name(m))));
            }
            if let Some(c) = v.color {
                out.push_str(&format!("color = \"#{:06X}\"\n", c));
            }
        }
        if let Some(g) = &n.gameplay {
            if let Some(c) = g.collider {
                out.push_str(&format!("collider = {}\n", quote(collider_name(c))));
            }
            if let Some(t) = &g.tag {
                out.push_str(&format!("tag = {}\n", quote(t)));
            }
            if let Some(s) = &g.script {
                out.push_str(&format!("script = {}\n", quote(s)));
            }
        }
        if let Some(ph) = &n.physics {
            out.push_str(&format!("body = {}\n", quote(match ph.kind { BodyKind::Dynamic => "dynamic", BodyKind::Static => "static" })));
            out.push_str(&format!("half = {}\n", vec3_text(&ph.half)));
            out.push_str(&format!("mass = {}\n", ph.mass.text()));
            out.push_str(&format!("restitution = {}\n", ph.restitution.text()));
            out.push_str(&format!("friction = {}\n", ph.friction.text()));
        }
    }
    for j in &scene.joints {
        out.push_str("\n[[joint]]\n");
        out.push_str(&format!("name = {}\n", quote(&j.name)));
        out.push_str(&format!("type = {}\n", quote(match j.kind {
            JointType::Hinge => "hinge", JointType::Slider => "slider", JointType::Spring => "spring",
            JointType::Distance => "distance", JointType::Ball => "ball",
        })));
        out.push_str(&format!("a = {}\n", quote(&j.a)));
        out.push_str(&format!("b = {}\n", quote(&j.b)));
        out.push_str(&format!("anchor_a = {}\n", vec3_text(&j.anchor_a)));
        out.push_str(&format!("anchor_b = {}\n", vec3_text(&j.anchor_b)));
        out.push_str(&format!("axis = {}\n", vec3_text(&j.axis)));
        out.push_str(&format!("lower = {}\n", j.lower.text()));
        out.push_str(&format!("upper = {}\n", j.upper.text()));
        out.push_str(&format!("motor_speed = {}\n", j.motor_speed.text()));
        out.push_str(&format!("motor_force = {}\n", j.motor_force.text()));
        out.push_str(&format!("stiffness = {}\n", j.stiffness.text()));
        out.push_str(&format!("damping = {}\n", j.damping.text()));
        out.push_str(&format!("length = {}\n", j.length.text()));
    }
    for tr in &scene.triggers {
        out.push_str("\n[[trigger]]\n");
        out.push_str(&format!("name = {}\n", quote(&tr.name)));
        out.push_str(&format!("center = {}\n", vec3_text(&tr.center)));
        out.push_str(&format!("half = {}\n", vec3_text(&tr.half)));
    }
    out
}

/// Apply a small native edit script to a scene (Slice 3c).
///
/// One edit per line: `NodeName.field = value`, comments start with `#`.
/// Supported fields: `name` (quoted string), `position` / `rotation` / `scale`
/// (three decimal numbers, comma separated, optional brackets), `color`
/// (`#RRGGBB` or a quoted colour). Renaming a node updates its children's
/// parent links. Returns the number of applied edits. The edited scene is
/// re-parsed through the normal validator before it is returned.
pub fn apply_edit_script(scene: &mut Scene, text: &str) -> Result<usize, SceneError> {
    let mut count = 0usize;
    for (idx, raw) in text.lines().enumerate() {
        let line = (idx + 1) as u32;
        let stmt = strip_comment(raw).trim().to_string();
        if stmt.is_empty() {
            continue;
        }
        let eq = match stmt.find('=') {
            Some(i) => i,
            None => {
                return Err(SceneError::new(
                    E_SYNTAX,
                    line,
                    format!("edit '{}': expected 'Node.field = value'", stmt),
                ));
            }
        };
        let lhs = stmt[..eq].trim();
        let rhs = stmt[eq + 1..].trim();
        let dot = match lhs.rfind('.') {
            Some(i) => i,
            None => {
                return Err(SceneError::new(
                    E_SYNTAX,
                    line,
                    format!("edit '{}': expected 'Node.field' on the left", stmt),
                ));
            }
        };
        let node_name = lhs[..dot].trim();
        let field = lhs[dot + 1..].trim();
        let node_idx = match scene.nodes.iter().position(|n| n.name == node_name) {
            Some(i) => i,
            None => {
                return Err(SceneError::new(
                    E_BAD_FIELD,
                    line,
                    format!("edit '{}': no scene node named '{}'", stmt, node_name),
                ));
            }
        };
        match field {
            "name" => {
                let new_name = parse_string(rhs, line, "name")?;
                if new_name.trim().is_empty() {
                    return Err(SceneError::new(E_BAD_FIELD, line, "edit name: empty name"));
                }
                if new_name != node_name && scene.nodes.iter().any(|n| n.name == new_name) {
                    return Err(SceneError::new(
                        E_DUP_NODE,
                        line,
                        format!("edit name: node '{}' already exists", new_name),
                    ));
                }
                let old_name = scene.nodes[node_idx].name.clone();
                scene.nodes[node_idx].name = new_name.clone();
                for n in scene.nodes.iter_mut() {
                    if n.parent.as_deref() == Some(old_name.as_str()) {
                        n.parent = Some(new_name.clone());
                    }
                }
            }
            "position" | "rotation" | "scale" => {
                let mut body = rhs.trim();
                if body.starts_with('[') && body.ends_with(']') {
                    body = &body[1..body.len() - 1];
                }
                let parts: Vec<&str> = body.split(',').map(|x| x.trim()).collect();
                if parts.len() != 3 {
                    return Err(SceneError::new(
                        E_BAD_NUMBER,
                        line,
                        format!("edit {}: expected three numbers, got '{}'", field, rhs),
                    ));
                }
                let mut vals = [Fix32(0); 3];
                for (i, part) in parts.iter().enumerate() {
                    let v: f64 = match part.parse() {
                        Ok(v) => v,
                        Err(_) => {
                            return Err(SceneError::new(
                                E_BAD_NUMBER,
                                line,
                                format!("edit {}: '{}' is not a number", field, part),
                            ));
                        }
                    };
                    vals[i] = Fix32::from_f64(v, line, field)?;
                }
                let n = &mut scene.nodes[node_idx];
                match field {
                    "position" => n.position = vals,
                    "rotation" => n.rotation = vals,
                    _ => n.scale = vals,
                }
            }
            "color" => {
                let mut c = rhs;
                if c.starts_with('"') && c.ends_with('"') && c.len() >= 2 {
                    c = &c[1..c.len() - 1];
                }
                let c = c.strip_prefix('#').unwrap_or(c);
                if c.len() != 6 || !c.chars().all(|ch| ch.is_ascii_hexdigit()) {
                    return Err(SceneError::new(
                        E_BAD_COLOR,
                        line,
                        format!("edit color: expected #RRGGBB, got '{}'", rhs),
                    ));
                }
                let rgb = u32::from_str_radix(c, 16).unwrap_or(0);
                let n = &mut scene.nodes[node_idx];
                let vis = n.visual.get_or_insert_with(|| Visual {
                    shape: None,
                    mesh: None,
                    material: None,
                    color: None,
                });
                vis.color = Some(rgb);
            }
            _ => {
                return Err(SceneError::new(
                    E_BAD_FIELD,
                    line,
                    format!("edit '{}': unsupported field '{}' (want name|position|rotation|scale|color)", stmt, field),
                ));
            }
        }
        count += 1;
    }
    let text = format_scene(scene);
    *scene = parse_scene(&text)?;
    Ok(count)
}

/// Deterministic tree dump for gates and debugging. Every value is exact.
pub fn dump_scene(scene: &Scene) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "scene format={} version={} name={} size={}x{} nodes={}\n",
        scene.format,
        scene.version,
        scene.name,
        scene.width,
        scene.height,
        scene.nodes.len()
    ));
    for (i, n) in scene.nodes.iter().enumerate() {
        let vis = match &n.visual {
            Some(v) => format!(
                "shape:{},mesh:{},material:{},color:{}",
                v.shape.map(shape_name).unwrap_or("-"),
                v.mesh.as_deref().unwrap_or("-"),
                v.material.map(material_name).unwrap_or("-"),
                v.color.map(|c| format!("#{:06X}", c)).unwrap_or_else(|| "-".to_string())
            ),
            None => "-".to_string(),
        };
        let gp = match &n.gameplay {
            Some(g) => format!(
                "collider:{},tag:{},script:{}",
                g.collider.map(collider_name).unwrap_or("-"),
                g.tag.as_deref().unwrap_or("-"),
                g.script.as_deref().unwrap_or("-")
            ),
            None => "-".to_string(),
        };
        out.push_str(&format!(
            "node {} name={} parent={} type={} pos=({},{},{}) rot=({},{},{}) scale=({},{},{}) visual={} gameplay={}\n",
            i,
            n.name,
            n.parent.as_deref().unwrap_or("-"),
            match n.kind {
                NodeType::Node2D => "2D",
                NodeType::Node3D => "3D",
            },
            n.position[0].text(),
            n.position[1].text(),
            n.position[2].text(),
            n.rotation[0].text(),
            n.rotation[1].text(),
            n.rotation[2].text(),
            n.scale[0].text(),
            n.scale[1].text(),
            n.scale[2].text(),
            vis,
            gp
        ));
    }
    for (i, j) in scene.joints.iter().enumerate() {
        out.push_str(&format!(
            "joint {} name={} type={} a={} b={} anchor_a=({},{},{}) anchor_b=({},{},{}) axis=({},{},{}) lower={} upper={} motor_speed={} motor_force={} stiffness={} damping={} length={}\n",
            i, j.name,
            match j.kind { JointType::Hinge => "hinge", JointType::Slider => "slider", JointType::Spring => "spring", JointType::Distance => "distance", JointType::Ball => "ball" },
            j.a, j.b,
            j.anchor_a[0].text(), j.anchor_a[1].text(), j.anchor_a[2].text(),
            j.anchor_b[0].text(), j.anchor_b[1].text(), j.anchor_b[2].text(),
            j.axis[0].text(), j.axis[1].text(), j.axis[2].text(),
            j.lower.text(), j.upper.text(), j.motor_speed.text(), j.motor_force.text(),
            j.stiffness.text(), j.damping.text(), j.length.text()
        ));
    }
    for (i, tr) in scene.triggers.iter().enumerate() {
        out.push_str(&format!(
            "trigger {} name={} center=({},{},{}) half=({},{},{})\n",
            i, tr.name,
            tr.center[0].text(), tr.center[1].text(), tr.center[2].text(),
            tr.half[0].text(), tr.half[1].text(), tr.half[2].text()
        ));
    }
    out
}

/// Sabotage hook for the gate's anti-vacuous leg. Mutates the parsed tree
/// deterministically and returns the landed line the gate must assert first.
pub fn corrupt_tree(scene: &mut Scene) -> String {
    if let Some(n) = scene.nodes.first_mut() {
        n.position[0] = Fix32(n.position[0].0.saturating_add(1i64 << 32));
        format!(
            "CORRUPT scene: first node '{}' position x += 1.0 (sabotage landed)",
            n.name
        )
    } else {
        "CORRUPT scene: no nodes (sabotage landed)".to_string()
    }
}

// ---------------------------------------------------------------------------
// Compile-time bake: scene tree -> ordinary LILA source
// ---------------------------------------------------------------------------

/// Q24.8 literal/expression for a Q32.32 value. Two-decimal values become a
/// plain fixed literal; any other value uses `(raw / 256.0)`, which is exact
/// Q24.8 integer division (the lexer's 2-decimal literal limit never clips).
fn q24_lit(f: Fix32) -> String {
    let v = f.0 as f64 / 4294967296.0;
    let raw = (v * 256.0).round() as i64;
    if raw.rem_euclid(64) == 0 {
        let neg = raw < 0;
        let a = raw.abs();
        let whole = a / 256;
        let frac_raw = (a % 256) as u32;
        let frac = frac_raw * 100 / 256;
        let mut fs = format!("{:02}", frac);
        while fs.len() > 1 && fs.ends_with('0') {
            fs.pop();
        }
        format!("{}{}.{}", if neg { "-" } else { "" }, whole, fs)
    } else {
        format!("({} / 256.0)", raw)
    }
}

fn ang_lit(f: Fix32) -> String {
    let deg = f.0 as f64 / 4294967296.0;
    let units = (deg * 4096.0 / 360.0).round() as i64;
    format!("ang({})", units.rem_euclid(4096))
}

fn shape_code(n: &SceneNode) -> u8 {
    match &n.visual {
        None => 0,
        Some(v) => {
            if v.mesh.is_some() {
                3
            } else {
                match v.shape {
                    Some(Shape::Box) => 1,
                    Some(Shape::Circle) => 2,
                    None => 0,
                }
            }
        }
    }
}

fn material_code(n: &SceneNode) -> u8 {
    match n.visual.as_ref().and_then(|v| v.material) {
        None | Some(Material::Unlit) => 0,
        Some(Material::Flat) => 1,
        Some(Material::Toon) => 2,
        Some(Material::Glow) => 3,
    }
}

fn collider_code(n: &SceneNode) -> u8 {
    match n.gameplay.as_ref().and_then(|g| g.collider) {
        None | Some(Collider::None) => 0,
        Some(Collider::Box) => 1,
        Some(Collider::Circle) => 2,
        Some(Collider::Capsule) => 3,
    }
}

fn first_id<'a>(vals: impl Iterator<Item = Option<&'a String>>) -> HashMap<&'a str, u16> {
    let mut m: HashMap<&'a str, u16> = HashMap::new();
    let mut next: u16 = 1;
    for v in vals.flatten() {
        if !m.contains_key(v.as_str()) {
            m.insert(v.as_str(), next);
            next = next.wrapping_add(1);
        }
    }
    m
}

/// The reusable unit inside a game: render block, entity type, spawn helper
/// and per-node draw helper. Names are fixed (`SceneNode`, `scene_spawn`,
/// `scene_draw_node`); a game includes one scene file.
pub fn lower_snippet(scene: &Scene) -> String {
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from the named .lilascene — do not edit.\n");
    if !scene.triggers.is_empty() {
        let cap = (((scene.triggers.len() * 4) + 15) / 16 * 16).max(64);
        out.push_str(&format!("global {{\n  arr f32[{}] __phys_trigger_state\n}}\n", cap));
    }
    let boxes = scene.nodes.iter().filter(|n| matches!(shape_code(n), 1 | 3)).count() as u32;
    let circles = scene.nodes.iter().filter(|n| shape_code(n) == 2).count() as u32;
    // Slice 4: 128 box slots leave room for the editor's collider/hitbox wire
    // overlay (12 edges x 2 boxes per node) on top of scene + gizmo rows.
    let cap_boxes = boxes.clamp(128, 256);
    let cap_nodes = circles.clamp(16, 256);
    let max_prims = (cap_boxes + cap_nodes).min(2048);
    out.push_str("render #scene {\n");
    out.push_str(&format!("  prim glow nodes ({});\n", cap_nodes));
    out.push_str(&format!("  prim box boxes ({});\n", cap_boxes));
    out.push_str(&format!("  max_prims: {};\n  tile: 32;\n}}\n", max_prims));
    out.push_str(
        "entity SceneNode {\n\
         \x20 x: fixed  y: fixed  z: fixed  vx: fixed  vy: fixed\n\
         \x20 rx: ang  ry: ang  rz: ang\n\
         \x20 sx: fixed  sy: fixed  sz: fixed\n\
         \x20 ntype: u8  shape: u8  cr: u8  cg: u8  cb: u8  material: u8  collider: u8\n\
         \x20 tag: u16  script: u16  mesh: u16\n\
         }\n",
    );
    let tag_ids = first_id(scene.nodes.iter().map(|n| n.gameplay.as_ref().and_then(|g| g.tag.as_ref())));
    let script_ids = first_id(scene.nodes.iter().map(|n| n.gameplay.as_ref().and_then(|g| g.script.as_ref())));
    let mesh_ids = first_id(scene.nodes.iter().map(|n| n.visual.as_ref().and_then(|v| v.mesh.as_ref())));
    let idx_of: HashMap<&str, usize> = scene
        .nodes
        .iter()
        .enumerate()
        .map(|(i, n)| (n.name.as_str(), i))
        .collect();

    out.push_str("fn scene_spawn() {\n");
    for (i, n) in scene.nodes.iter().enumerate() {
        let color = n.visual.as_ref().and_then(|v| v.color).unwrap_or(0xFFFFFF);
        let cr = (color >> 16) & 0xFF;
        let cg = (color >> 8) & 0xFF;
        let cb = color & 0xFF;
        let ntype = match n.kind {
            NodeType::Node2D => 0,
            NodeType::Node3D => 1,
        };
        let tag = n
            .gameplay
            .as_ref()
            .and_then(|g| g.tag.as_ref())
            .map(|s| *tag_ids.get(s.as_str()).unwrap_or(&0))
            .unwrap_or(0);
        let script = n
            .gameplay
            .as_ref()
            .and_then(|g| g.script.as_ref())
            .map(|s| *script_ids.get(s.as_str()).unwrap_or(&0))
            .unwrap_or(0);
        let mesh = n
            .visual
            .as_ref()
            .and_then(|v| v.mesh.as_ref())
            .map(|s| *mesh_ids.get(s.as_str()).unwrap_or(&0))
            .unwrap_or(0);
        let mut fields: Vec<String> = vec![
            format!("x: {}", q24_lit(n.position[0])),
            format!("y: {}", q24_lit(n.position[1])),
            format!("z: {}", q24_lit(n.position[2])),
            format!("rx: {}", ang_lit(n.rotation[0])),
            format!("ry: {}", ang_lit(n.rotation[1])),
            format!("rz: {}", ang_lit(n.rotation[2])),
            format!("sx: {}", q24_lit(n.scale[0])),
            format!("sy: {}", q24_lit(n.scale[1])),
            format!("sz: {}", q24_lit(n.scale[2])),
            format!("ntype: {}", ntype),
            format!("shape: {}", shape_code(n)),
            format!("cr: {}", cr),
            format!("cg: {}", cg),
            format!("cb: {}", cb),
            format!("material: {}", material_code(n)),
            format!("collider: {}", collider_code(n)),
            format!("tag: {}", tag),
            format!("script: {}", script),
            format!("mesh: {}", mesh),
        ];
        if let Some(p) = &n.parent {
            fields.push(format!("parent: n{}", idx_of[p.as_str()]));
        }
        out.push_str(&format!(
            "  let n{} = spawn SceneNode {{ {} }};\n",
            i,
            fields.join(", ")
        ));
    }
    out.push_str("}\n");
    out.push_str(
        "fn scene_draw_node(e: SceneNode) {\n\
         \x20 let col = 0xFF000000 + (e.cr << 16) + (e.cg << 8) + e.cb;\n\
         \x20 if (e.shape == 1) { drawq(#boxes, box, e.x, e.y, e.z, e.sx * 4.0, e.sy * 4.0, e.sz * 4.0, e.rx, e.ry, e.rz, col); }\n\
         \x20 else if (e.shape == 2) { drawq(#nodes, e.x, e.y, e.z, e.sx * 4.0, 0, col); }\n\
         \x20 else if (e.shape == 3) { drawq(#boxes, box, e.x, e.y, e.z, e.sx * 4.0, e.sy * 4.0, e.sz * 4.0, e.rx, e.ry, e.rz, col); }\n\
         }\n",
    );
    // Slice 7: physics declarations emitted only when the scene declares them,
    // so a scene with no bodies/joints/triggers lowers byte-for-byte as before
    // and a game with no joints carries no joint calls (dead-feature strip).
    let has_physics = scene.nodes.iter().any(|n| n.physics.is_some());
    if has_physics {
        let phys_bodies: Vec<(usize, &BodyPhysics)> = scene.nodes.iter().enumerate()
            .filter_map(|(i, n)| n.physics.as_ref().map(|p| (i, p))).collect();
        let mut body_ids: HashMap<&str, usize> = HashMap::new();
        for (id, (ni, _)) in phys_bodies.iter().enumerate() {
            body_ids.insert(scene.nodes[*ni].name.as_str(), id);
        }
        out.push_str("fn scene_physics_init() {\n");
        for (id, (ni, ph)) in phys_bodies.iter().enumerate() {
            let n = &scene.nodes[*ni];
            let px = fix_to_f32(n.position[0]); let py = fix_to_f32(n.position[1]); let pz = fix_to_f32(n.position[2]);
            let hx = fix_to_f32(ph.half[0]); let hy = fix_to_f32(ph.half[1]); let hz = fix_to_f32(ph.half[2]);
            let mass = if ph.kind == BodyKind::Dynamic { fix_to_f32(ph.mass) } else { 0.0 };
            out.push_str(&format!(
                "  let pb{} = phys_add_body({}f, {}f, {}f, {}f, {}f, {}f, {}f, {}f, {}f);\n",
                id, f32_lit(px), f32_lit(py), f32_lit(pz), f32_lit(hx), f32_lit(hy), f32_lit(hz),
                f32_lit(mass), f32_lit(fix_to_f32(ph.restitution)), f32_lit(fix_to_f32(ph.friction))
            ));
        }
        if !scene.joints.is_empty() {
            out.push_str("  call scene_joint_init();\n");
        }
        if !scene.triggers.is_empty() {
            out.push_str("  call scene_trigger_init();\n");
        }
        out.push_str("}\n");
        if !scene.joints.is_empty() {
            out.push_str("fn scene_joint_init() {\n");
            for (ji, j) in scene.joints.iter().enumerate() {
                let aid = body_ids[j.a.as_str()];
                let bid: i32 = if j.b == "world" { -1 } else { body_ids[j.b.as_str()] as i32 };
                let kind_code: i32 = match j.kind { JointType::Hinge => 0, JointType::Slider => 1, JointType::Spring => 2, JointType::Distance => 3, JointType::Ball => 4 };
                let mut lower = fix_to_f32(j.lower);
                if matches!(j.kind, JointType::Spring | JointType::Distance) { lower = fix_to_f32(j.length); }
                out.push_str(&format!(
                    "  let j{ji} = phys_add_joint({kind_code}, {aid}, {bid}, {}f, {}f, {}f, {}f, {}f, {}f, {}f, {}f, {}f, {}f, {}f, {}f, {}f, {}f, {}f);\n",
                    f32_lit(fix_to_f32(j.anchor_a[0])), f32_lit(fix_to_f32(j.anchor_a[1])), f32_lit(fix_to_f32(j.anchor_a[2])),
                    f32_lit(fix_to_f32(j.anchor_b[0])), f32_lit(fix_to_f32(j.anchor_b[1])), f32_lit(fix_to_f32(j.anchor_b[2])),
                    f32_lit(fix_to_f32(j.axis[0])), f32_lit(fix_to_f32(j.axis[1])), f32_lit(fix_to_f32(j.axis[2])),
                    f32_lit(lower), f32_lit(fix_to_f32(j.upper)), f32_lit(fix_to_f32(j.motor_speed)),
                    f32_lit(fix_to_f32(j.motor_force)), f32_lit(fix_to_f32(j.stiffness)),
                    f32_lit(fix_to_f32(j.damping))
                ));
            }
            out.push_str("}\n");
        }
        if !scene.triggers.is_empty() {
            out.push_str("fn scene_trigger_init() {\n");
            for (ti, tr) in scene.triggers.iter().enumerate() {
                out.push_str(&format!(
                    "  let trig{ti} = phys_add_trigger({}f, {}f, {}f, {}f, {}f, {}f);\n",
                    f32_lit(fix_to_f32(tr.center[0])), f32_lit(fix_to_f32(tr.center[1])), f32_lit(fix_to_f32(tr.center[2])),
                    f32_lit(fix_to_f32(tr.half[0])), f32_lit(fix_to_f32(tr.half[1])), f32_lit(fix_to_f32(tr.half[2]))
                ));
            }
            out.push_str("}\n");
            out.push_str("fn scene_trigger_sync() {\n");
            for ti in 0..scene.triggers.len() {
                out.push_str(&format!("  let trd{ti} = phys_trigger_read({ti}, __phys_trigger_state, {});\n", ti * 4));
            }
            out.push_str("}\n");
        }
    }
    out
}

fn fix_to_f32(v: Fix32) -> f32 {
    (v.0 as f64 / 4294967296.0) as f32
}

fn f32_lit(v: f32) -> String {
    format!("{:?}", v)
}

fn title_of(s: &str) -> String {
    let mut t: String = s
        .chars()
        .map(|c| if c.is_ascii_alphanumeric() { c.to_ascii_uppercase() } else { ' ' })
        .collect();
    while t.contains("  ") {
        t = t.replace("  ", " ");
    }
    let t = t.trim();
    if t.is_empty() { "SCENE".to_string() } else { t.chars().take(40).collect() }
}

/// Complete standalone game for `lilac build sample.lilascene`.
pub fn lower_standalone(scene: &Scene) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "// GENERATED by lilac from scene '{}' (.lilascene v{}) — do not edit.\n",
        scene.name, scene.version
    ));
    out.push_str(&format!(
        "game {{ title: \"{}\"  width: {}  height: {}  wrap: false  capacity {{ entities: 16 }} }}\n",
        title_of(&scene.name),
        scene.width,
        scene.height
    ));
    out.push_str(&lower_snippet(scene));
    out.push_str("fn init() { call scene_spawn(); }\n");
    out.push_str("fn update() { }\n");
    out.push_str("fn draw() { for (n: SceneNode) { call scene_draw_node(n); } }\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "\
format = \"lilascene\"
version = 1
name = \"unit\"
width = 64
height = 48

[[node]]
name = \"Root\"
type = \"2D\"
position = [16.0, 24.0, 0.0]
rotation = [0.0, 0.0, 15.0]
scale = [2.0, 2.0, 1.0]
shape = \"box\"
color = \"#66CCFF\"
collider = \"box\"
tag = \"player\"

[[node]]
name = \"Child\"
parent = \"Root\"
type = \"3D\"
position = [8.0, 0.0, 0.0]
rotation = [0.0, 0.0, 0.0]
scale = [1.0, 1.0, 1.0]
mesh = \"crate\"
material = \"glow\"
script = \"spin\"
";

    #[test]
    fn parses_and_roundtrips() {
        let s = parse_scene(SAMPLE).unwrap();
        assert_eq!(s.nodes.len(), 2);
        assert_eq!(s.nodes[1].parent.as_deref(), Some("Root"));
        let text = format_scene(&s);
        let s2 = parse_scene(&text).unwrap();
        assert_eq!(s, s2);
        assert_eq!(text, format_scene(&s2));
    }

    #[test]
    fn fix32_roundtrip_edge_values() {
        for v in [0.0f64, 1.5, -0.25, 123.456789, -9999.125, 2147483647.0, -2147483648.0] {
            let f = Fix32::from_f64(v, 1, "x").unwrap();
            let t = f.text();
            let back = Fix32::from_f64(t.parse::<f64>().unwrap(), 1, "x").unwrap();
            assert_eq!(f, back, "{} -> {}", v, t);
        }
    }

    #[test]
    fn named_errors_fire() {
        let cases: &[(&str, &str)] = &[
            ("version 1\n", E_SYNTAX),
            ("format = \"lilascene\"\n", E_MISSING_VERSION),
            ("version = 2\n", E_BAD_VERSION),
            ("version = 1\n[[node]]\nname = \"A\"\ntype = \"4D\"\nposition=[0,0,0]\nrotation=[0,0,0]\nscale=[1,1,1]\n", E_UNKNOWN_TYPE),
            ("version = 1\n[[node]]\nname = \"A\"\ntype = \"2D\"\nposition=[0,0,0]\nrotation=[0,0,0]\nscale=[1,1,1]\n[[node]]\nname = \"A\"\ntype = \"2D\"\nposition=[0,0,0]\nrotation=[0,0,0]\nscale=[1,1,1]\n", E_DUP_NODE),
            ("version = 1\n[[node]]\nname = \"A\"\nparent = \"Z\"\ntype = \"2D\"\nposition=[0,0,0]\nrotation=[0,0,0]\nscale=[1,1,1]\n", E_UNKNOWN_PARENT),
            ("version = 1\n[[node]]\nname = \"A\"\nparent = \"A\"\ntype = \"2D\"\nposition=[0,0,0]\nrotation=[0,0,0]\nscale=[1,1,1]\n", E_CYCLE),
            ("version = 1\n[[node]]\nname = \"A\"\ntype = \"2D\"\nposition=[0,nope,0]\nrotation=[0,0,0]\nscale=[1,1,1]\n", E_BAD_NUMBER),
            ("version = 1\n[[node]]\nname = \"A\"\nposition=[0,0,0]\nrotation=[0,0,0]\nscale=[1,1,1]\n", E_MISSING_FIELD),
            ("version = 1\nwat = 1\n", E_BAD_FIELD),
            ("version = 1\n[[node]]\nname = \"A\"\ntype = \"2D\"\nposition=[0,0,0]\nrotation=[0,0,0]\nscale=[1,1,1]\nshape=\"box\"\ncolor=\"#12\"\n", E_BAD_COLOR),
            ("version = 1\n[[node]]\nname = \"A\"\ntype = \"2D\"\nposition=[0,0,0]\nrotation=[0,0,0]\nscale=[1,1,1]\nshape=\"box\"\nmesh=\"m\"\n", E_BAD_VISUAL),
            ("version = 1\n[[node]]\nname = \"A\"\ntype = \"2D\"\nposition=[0,0,0]\nrotation=[0,0,0]\nscale=[1,1,1]\ncollider=\"triangle\"\n", E_BAD_GAMEPLAY),
        ];
        for (text, code) in cases {
            let e = parse_scene(text).expect_err(code);
            assert_eq!(e.code, *code, "{}", e.msg);
        }
    }

    #[test]
    fn lowering_is_deterministic_and_parented() {
        let s = parse_scene(SAMPLE).unwrap();
        let l = lower_standalone(&s);
        assert!(l.contains("let n0 = spawn SceneNode"));
        assert!(l.contains("parent: n0"));
        assert!(l.contains("drawq(#boxes"));
        assert_eq!(l, lower_standalone(&parse_scene(&format_scene(&s)).unwrap()));
    }

    #[test]
    fn edit_script_roundtrip_and_errors() {
        let mut s = parse_scene(SAMPLE).unwrap();
        let script = "\n# native edit list\nRoot.position = 40.0, 28.0, 0.0\nRoot.rotation = 0.0, 0.0, 45.0\nRoot.scale = 2.5, 1.5, 1.0\nRoot.color = \"#FF8800\"\nChild.position = [4.0, 2.0, 0.0]\nRoot.name = \"Player\"\n";
        let n = apply_edit_script(&mut s, script).unwrap();
        assert_eq!(n, 6);
        assert_eq!(s.nodes[0].name, "Player");
        assert_eq!(s.nodes[1].parent.as_deref(), Some("Player"));
        assert_eq!(s.nodes[0].position[0].text(), "40.0");
        assert_eq!(s.nodes[0].rotation[2].text(), "45.0");
        assert_eq!(s.nodes[0].visual.as_ref().unwrap().color, Some(0xFF8800));
        let text = format_scene(&s);
        let s2 = parse_scene(&text).unwrap();
        assert_eq!(s, s2);
        let mut bad = parse_scene(SAMPLE).unwrap();
        let e = apply_edit_script(&mut bad, "Nope.position = 1,2,3\n").unwrap_err();
        assert_eq!(e.code, E_BAD_FIELD);
        let e = apply_edit_script(&mut bad, "Root.bogus = 1\n").unwrap_err();
        assert_eq!(e.code, E_BAD_FIELD);
        let e = apply_edit_script(&mut bad, "Root.position = 1,2\n").unwrap_err();
        assert_eq!(e.code, E_BAD_NUMBER);
        let e = apply_edit_script(&mut bad, "Root.color = red\n").unwrap_err();
        assert_eq!(e.code, E_BAD_COLOR);
    }

    #[test]
    fn corruption_moves_first_position() {
        let mut s = parse_scene(SAMPLE).unwrap();
        let before = s.nodes[0].position[0];
        let line = corrupt_tree(&mut s);
        assert!(line.contains("CORRUPT scene:"));
        assert_eq!(s.nodes[0].position[0].0, before.0 + (1i64 << 32));
    }
}
