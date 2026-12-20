//! Slice 2a: `.lainput` — named input actions, their bindings, and the
//! compile-time bake that turns them into ordinary LILA.
//!
//! The text file is DEV-TIME ONLY: `lilac` parses and validates it (named
//! `E_INPUT_*` errors with `file:line`, the `.lilascene` style), then lowers
//! the fixed map into a hidden raw-device pool, hidden action-state arrays,
//! and plain LILA poll functions. The runtime never reads the text and never
//! parses it; a cart with no `input_map` takes the old path byte-for-byte.
//!
//! MERGE RULE (documented in docs/INPUT_ACTIONS.md): keyboard bindings in
//! file order first, then gamepad controllers 0..3 in file binding order,
//! then touch bindings. For each binding: the first binding that supplies a
//! nonzero contribution wins. Raw merge happens BEFORE the deadzone, and the
//! deadzone is applied once to the merged value. A missing controller row is
//! all-zero raw state, which is neutral and never an error.
//!
//! DEADZONE LAW: Q24.8 fixed compare; `abs(v) <= deadzone` (emitted as
//! `v <= dz && v >= -dz`) becomes 0.0, otherwise the value is unchanged.
//!
//! FORMAT: a strict TOML subset — top-level `format`, `version`, `name`;
//! repeated `[[action]]` tables (`name`, `kind`, optional `deadzone`);
//! repeated `[[binding]]` tables (`action`, `device`, target field,
//! optional `value`). Unknown keys, duplicate keys, bad numbers and bad
//! names are errors, never ignored. Numbers use at most 2 decimal digits so
//! they round-trip exactly through LILA's Q24.8 fixed literals.

use std::collections::HashMap;
use std::sync::atomic::{AtomicU8, Ordering};

static SABOTAGE_MODE: AtomicU8 = AtomicU8::new(0);

/// Set by the CLI (`--corrupt-input deadzone|merge`); read when a source
/// file's `input_map` directive lowers the map.
pub fn set_sabotage_mode(mode: Sabotage) {
    let v = match mode {
        Sabotage::None => 0,
        Sabotage::Deadzone => 1,
        Sabotage::Merge => 2,
    };
    SABOTAGE_MODE.store(v, Ordering::SeqCst);
}

pub fn current_sabotage_mode() -> Sabotage {
    match SABOTAGE_MODE.load(Ordering::SeqCst) {
        1 => Sabotage::Deadzone,
        2 => Sabotage::Merge,
        _ => Sabotage::None,
    }
}

pub const E_SYNTAX: &str = "E_INPUT_SYNTAX";
pub const E_MISSING_VERSION: &str = "E_INPUT_MISSING_VERSION";
pub const E_BAD_VERSION: &str = "E_INPUT_BAD_VERSION";
pub const E_BAD_FIELD: &str = "E_INPUT_BAD_FIELD";
pub const E_MISSING_FIELD: &str = "E_INPUT_MISSING_FIELD";
pub const E_BAD_NUMBER: &str = "E_INPUT_BAD_NUMBER";
pub const E_BAD_DEADZONE: &str = "E_INPUT_BAD_DEADZONE";
pub const E_DUP_ACTION: &str = "E_INPUT_DUP_ACTION";
pub const E_UNKNOWN_ACTION: &str = "E_INPUT_UNKNOWN_ACTION";
pub const E_UNKNOWN_DEVICE: &str = "E_INPUT_UNKNOWN_DEVICE";
pub const E_UNKNOWN_KEY: &str = "E_INPUT_UNKNOWN_KEY";
pub const E_UNKNOWN_GAMEPAD: &str = "E_INPUT_UNKNOWN_GAMEPAD";
pub const E_UNKNOWN_TOUCH: &str = "E_INPUT_UNKNOWN_TOUCH";
pub const E_BAD_BINDING: &str = "E_INPUT_BAD_BINDING";

/// Every named error code this module can emit (the gate iterates this list).
pub const ERROR_CODES: &[&str] = &[
    E_SYNTAX,
    E_MISSING_VERSION,
    E_BAD_VERSION,
    E_BAD_FIELD,
    E_MISSING_FIELD,
    E_BAD_NUMBER,
    E_BAD_DEADZONE,
    E_DUP_ACTION,
    E_UNKNOWN_ACTION,
    E_UNKNOWN_DEVICE,
    E_UNKNOWN_KEY,
    E_UNKNOWN_GAMEPAD,
    E_UNKNOWN_TOUCH,
    E_BAD_BINDING,
];

pub const MAX_ACTIONS: usize = 16;
pub const MAX_CONTROLLERS: usize = 4;

/// Hidden raw-device pool magic split into two u16 cell fields (a pool field
/// is at most 16 bits wide; two fields keep the magic a single exact cell
/// pair in the hidden schema).
pub const RAW_MAGIC_HI: u16 = 0x494E; // "IN"
pub const RAW_MAGIC_LO: u16 = 0x5054; // "PT"
pub const RAW_FIELDS: u32 = 12;

/// Hidden raw-device pool field indices (same order in every row 0..3).
pub const F_MAGIC_HI: u32 = 0;
pub const F_MAGIC_LO: u32 = 1;
pub const F_BTN: u32 = 2;
pub const F_AX0: u32 = 3;
pub const F_AX1: u32 = 4;
pub const F_AX2: u32 = 5;
pub const F_AX3: u32 = 6;
pub const F_KLO0: u32 = 7;
pub const F_KLO1: u32 = 8;
pub const F_KHI0: u32 = 9;
pub const F_KHI1: u32 = 10;
pub const F_TOUCH: u32 = 11;

/// DOM `KeyboardEvent.code` names, bit index = position in this table.
pub const KEY_NAMES: &[&str] = &[
    "KeyA", "KeyB", "KeyC", "KeyD", "KeyE", "KeyF", "KeyG", "KeyH", "KeyI", "KeyJ",
    "KeyK", "KeyL", "KeyM", "KeyN", "KeyO", "KeyP", "KeyQ", "KeyR", "KeyS", "KeyT",
    "KeyU", "KeyV", "KeyW", "KeyX", "KeyY", "KeyZ",
    "Digit1", "Digit2", "Digit3", "Digit4", "Digit5", "Digit6", "Digit7", "Digit8", "Digit9",
    "Digit0",
    "ArrowLeft", "ArrowRight", "ArrowUp", "ArrowDown",
    "Space", "Enter", "Escape", "Tab", "Backspace",
    "ShiftLeft", "ShiftRight", "ControlLeft", "ControlRight", "AltLeft", "AltRight",
];

pub const GAMEPAD_BUTTON_NAMES: &[&str] = &[
    "a", "b", "x", "y", "lb", "rb", "lt", "rt", "back", "start", "l3", "r3",
    "dpad_up", "dpad_down", "dpad_left", "dpad_right",
];

pub const GAMEPAD_AXIS_NAMES: &[&str] = &["left_x", "left_y", "right_x", "right_y"];

pub const TOUCH_AREA_NAMES: &[&str] = &["left", "right", "up", "down", "a", "b", "start", "select"];

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ActionKind {
    Button,
    Axis,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Mod {
    None,
    Shift,
    Ctrl,
    Alt,
    CtrlShift,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum BindingTarget {
    Keyboard { key: u8, mods: Mod },
    GamepadButton { button: u8 },
    GamepadAxis { axis: u8 },
    Touch { area: u8 },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Binding {
    pub action: usize,
    pub action_name: String,
    pub action_line: u32,
    pub device: String,
    pub target: BindingTarget,
    /// Q24.8 raw scale/value. Button bindings must be 1.0 (256).
    pub value_raw: i32,
    pub line: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Action {
    pub name: String,
    pub kind: ActionKind,
    /// Q24.8 raw deadzone (axis only; 0..=255).
    pub deadzone_raw: i32,
    pub line: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InputMap {
    pub format: String,
    pub version: u32,
    pub name: String,
    pub actions: Vec<Action>,
    pub bindings: Vec<Binding>,
    /// Anti-vacuous gate knob: when true, merge assigns on every matching
    /// binding (last nonzero wins) instead of guarding on `v == 0.0`.
    pub sabotage_last_wins: bool,
}

impl InputMap {
    pub fn action_index(&self, name: &str) -> Option<usize> {
        self.actions.iter().position(|a| a.name == name)
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Sabotage {
    None,
    Deadzone,
    Merge,
}

pub fn parse_sabotage(s: &str) -> Option<Sabotage> {
    match s {
        "deadzone" => Some(Sabotage::Deadzone),
        "merge" => Some(Sabotage::Merge),
        _ => None,
    }
}

/// Break the parsed map on purpose and return the notice the gate asserts.
pub fn apply_sabotage(map: &mut InputMap, mode: Sabotage) -> Option<String> {
    match mode {
        Sabotage::None => None,
        Sabotage::Deadzone => {
            let a = map.actions.iter_mut().find(|a| a.kind == ActionKind::Axis)?;
            let old = q8_text(a.deadzone_raw);
            a.deadzone_raw = 0;
            Some(format!(
                "CORRUPT input: action '{}' deadzone {} -> 0.0 (sabotage landed)",
                a.name, old
            ))
        }
        Sabotage::Merge => {
            map.sabotage_last_wins = true;
            Some("CORRUPT input: merge rule first-nonzero -> last-nonzero (sabotage landed)".to_string())
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct InputError {
    pub code: &'static str,
    pub line: u32,
    pub msg: String,
}

impl InputError {
    fn new(code: &'static str, line: u32, msg: impl Into<String>) -> Self {
        InputError { code, line, msg: msg.into() }
    }
    pub fn render(&self, file: &str) -> String {
        format!("{}:{}: error[{}]: {}", file, self.line, self.code, self.msg)
    }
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

fn parse_string(tok: &str, line: u32, what: &str) -> Result<String, InputError> {
    let t = tok.trim();
    if t.len() < 2 || !t.starts_with('"') || !t.ends_with('"') {
        return Err(InputError::new(
            E_SYNTAX,
            line,
            format!("{} must be a double-quoted string, got '{}'", what, t),
        ));
    }
    let body = &t[1..t.len() - 1];
    let mut out = String::new();
    let mut chars = body.chars();
    while let Some(c) = chars.next() {
        if c == '\\' {
            match chars.next() {
                Some('"') => out.push('"'),
                Some('\\') => out.push('\\'),
                Some('n') => out.push('\n'),
                Some('t') => out.push('\t'),
                _ => {
                    return Err(InputError::new(
                        E_SYNTAX,
                        line,
                        format!("{}: bad escape sequence in string", what),
                    ))
                }
            }
        } else if c == '"' {
            return Err(InputError::new(
                E_SYNTAX,
                line,
                format!("{}: unescaped quote inside string", what),
            ));
        } else {
            out.push(c);
        }
    }
    Ok(out)
}

/// Parse a decimal number with at most 2 fractional digits into Q24.8 raw.
fn parse_q8(tok: &str, line: u32, what: &str, err_code: &'static str) -> Result<i32, InputError> {
    let t = tok.trim().trim_end_matches(|c: char| c.is_ascii_whitespace());
    if t.is_empty() {
        return Err(InputError::new(err_code, line, format!("{} is missing", what)));
    }
    let bytes = t.as_bytes();
    let mut i = 0;
    if bytes[0] == b'-' || bytes[0] == b'+' {
        i = 1;
    }
    if i >= bytes.len() {
        return Err(InputError::new(err_code, line, format!("{}: bad number '{}'", what, t)));
    }
    let mut digits = 0;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
        digits += 1;
    }
    if digits == 0 {
        return Err(InputError::new(err_code, line, format!("{}: bad number '{}'", what, t)));
    }
    let mut frac_digits = 0;
    if i < bytes.len() && bytes[i] == b'.' {
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
            frac_digits += 1;
        }
        if frac_digits == 0 {
            return Err(InputError::new(err_code, line, format!("{}: bad number '{}'", what, t)));
        }
        if frac_digits > 2 {
            return Err(InputError::new(
                E_BAD_NUMBER,
                line,
                format!("{}: '{}' has more than 2 decimal digits (Q24.8 fixed literals use at most 2)", what, t),
            ));
        }
    }
    if i != bytes.len() {
        return Err(InputError::new(err_code, line, format!("{}: bad number '{}'", what, t)));
    }
    let v: f64 = t.parse().map_err(|_| {
        InputError::new(err_code, line, format!("{}: bad number '{}'", what, t))
    })?;
    if !v.is_finite() || v < -8388608.0 || v > 8388607.0 {
        return Err(InputError::new(err_code, line, format!("{}: {} is outside the Q24.8 range", what, v)));
    }
    let raw = (v * 256.0).round() as i32;
    Ok(raw)
}

/// Canonical two-decimal text for a Q24.8 raw value (round-trips through the
/// LILA fixed lexer, which allows at most 2 fractional digits).
pub fn q8_text(raw: i32) -> String {
    let v = raw as f64 / 256.0;
    format!("{:.2}", v)
}

fn is_ident(s: &str) -> bool {
    let mut ch = s.chars();
    match ch.next() {
        Some(c) if c.is_ascii_alphabetic() || c == '_' => {}
        _ => return false,
    }
    ch.all(|c| c.is_ascii_alphanumeric() || c == '_')
}

fn key_index(name: &str) -> Option<u8> {
    KEY_NAMES.iter().position(|k| *k == name).map(|i| i as u8)
}

fn gamepad_button_index(name: &str) -> Option<u8> {
    GAMEPAD_BUTTON_NAMES.iter().position(|k| *k == name).map(|i| i as u8)
}

fn gamepad_axis_index(name: &str) -> Option<u8> {
    GAMEPAD_AXIS_NAMES.iter().position(|k| *k == name).map(|i| i as u8)
}

fn touch_index(name: &str) -> Option<u8> {
    TOUCH_AREA_NAMES.iter().position(|k| *k == name).map(|i| i as u8)
}

#[derive(Clone, Debug)]
struct RawAction {
    name: Option<(String, u32)>,
    kind: Option<(String, u32)>,
    deadzone: Option<(i32, u32)>,
    line: u32,
    seen: Vec<String>,
}

impl RawAction {
    fn new(line: u32) -> Self {
        RawAction { name: None, kind: None, deadzone: None, line, seen: Vec::new() }
    }
    fn check_dup(&mut self, key: &str, line: u32) -> Result<(), InputError> {
        if self.seen.iter().any(|k| k == key) {
            return Err(InputError::new(
                E_BAD_FIELD,
                line,
                format!("duplicate action key '{}'", key),
            ));
        }
        self.seen.push(key.to_string());
        Ok(())
    }
}

#[derive(Clone, Debug)]
struct RawBinding {
    action: Option<(String, u32)>,
    device: Option<(String, u32)>,
    key: Option<(String, u32)>,
    mods: Option<(String, u32)>,
    button: Option<(String, u32)>,
    axis: Option<(String, u32)>,
    area: Option<(String, u32)>,
    value: Option<(i32, u32)>,
    line: u32,
    seen: Vec<String>,
}

impl RawBinding {
    fn new(line: u32) -> Self {
        RawBinding {
            action: None, device: None, key: None, mods: None, button: None,
            axis: None, area: None, value: None, line, seen: Vec::new(),
        }
    }
    fn check_dup(&mut self, key: &str, line: u32) -> Result<(), InputError> {
        if self.seen.iter().any(|k| k == key) {
            return Err(InputError::new(
                E_BAD_FIELD,
                line,
                format!("duplicate binding key '{}'", key),
            ));
        }
        self.seen.push(key.to_string());
        Ok(())
    }
}

pub fn parse_input(text: &str) -> Result<InputMap, InputError> {
    let mut format = "lilainput".to_string();
    let mut version: Option<(u32, u32)> = None;
    let mut map_name: Option<String> = None;
    let mut top_seen: Vec<String> = Vec::new();
    let mut raw_actions: Vec<RawAction> = Vec::new();
    let mut raw_bindings: Vec<RawBinding> = Vec::new();
    let mut cur_action: Option<RawAction> = None;
    let mut cur_binding: Option<RawBinding> = None;

    for (i, rawline) in text.lines().enumerate() {
        let ln = i as u32 + 1;
        let line = strip_comment(rawline);
        let t = line.trim();
        if t.is_empty() {
            continue;
        }
        if t == "[[action]]" {
            if let Some(a) = cur_action.take() { raw_actions.push(a); }
            if let Some(b) = cur_binding.take() { raw_bindings.push(b); }
            cur_action = Some(RawAction::new(ln));
            continue;
        }
        if t == "[[binding]]" {
            if let Some(a) = cur_action.take() { raw_actions.push(a); }
            if let Some(b) = cur_binding.take() { raw_bindings.push(b); }
            cur_binding = Some(RawBinding::new(ln));
            continue;
        }
        if t.starts_with("[[") || t.starts_with('[') {
            return Err(InputError::new(
                E_SYNTAX,
                ln,
                format!("unknown table '{}': allowed tables are [[action]] and [[binding]]", t),
            ));
        }
        let eq = match line.find('=') {
            Some(p) => p,
            None => {
                return Err(InputError::new(
                    E_SYNTAX,
                    ln,
                    format!("expected `key = value`, got '{}'", t),
                ))
            }
        };
        let key = line[..eq].trim();
        let val_txt = line[eq + 1..].trim();
        if !is_ident(key) {
            return Err(InputError::new(E_SYNTAX, ln, format!("bad key '{}'", key)));
        }
        if val_txt.is_empty() {
            return Err(InputError::new(E_SYNTAX, ln, format!("key '{}' has no value", key)));
        }
        if let Some(a) = cur_action.as_mut() {
            a.check_dup(key, ln)?;
            match key {
                "name" => {
                    let v = parse_string(val_txt, ln, "action name")?;
                    if !is_ident(&v) {
                        return Err(InputError::new(
                            E_BAD_FIELD,
                            ln,
                            format!("action name '{}' must be an identifier (letters, digits, underscore)", v),
                        ));
                    }
                    a.name = Some((v, ln));
                }
                "kind" => {
                    let v = parse_string(val_txt, ln, "action kind")?;
                    if v != "button" && v != "axis" {
                        return Err(InputError::new(
                            E_BAD_FIELD,
                            ln,
                            format!("action kind must be \"button\" or \"axis\", got \"{}\"", v),
                        ));
                    }
                    a.kind = Some((v, ln));
                }
                "deadzone" => {
                    let v = parse_q8(val_txt, ln, "deadzone", E_BAD_DEADZONE)?;
                    a.deadzone = Some((v, ln));
                }
                other => {
                    return Err(InputError::new(
                        E_BAD_FIELD,
                        ln,
                        format!("unknown action key '{}' (allowed: name kind deadzone)", other),
                    ))
                }
            }
            continue;
        }
        if let Some(b) = cur_binding.as_mut() {
            b.check_dup(key, ln)?;
            match key {
                "action" => {
                    let v = parse_string(val_txt, ln, "binding action")?;
                    b.action = Some((v, ln));
                }
                "device" => {
                    let v = parse_string(val_txt, ln, "binding device")?;
                    b.device = Some((v, ln));
                }
                "key" => {
                    let v = parse_string(val_txt, ln, "binding key")?;
                    b.key = Some((v, ln));
                }
                "mod" => {
                    let v = parse_string(val_txt, ln, "binding mod")?;
                    b.mods = Some((v, ln));
                }
                "button" => {
                    let v = parse_string(val_txt, ln, "binding button")?;
                    b.button = Some((v, ln));
                }
                "axis" => {
                    let v = parse_string(val_txt, ln, "binding axis")?;
                    b.axis = Some((v, ln));
                }
                "area" => {
                    let v = parse_string(val_txt, ln, "binding area")?;
                    b.area = Some((v, ln));
                }
                "value" => {
                    let v = parse_q8(val_txt, ln, "binding value", E_BAD_NUMBER)?;
                    b.value = Some((v, ln));
                }
                other => {
                    return Err(InputError::new(
                        E_BAD_FIELD,
                        ln,
                        format!("unknown binding key '{}' (allowed: action device key mod button axis area value)", other),
                    ))
                }
            }
            continue;
        }
        // top-level keys
        if top_seen.iter().any(|k| k == key) {
            return Err(InputError::new(
                E_BAD_FIELD,
                ln,
                format!("duplicate top-level key '{}'", key),
            ));
        }
        top_seen.push(key.to_string());
        match key {
            "format" => {
                let v = parse_string(val_txt, ln, "format")?;
                if v != "lilainput" {
                    return Err(InputError::new(
                        E_BAD_FIELD,
                        ln,
                        format!("format must be \"lilainput\", got \"{}\"", v),
                    ));
                }
                format = v;
            }
            "version" => {
                let t2 = val_txt.trim();
                let n: u32 = match t2.parse() {
                    Ok(v) => v,
                    Err(_) => {
                        return Err(InputError::new(
                            E_BAD_VERSION,
                            ln,
                            "version must be the integer 1",
                        ))
                    }
                };
                version = Some((n, ln));
            }
            "name" => {
                let v = parse_string(val_txt, ln, "map name")?;
                if v.trim().is_empty() {
                    return Err(InputError::new(E_BAD_FIELD, ln, "map name must not be empty"));
                }
                map_name = Some(v);
            }
            other => {
                return Err(InputError::new(
                    E_BAD_FIELD,
                    ln,
                    format!("unknown top-level key '{}' (allowed: format version name)", other),
                ))
            }
        }
    }
    if let Some(a) = cur_action.take() { raw_actions.push(a); }
    if let Some(b) = cur_binding.take() { raw_bindings.push(b); }

    let (ver, _ver_line) = match version {
        Some(v) => v,
        None => {
            return Err(InputError::new(
                E_MISSING_VERSION,
                1,
                "missing required `version = 1` (version the schema from day one)",
            ))
        }
    };
    if ver != 1 {
        let ln = version.unwrap().1;
        return Err(InputError::new(
            E_BAD_VERSION,
            ln,
            format!("unsupported input map version {} (this lilac reads version 1)", ver),
        ));
    }
    if raw_actions.is_empty() {
        return Err(InputError::new(
            E_MISSING_FIELD,
            1,
            "input map has no [[action]] entries",
        ));
    }
    if raw_actions.len() > MAX_ACTIONS {
        let ln = raw_actions[MAX_ACTIONS].line;
        return Err(InputError::new(
            E_BAD_FIELD,
            ln,
            format!("too many actions ({}; max {})", raw_actions.len(), MAX_ACTIONS),
        ));
    }

    let mut actions: Vec<Action> = Vec::with_capacity(raw_actions.len());
    let mut names: HashMap<String, usize> = HashMap::new();
    for (idx, ra) in raw_actions.iter().enumerate() {
        let (name, name_line) = match &ra.name {
            Some(v) => v.clone(),
            None => {
                return Err(InputError::new(
                    E_MISSING_FIELD,
                    ra.line,
                    "action is missing `name = \"...\"`",
                ))
            }
        };
        if let Some(prev) = names.get(&name) {
            return Err(InputError::new(
                E_DUP_ACTION,
                name_line,
                format!("duplicate action name '{}' (first at action {})", name, prev + 1),
            ));
        }
        names.insert(name.clone(), idx);
        let (kind_s, kind_line) = match &ra.kind {
            Some(v) => v.clone(),
            None => {
                return Err(InputError::new(
                    E_MISSING_FIELD,
                    ra.line,
                    format!("action '{}' is missing `kind = \"button\"` or `\"axis\"`", name),
                ))
            }
        };
        let kind = if kind_s == "button" {
            if let Some((_, ln)) = ra.deadzone {
                return Err(InputError::new(
                    E_BAD_DEADZONE,
                    ln,
                    format!("button action '{}' must not declare a deadzone", name),
                ));
            }
            ActionKind::Button
        } else {
            ActionKind::Axis
        };
        let deadzone_raw = match ra.deadzone {
            Some((v, ln)) => {
                if v < 0 || v >= 256 {
                    return Err(InputError::new(
                        E_BAD_DEADZONE,
                        ln,
                        format!("action '{}': deadzone {} is outside [0.0, 1.0)", name, q8_text(v)),
                    ));
                }
                v
            }
            None => 0,
        };
        actions.push(Action { name, kind, deadzone_raw, line: kind_line });
    }

    let mut bindings: Vec<Binding> = Vec::with_capacity(raw_bindings.len());
    for rb in &raw_bindings {
        let (aname, aline) = match &rb.action {
            Some(v) => v.clone(),
            None => {
                return Err(InputError::new(
                    E_MISSING_FIELD,
                    rb.line,
                    "binding is missing `action = \"...\"`",
                ))
            }
        };
        let action = match names.get(&aname) {
            Some(i) => *i,
            None => {
                return Err(InputError::new(
                    E_UNKNOWN_ACTION,
                    aline,
                    format!("binding references unknown action '{}'", aname),
                ))
            }
        };
        let (device, dline) = match &rb.device {
            Some(v) => v.clone(),
            None => {
                return Err(InputError::new(
                    E_MISSING_FIELD,
                    rb.line,
                    "binding is missing `device = \"keyboard\"|\"gamepad\"|\"touch\"`",
                ))
            }
        };
        let value_raw = rb.value.map(|(v, _)| v).unwrap_or(256);
        let act = &actions[action];
        if value_raw == 0 {
            return Err(InputError::new(
                E_BAD_BINDING,
                rb.line,
                "binding value must not be 0.0",
            ));
        }
        if value_raw < -1024 || value_raw > 1024 {
            return Err(InputError::new(
                E_BAD_NUMBER,
                rb.value.map(|(_, l)| l).unwrap_or(rb.line),
                "binding value must be in [-4.0, 4.0]",
            ));
        }
        if act.kind == ActionKind::Button && value_raw != 256 {
            return Err(InputError::new(
                E_BAD_BINDING,
                rb.value.map(|(_, l)| l).unwrap_or(rb.line),
                format!("button action '{}' binding value must be 1.0", act.name),
            ));
        }
        let target = match device.as_str() {
            "keyboard" => {
                if rb.button.is_some() || rb.axis.is_some() || rb.area.is_some() {
                    return Err(InputError::new(
                        E_BAD_BINDING,
                        rb.line,
                        "keyboard binding uses `key` (and optional `mod`), not button/axis/area",
                    ));
                }
                let (key_s, kline) = match &rb.key {
                    Some(v) => v.clone(),
                    None => {
                        return Err(InputError::new(
                            E_MISSING_FIELD,
                            rb.line,
                            "keyboard binding is missing `key = \"...\"`",
                        ))
                    }
                };
                let key = match key_index(&key_s) {
                    Some(k) => k,
                    None => {
                        return Err(InputError::new(
                            E_UNKNOWN_KEY,
                            kline,
                            format!("unknown keyboard key '{}' (see docs/INPUT_ACTIONS.md for the key table)", key_s),
                        ))
                    }
                };
                let mods = match rb.mods.as_ref().map(|(s, l)| (s.as_str(), *l)) {
                    None | Some(("none", _)) => Mod::None,
                    Some(("shift", _)) => Mod::Shift,
                    Some(("ctrl", _)) => Mod::Ctrl,
                    Some(("alt", _)) => Mod::Alt,
                    Some(("ctrl+shift", _)) => Mod::CtrlShift,
                    Some((other, ln)) => {
                        return Err(InputError::new(
                            E_BAD_BINDING,
                            ln,
                            format!("unknown modifier '{}' (want \"none\", \"shift\", \"ctrl\", \"alt\" or \"ctrl+shift\")", other),
                        ))
                    }
                };
                BindingTarget::Keyboard { key, mods }
            }
            "gamepad" => {
                if rb.key.is_some() || rb.mods.is_some() || rb.area.is_some() {
                    return Err(InputError::new(
                        E_BAD_BINDING,
                        rb.line,
                        "gamepad binding uses `button` or `axis`, not key/mod/area",
                    ));
                }
                match (&rb.button, &rb.axis) {
                    (Some((bs, bl)), None) => {
                        let b = match gamepad_button_index(bs) {
                            Some(v) => v,
                            None => {
                                return Err(InputError::new(
                                    E_UNKNOWN_GAMEPAD,
                                    *bl,
                                    format!("unknown gamepad button '{}'", bs),
                                ))
                            }
                        };
                        BindingTarget::GamepadButton { button: b }
                    }
                    (None, Some((ax, al))) => {
                        let a = match gamepad_axis_index(ax) {
                            Some(v) => v,
                            None => {
                                return Err(InputError::new(
                                    E_UNKNOWN_GAMEPAD,
                                    *al,
                                    format!("unknown gamepad axis '{}'", ax),
                                ))
                            }
                        };
                        BindingTarget::GamepadAxis { axis: a }
                    }
                    (Some(_), Some(_)) => {
                        return Err(InputError::new(
                            E_BAD_BINDING,
                            rb.line,
                            "gamepad binding must name exactly one of `button` or `axis`",
                        ))
                    }
                    (None, None) => {
                        return Err(InputError::new(
                            E_MISSING_FIELD,
                            rb.line,
                            "gamepad binding is missing `button = \"...\"` or `axis = \"...\"`",
                        ))
                    }
                }
            }
            "touch" => {
                if rb.key.is_some() || rb.mods.is_some() || rb.button.is_some() || rb.axis.is_some() {
                    return Err(InputError::new(
                        E_BAD_BINDING,
                        rb.line,
                        "touch binding uses `area`, not key/mod/button/axis",
                    ));
                }
                let (area_s, aline2) = match &rb.area {
                    Some(v) => v.clone(),
                    None => {
                        return Err(InputError::new(
                            E_MISSING_FIELD,
                            rb.line,
                            "touch binding is missing `area = \"...\"`",
                        ))
                    }
                };
                let area = match touch_index(&area_s) {
                    Some(a) => a,
                    None => {
                        return Err(InputError::new(
                            E_UNKNOWN_TOUCH,
                            aline2,
                            format!("unknown touch area '{}'", area_s),
                        ))
                    }
                };
                BindingTarget::Touch { area }
            }
            other => {
                return Err(InputError::new(
                    E_UNKNOWN_DEVICE,
                    dline,
                    format!("unknown device '{}' (want \"keyboard\", \"gamepad\" or \"touch\")", other),
                ))
            }
        };
        bindings.push(Binding {
            action,
            action_name: aname,
            action_line: aline,
            device,
            target,
            value_raw,
            line: rb.line,
        });
    }

    Ok(InputMap {
        format,
        version: ver,
        name: map_name.unwrap_or_else(|| "input".to_string()),
        actions,
        bindings,
        sabotage_last_wins: false,
    })
}

pub fn load_input_file(path: &str) -> Result<InputMap, InputError> {
    let text = std::fs::read_to_string(path).map_err(|e| {
        InputError::new(E_SYNTAX, 0, format!("cannot read '{}': {}", path, e))
    })?;
    parse_input(&text)
}

fn quote(s: &str) -> String {
    let mut out = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            _ => out.push(c),
        }
    }
    out.push('"');
    out
}

fn mod_name(m: Mod) -> &'static str {
    match m {
        Mod::None => "none",
        Mod::Shift => "shift",
        Mod::Ctrl => "ctrl",
        Mod::Alt => "alt",
        Mod::CtrlShift => "ctrl+shift",
    }
}

/// Canonical human-readable dump of a parsed map (compile-time view only).
pub fn dump_input(map: &InputMap) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "lilainput v{} name={} actions={} bindings={}\n",
        map.version,
        map.name,
        map.actions.len(),
        map.bindings.len()
    ));
    for a in &map.actions {
        match a.kind {
            ActionKind::Button => out.push_str(&format!("action {} kind=button\n", a.name)),
            ActionKind::Axis => out.push_str(&format!(
                "action {} kind=axis deadzone={}\n",
                a.name,
                q8_text(a.deadzone_raw)
            )),
        }
    }
    for b in &map.bindings {
        let target = match &b.target {
            BindingTarget::Keyboard { key, mods } => {
                format!("key={} mod={}", KEY_NAMES[*key as usize], mod_name(*mods))
            }
            BindingTarget::GamepadButton { button } => {
                format!("button={}", GAMEPAD_BUTTON_NAMES[*button as usize])
            }
            BindingTarget::GamepadAxis { axis } => {
                format!("axis={}", GAMEPAD_AXIS_NAMES[*axis as usize])
            }
            BindingTarget::Touch { area } => format!("area={}", TOUCH_AREA_NAMES[*area as usize]),
        };
        out.push_str(&format!(
            "  binding {} device={} {} value={}\n",
            b.action_name,
            b.device,
            target,
            q8_text(b.value_raw)
        ));
    }
    out
}

fn key_mask_expr(bit: u8) -> String {
    if bit < 16 {
        format!("klo0 & {}", 1u32 << bit)
    } else if bit < 32 {
        format!("klo1 & {}", 1u32 << (bit - 16))
    } else if bit < 48 {
        format!("khi0 & {}", 1u32 << (bit - 32))
    } else {
        format!("khi1 & {}", 1u32 << (bit - 48))
    }
}

fn mod_cond(m: Mod) -> Option<String> {
    match m {
        Mod::None => None,
        Mod::Shift => Some("(((khi0 & 8192) != 0) || ((khi0 & 16384) != 0))".to_string()),
        Mod::Ctrl => Some("(((khi0 & 32768) != 0) || ((khi1 & 1) != 0))".to_string()),
        Mod::Alt => Some("(((khi1 & 2) != 0) || ((khi1 & 4) != 0))".to_string()),
        Mod::CtrlShift => Some("((((khi0 & 8192) != 0) || ((khi0 & 16384) != 0)) && (((khi0 & 32768) != 0) || ((khi1 & 1) != 0)))".to_string()),
    }
}

/// Lower the fixed map into plain LILA: a hidden raw-device pool (four rows,
/// 12 fields each; magic pair, button mask, four fixed axes, keyboard/touch
/// 16-bit chunks), hidden per-action state arrays, per-action helpers,
/// a poll function, and the auto-run init/update entry points.
pub fn lower_snippet(map: &InputMap) -> String {
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from the named .lainput — do not edit.\n");
    out.push_str("pool __InputRaw (4) {\n");
    out.push_str(&format!("  magic_hi: u16 = {}\n", RAW_MAGIC_HI));
    out.push_str(&format!("  magic_lo: u16 = {}\n", RAW_MAGIC_LO));
    out.push_str("  btn: u16 = 0\n");
    out.push_str("  ax0: fixed = 0.0\n");
    out.push_str("  ax1: fixed = 0.0\n");
    out.push_str("  ax2: fixed = 0.0\n");
    out.push_str("  ax3: fixed = 0.0\n");
    out.push_str("  klo0: u16 = 0\n");
    out.push_str("  klo1: u16 = 0\n");
    out.push_str("  khi0: u16 = 0\n");
    out.push_str("  khi1: u16 = 0\n");
    out.push_str("  touch: u16 = 0\n");
    out.push_str("}\n");
    out.push_str("global {\n");
    out.push_str(&format!("  arr fixed[{}] __in_val;\n", MAX_ACTIONS));
    out.push_str(&format!("  arr u16[{}] __in_down;\n", MAX_ACTIONS));
    out.push_str(&format!("  arr u16[{}] __in_prev;\n", MAX_ACTIONS));
    out.push_str(&format!("  arr u16[{}] __in_jp;\n", MAX_ACTIONS));
    out.push_str(&format!("  arr u16[{}] __in_jr;\n", MAX_ACTIONS));
    out.push_str("}\n");

    let last_wins = map.sabotage_last_wins;
    for (ai, act) in map.actions.iter().enumerate() {
        out.push_str(&format!("fn __input_action_{}() {{\n", ai));
        out.push_str("  let v = 0.0;\n");
        out.push_str("  let klo0 = 0;\n  let klo1 = 0;\n  let khi0 = 0;\n  let khi1 = 0;\n");
        out.push_str("  let tou = 0;\n  let row = 0;\n");
        out.push_str("  for (r: __InputRaw) {\n");
        out.push_str("    if (row == 0) {\n");
        out.push_str("      klo0 = r.klo0;\n      klo1 = r.klo1;\n");
        out.push_str("      khi0 = r.khi0;\n      khi1 = r.khi1;\n      tou = r.touch;\n");
        out.push_str("    }\n    row += 1;\n  }\n");

        // keyboard bindings, file order
        for b in map.bindings.iter().filter(|b| b.action == ai) {
            if let BindingTarget::Keyboard { key, mods } = &b.target {
                let mut cond = format!("(({}) != 0)", key_mask_expr(*key));
                if let Some(mc) = mod_cond(*mods) {
                    cond = format!("{} && {}", cond, mc);
                }
                let assign = format!("v = {};", q8_text(b.value_raw));
                if last_wins {
                    out.push_str(&format!("  if ({}) {{ {} }}\n", cond, assign));
                } else {
                    out.push_str(&format!(
                        "  if (v == 0.0) {{ if ({}) {{ {} }} }}\n",
                        cond, assign
                    ));
                }
            }
        }

        // gamepad bindings: controllers 0..3 in order
        out.push_str("  row = 0;\n  for (r: __InputRaw) {\n");
        for b in map.bindings.iter().filter(|b| b.action == ai) {
            match &b.target {
                BindingTarget::GamepadButton { button } => {
                    let cond = format!("((r.btn & {}) != 0)", 1u32 << button);
                    let assign = format!("v = {};", q8_text(b.value_raw));
                    if last_wins {
                        out.push_str(&format!("    if ({}) {{ {} }}\n", cond, assign));
                    } else {
                        out.push_str(&format!(
                            "    if (v == 0.0) {{ if ({}) {{ {} }} }}\n",
                            cond, assign
                        ));
                    }
                }
                BindingTarget::GamepadAxis { axis } => {
                    let cond = format!("(r.ax{} != 0.0)", axis);
                    let assign = format!("v = r.ax{} * {};", axis, q8_text(b.value_raw));
                    if last_wins {
                        out.push_str(&format!("    if ({}) {{ {} }}\n", cond, assign));
                    } else {
                        out.push_str(&format!(
                            "    if (v == 0.0) {{ if ({}) {{ {} }} }}\n",
                            cond, assign
                        ));
                    }
                }
                _ => {}
            }
        }
        out.push_str("    row += 1;\n  }\n");

        // touch bindings
        for b in map.bindings.iter().filter(|b| b.action == ai) {
            if let BindingTarget::Touch { area } = &b.target {
                let cond = format!("((tou & {}) != 0)", 1u32 << area);
                let assign = format!("v = {};", q8_text(b.value_raw));
                if last_wins {
                    out.push_str(&format!("  if ({}) {{ {} }}\n", cond, assign));
                } else {
                    out.push_str(&format!(
                        "  if (v == 0.0) {{ if ({}) {{ {} }} }}\n",
                        cond, assign
                    ));
                }
            }
        }

        if act.kind == ActionKind::Axis && act.deadzone_raw > 0 {
            let dz = q8_text(act.deadzone_raw);
            out.push_str(&format!(
                "  if (v <= {} && v >= -{}) {{ v = 0.0; }}\n",
                dz, dz
            ));
        }
        out.push_str(&format!("  __in_prev[{}] = __in_down[{}];\n", ai, ai));
        out.push_str(&format!("  __in_val[{}] = v;\n", ai));
        out.push_str("  if (v != 0.0) {\n");
        out.push_str(&format!("    __in_down[{}] = 1;\n", ai));
        out.push_str(&format!(
            "    if (__in_prev[{}] == 0) {{ __in_jp[{}] = 1; }} else {{ __in_jp[{}] = 0; }}\n",
            ai, ai, ai
        ));
        out.push_str(&format!("    __in_jr[{}] = 0;\n", ai));
        out.push_str("  } else {\n");
        out.push_str(&format!("    __in_down[{}] = 0;\n", ai));
        out.push_str(&format!("    __in_jp[{}] = 0;\n", ai));
        out.push_str(&format!(
            "    if (__in_prev[{}] != 0) {{ __in_jr[{}] = 1; }} else {{ __in_jr[{}] = 0; }}\n",
            ai, ai, ai
        ));
        out.push_str("  }\n");
        out.push_str("}\n");
    }

    out.push_str("fn __input_map_poll() {\n");
    for ai in 0..map.actions.len() {
        out.push_str(&format!("  call __input_action_{}();\n", ai));
    }
    out.push_str("}\n");
    out.push_str("fn __input_map_update() {\n  call __input_map_poll();\n}\n");
    out.push_str("fn __input_map_init() {\n");
    for _ in 0..MAX_CONTROLLERS {
        out.push_str("  push __InputRaw;\n");
    }
    for ai in 0..map.actions.len() {
        out.push_str(&format!("  __in_val[{}] = 0.0;\n", ai));
        out.push_str(&format!("  __in_down[{}] = 0;\n", ai));
        out.push_str(&format!("  __in_prev[{}] = 0;\n", ai));
        out.push_str(&format!("  __in_jp[{}] = 0;\n", ai));
        out.push_str(&format!("  __in_jr[{}] = 0;\n", ai));
    }
    out.push_str("}\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = r#"
format = "lilainput"
version = 1
name = "sample"

[[action]]
name = "move_x"
kind = "axis"
deadzone = 0.25

[[action]]
name = "jump"
kind = "button"

[[binding]]
action = "move_x"
device = "keyboard"
key = "KeyA"
value = -1.0

[[binding]]
action = "move_x"
device = "gamepad"
axis = "left_x"

[[binding]]
action = "jump"
device = "gamepad"
button = "a"
"#;

    #[test]
    fn sample_parses_and_dumps() {
        let m = parse_input(SAMPLE).unwrap();
        assert_eq!(m.version, 1);
        assert_eq!(m.actions.len(), 2);
        assert_eq!(m.actions[0].deadzone_raw, 64);
        assert_eq!(m.bindings.len(), 3);
        let d = dump_input(&m);
        assert!(d.contains("action move_x kind=axis deadzone=0.25"));
        assert!(d.contains("binding jump device=gamepad button=a value=1.00"));
    }

    #[test]
    fn named_errors_fire_with_lines() {
        let cases: Vec<(&str, &str, u32)> = vec![
            ("version = 1\n[[action]]\nname = \"a\"\n", E_MISSING_FIELD, 2),
            ("[[action]]\nname = \"a\"\nkind = \"button\"\n", E_MISSING_VERSION, 1),
            ("version = 2\n[[action]]\nname = \"a\"\nkind = \"button\"\n", E_BAD_VERSION, 1),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"button\"\n[[action]]\nname = \"a\"\nkind = \"button\"\n", E_DUP_ACTION, 6),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"axis\"\ndeadzone = 1.0\n", E_BAD_DEADZONE, 5),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"button\"\ndeadzone = 0.25\n", E_BAD_DEADZONE, 5),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"button\"\n[[binding]]\naction = \"b\"\ndevice = \"keyboard\"\nkey = \"KeyA\"\n", E_UNKNOWN_ACTION, 6),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"button\"\n[[binding]]\naction = \"a\"\ndevice = \"mouse\"\nkey = \"KeyA\"\n", E_UNKNOWN_DEVICE, 7),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"button\"\n[[binding]]\naction = \"a\"\ndevice = \"keyboard\"\nkey = \"KeyNope\"\n", E_UNKNOWN_KEY, 8),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"button\"\n[[binding]]\naction = \"a\"\ndevice = \"gamepad\"\nbutton = \"nope\"\n", E_UNKNOWN_GAMEPAD, 8),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"button\"\n[[binding]]\naction = \"a\"\ndevice = \"touch\"\narea = \"nope\"\n", E_UNKNOWN_TOUCH, 8),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"button\"\n[[binding]]\naction = \"a\"\ndevice = \"keyboard\"\nkey = \"KeyA\"\nvalue = -1.0\n", E_BAD_BINDING, 9),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"axis\"\ndeadzone = 0.123\n", E_BAD_NUMBER, 5),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"button\"\nbogus = 1\n", E_BAD_FIELD, 5),
            ("version = 1\n[[action]]\nname = \"a\"\nkind = \"button\"\n[[binding]]\naction = \"a\"\n", E_MISSING_FIELD, 5),
            ("version = 1\nnot a line\n", E_SYNTAX, 2),
        ];
        for (src, code, line) in cases {
            let e = parse_input(src).unwrap_err();
            assert_eq!(e.code, code, "src={:?} err={:?}", src, e);
            assert_eq!(e.line, line, "src={:?} err={:?}", src, e);
        }
    }

    #[test]
    fn deadzone_and_sabotage() {
        let mut m = parse_input(SAMPLE).unwrap();
        let notice = apply_sabotage(&mut m, Sabotage::Deadzone).unwrap();
        assert!(notice.contains("CORRUPT input: action 'move_x' deadzone 0.25 -> 0.0"));
        assert_eq!(m.actions[0].deadzone_raw, 0);
        let mut m2 = parse_input(SAMPLE).unwrap();
        let notice2 = apply_sabotage(&mut m2, Sabotage::Merge).unwrap();
        assert!(notice2.contains("merge rule first-nonzero -> last-nonzero"));
        assert!(!lower_snippet(&m2).contains("if (v == 0.0)"));
    }

    #[test]
    fn lowered_code_is_deterministic_and_has_merge_and_deadzone() {
        let m = parse_input(SAMPLE).unwrap();
        let a = lower_snippet(&m);
        let b = lower_snippet(&m);
        assert_eq!(a, b);
        assert!(a.contains("pool __InputRaw (4)"));
        assert!(a.contains("if (v <= 0.25 && v >= -0.25) { v = 0.0; }"));
        assert!(a.contains("if (v == 0.0) { if (((klo0 & 1) != 0)) { v = -1.00; } }"));
        assert!(a.contains("fn __input_map_init()"));
        assert!(a.contains("fn __input_map_update()"));
    }
}
