//! Slice 6a: `.lilafsm` — finite-state-machine graph format, compile-time
//! validation and lowering into ordinary LILA.
//!
//! The text file is DEV-TIME ONLY: `lilac` parses and validates it (named
//! `E_FSM_*` errors with `file:line`, the `.lilascene` / `.lainput` style),
//! then lowers the graph into a hidden trigger-index array, a small
//! `FsmState` entity and two plain LILA functions (`__fsm_init` and
//! `__fsm_update`). The runtime never reads the text and never parses it; a
//! game with no `fsm_file` takes the old path byte-for-byte.
//!
//! FORMAT: a strict TOML subset — top-level `format`, `version`, `name`,
//! `initial`; repeated `[[state]]` tables (`name`, `clip`, `loop`, `speed`);
//! repeated `[[transition]]` tables (`name`, `from`, `to`, `trigger`,
//! optional `conditions = ["action op number", ...]`). Unknown keys, duplicate
//! keys, bad numbers, duplicate names and dangling state references are
//! errors, never ignored. Numbers use at most 2 decimal digits so they
//! round-trip exactly through LILA's Q24.8 fixed literals.
//!
//! RUNTIME SEMANTICS (documented in docs/FSM_GRAPH.md): one tick advances the
//! clip time of every `FsmState` by its state speed, wrapping at 4.0 (or
//! clamping at 4.0 for a non-looping state), then evaluates transitions in
//! file order; the first transition whose trigger action was just pressed and
//! whose optional conditions all hold changes the state, resets clip time to
//! 0.0 and copies the target state's speed/loop flag. All of this is plain
//! LILA, compiled through LILA-SSA into hashed `c.mem`, so a recorded input
//! replay reproduces the same state and clip time on every runtime.

use std::collections::HashMap;

use crate::input_format::InputMap;

pub const E_SYNTAX: &str = "E_FSM_SYNTAX";
pub const E_MISSING_FORMAT: &str = "E_FSM_MISSING_FORMAT";
pub const E_BAD_FORMAT: &str = "E_FSM_BAD_FORMAT";
pub const E_MISSING_VERSION: &str = "E_FSM_MISSING_VERSION";
pub const E_BAD_VERSION: &str = "E_FSM_BAD_VERSION";
pub const E_BAD_FIELD: &str = "E_FSM_BAD_FIELD";
pub const E_MISSING_FIELD: &str = "E_FSM_MISSING_FIELD";
pub const E_BAD_NUMBER: &str = "E_FSM_BAD_NUMBER";
pub const E_BAD_BOOL: &str = "E_FSM_BAD_BOOL";
pub const E_BAD_NAME: &str = "E_FSM_BAD_NAME";
pub const E_BAD_SPEED: &str = "E_FSM_BAD_SPEED";
pub const E_BAD_CLIP: &str = "E_FSM_BAD_CLIP";
pub const E_BAD_TRIGGER: &str = "E_FSM_BAD_TRIGGER";
pub const E_BAD_CONDITION: &str = "E_FSM_BAD_CONDITION";
pub const E_DUP_STATE: &str = "E_FSM_DUP_STATE";
pub const E_DUP_TRANSITION: &str = "E_FSM_DUP_TRANSITION";
pub const E_UNKNOWN_FROM: &str = "E_FSM_UNKNOWN_FROM";
pub const E_UNKNOWN_TO: &str = "E_FSM_UNKNOWN_TO";
pub const E_UNKNOWN_INITIAL: &str = "E_FSM_UNKNOWN_INITIAL";
pub const E_SELF_TRANSITION: &str = "E_FSM_SELF_TRANSITION";
pub const E_UNKNOWN_ACTION: &str = "E_FSM_UNKNOWN_ACTION";
pub const E_NO_STATES: &str = "E_FSM_NO_STATES";
pub const E_NO_INPUT_MAP: &str = "E_FSM_NO_INPUT_MAP";
pub const E_DUP_FILE: &str = "E_FSM_DUP_FILE";
pub const E_STATE_LIMIT: &str = "E_FSM_STATE_LIMIT";
pub const E_TRANSITION_LIMIT: &str = "E_FSM_TRANSITION_LIMIT";
pub const E_CONDITION_LIMIT: &str = "E_FSM_CONDITION_LIMIT";

/// Every named error code this module (and the `fsm_file` directive) can emit.
pub const ERROR_CODES: &[&str] = &[
    E_SYNTAX,
    E_MISSING_FORMAT,
    E_BAD_FORMAT,
    E_MISSING_VERSION,
    E_BAD_VERSION,
    E_BAD_FIELD,
    E_MISSING_FIELD,
    E_BAD_NUMBER,
    E_BAD_BOOL,
    E_BAD_NAME,
    E_BAD_SPEED,
    E_BAD_CLIP,
    E_BAD_TRIGGER,
    E_BAD_CONDITION,
    E_DUP_STATE,
    E_DUP_TRANSITION,
    E_UNKNOWN_FROM,
    E_UNKNOWN_TO,
    E_UNKNOWN_INITIAL,
    E_SELF_TRANSITION,
    E_UNKNOWN_ACTION,
    E_NO_STATES,
    E_NO_INPUT_MAP,
    E_DUP_FILE,
    E_STATE_LIMIT,
    E_TRANSITION_LIMIT,
    E_CONDITION_LIMIT,
];

pub const MAX_STATES: usize = 16;
pub const MAX_TRANSITIONS: usize = 16;
pub const MAX_CONDITIONS: usize = 4;
/// Clip loop point in Q24.8 (4.0 time units; speed is in clip units per tick).
pub const CLIP_LEN_RAW: i32 = 4 * 256;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CondOp {
    Gt,
    Lt,
    Ge,
    Le,
    Eq,
    Ne,
}

impl CondOp {
    pub fn text(self) -> &'static str {
        match self {
            CondOp::Gt => ">",
            CondOp::Lt => "<",
            CondOp::Ge => ">=",
            CondOp::Le => "<=",
            CondOp::Eq => "==",
            CondOp::Ne => "!=",
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Condition {
    pub action: String,
    pub op: CondOp,
    pub value_raw: i32,
    pub line: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StateDef {
    pub name: String,
    pub clip: String,
    pub looping: bool,
    pub speed_raw: i32,
    pub line: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TransitionDef {
    pub name: String,
    pub from: String,
    pub to: String,
    pub trigger: String,
    pub conds: Vec<Condition>,
    pub line: u32,
    pub trigger_line: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Fsm {
    pub format: String,
    pub version: u32,
    pub name: String,
    pub initial: String,
    pub states: Vec<StateDef>,
    pub transitions: Vec<TransitionDef>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FsmError {
    pub code: &'static str,
    pub line: u32,
    pub msg: String,
}

impl FsmError {
    fn new(code: &'static str, line: u32, msg: impl Into<String>) -> Self {
        FsmError { code, line, msg: msg.into() }
    }
    pub fn render(&self, file: &str) -> String {
        format!("{}:{}: error[{}]: {}", file, self.line, self.code, self.msg)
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

/// Strip a TOML comment, respecting double-quoted strings.
fn strip_comment(line: &str) -> String {
    let mut out = String::new();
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

fn parse_string(tok: &str, line: u32, what: &str) -> Result<String, FsmError> {
    let t = tok.trim();
    if t.len() < 2 || !t.starts_with('"') || !t.ends_with('"') {
        return Err(FsmError::new(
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
                    return Err(FsmError::new(
                        E_SYNTAX,
                        line,
                        format!("{}: bad escape sequence in string", what),
                    ))
                }
            }
        } else if c == '"' {
            return Err(FsmError::new(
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

fn parse_q8(tok: &str, line: u32, what: &str, err_code: &'static str) -> Result<i32, FsmError> {
    let t = tok.trim();
    if t.is_empty() {
        return Err(FsmError::new(err_code, line, format!("{} is missing", what)));
    }
    let bytes = t.as_bytes();
    let mut i = 0;
    if bytes[0] == b'-' || bytes[0] == b'+' {
        i = 1;
    }
    if i >= bytes.len() {
        return Err(FsmError::new(err_code, line, format!("{}: bad number '{}'", what, t)));
    }
    let mut digits = 0;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
        digits += 1;
    }
    if digits == 0 {
        return Err(FsmError::new(err_code, line, format!("{}: bad number '{}'", what, t)));
    }
    let mut frac_digits = 0;
    if i < bytes.len() && bytes[i] == b'.' {
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
            frac_digits += 1;
        }
        if frac_digits == 0 {
            return Err(FsmError::new(err_code, line, format!("{}: bad number '{}'", what, t)));
        }
        if frac_digits > 2 {
            return Err(FsmError::new(
                E_BAD_NUMBER,
                line,
                format!("{}: '{}' has more than 2 decimal digits (Q24.8 fixed literals use at most 2)", what, t),
            ));
        }
    }
    if i != bytes.len() {
        return Err(FsmError::new(err_code, line, format!("{}: bad number '{}'", what, t)));
    }
    let v: f64 = t.parse().map_err(|_| {
        FsmError::new(err_code, line, format!("{}: bad number '{}'", what, t))
    })?;
    if !v.is_finite() || v < -8388608.0 || v > 8388607.0 {
        return Err(FsmError::new(err_code, line, format!("{}: {} is outside the Q24.8 range", what, v)));
    }
    Ok((v * 256.0).round() as i32)
}

fn parse_bool(tok: &str, line: u32, what: &str) -> Result<bool, FsmError> {
    match tok.trim() {
        "true" => Ok(true),
        "false" => Ok(false),
        other => Err(FsmError::new(
            E_BAD_BOOL,
            line,
            format!("{} must be true or false, got '{}'", what, other),
        )),
    }
}

fn split_key_value(t: &str, line: u32) -> Result<(&str, &str), FsmError> {
    let eq = t.find('=').ok_or_else(|| {
        FsmError::new(E_SYNTAX, line, format!("expected `key = value`, got '{}'", t))
    })?;
    let key = t[..eq].trim();
    let val = t[eq + 1..].trim();
    if key.is_empty() || val.is_empty() {
        return Err(FsmError::new(E_SYNTAX, line, format!("expected `key = value`, got '{}'", t)));
    }
    if !key.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
        return Err(FsmError::new(
            E_SYNTAX,
            line,
            format!("bad key '{}' (keys are identifier-like)", key),
        ));
    }
    Ok((key, val))
}

/// Parse an inline TOML array of double-quoted strings: `["a", "b"]`.
fn parse_string_array(tok: &str, line: u32, what: &str) -> Result<Vec<String>, FsmError> {
    let t = tok.trim();
    if !t.starts_with('[') || !t.ends_with(']') {
        return Err(FsmError::new(
            E_SYNTAX,
            line,
            format!("{} must be an inline string array like [\"...\"], got '{}'", what, t),
        ));
    }
    let inner = t[1..t.len() - 1].trim();
    if inner.is_empty() {
        return Ok(Vec::new());
    }
    let mut items = Vec::new();
    let mut cur = String::new();
    let mut in_q = false;
    let mut esc = false;
    let mut parts: Vec<String> = Vec::new();
    for ch in inner.chars() {
        if in_q {
            cur.push(ch);
            if esc {
                esc = false;
            } else if ch == '\\' {
                esc = true;
            } else if ch == '"' {
                in_q = false;
                parts.push(std::mem::take(&mut cur));
            }
        } else if ch == '"' {
            in_q = true;
            cur.push(ch);
        } else if ch == ',' {
            if !cur.trim().is_empty() {
                return Err(FsmError::new(
                    E_SYNTAX,
                    line,
                    format!("{}: expected a comma between array items", what),
                ));
            }
        } else if ch.is_whitespace() {
            if !cur.trim().is_empty() {
                return Err(FsmError::new(
                    E_SYNTAX,
                    line,
                    format!("{}: trailing junk in array item '{}'", what, cur.trim()),
                ));
            }
        } else {
            cur.push(ch);
        }
    }
    if in_q || !cur.trim().is_empty() {
        return Err(FsmError::new(
            E_SYNTAX,
            line,
            format!("{}: malformed inline array", what),
        ));
    }
    for p in parts {
        items.push(parse_string(&p, line, what)?);
    }
    Ok(items)
}

fn parse_condition(s: &str, line: u32) -> Result<Condition, FsmError> {
    let parts: Vec<&str> = s.split_whitespace().collect();
    if parts.len() != 3 {
        return Err(FsmError::new(
            E_BAD_CONDITION,
            line,
            format!(
                "condition '{}' must be `<action> <op> <number>` (ops: > < >= <= == !=)",
                s
            ),
        ));
    }
    let action = parts[0];
    if !is_ident(action) {
        return Err(FsmError::new(
            E_BAD_CONDITION,
            line,
            format!("condition action '{}' is not an identifier", action),
        ));
    }
    let op = match parts[1] {
        ">" => CondOp::Gt,
        "<" => CondOp::Lt,
        ">=" => CondOp::Ge,
        "<=" => CondOp::Le,
        "==" => CondOp::Eq,
        "!=" => CondOp::Ne,
        other => {
            return Err(FsmError::new(
                E_BAD_CONDITION,
                line,
                format!("condition operator '{}' is not one of > < >= <= == !=", other),
            ))
        }
    };
    let value_raw = parse_q8(parts[2], line, "condition value", E_BAD_CONDITION)?;
    Ok(Condition { action: action.to_string(), op, value_raw, line })
}

#[derive(Clone, Debug)]
struct RawState {
    line: u32,
    name: Option<(String, u32)>,
    clip: Option<(String, u32)>,
    looping: Option<(bool, u32)>,
    speed: Option<(i32, u32)>,
}

#[derive(Clone, Debug)]
struct RawTrans {
    line: u32,
    name: Option<(String, u32)>,
    from: Option<(String, u32)>,
    to: Option<(String, u32)>,
    trigger: Option<(String, u32)>,
    conds: Option<(Vec<Condition>, u32)>,
}

pub fn parse_fsm(text: &str) -> Result<Fsm, FsmError> {
    let mut format: Option<(String, u32)> = None;
    let mut version: Option<(u32, u32)> = None;
    let mut fsm_name: Option<String> = None;
    let mut initial: Option<(String, u32)> = None;
    let mut raw_states: Vec<RawState> = Vec::new();
    let mut raw_trans: Vec<RawTrans> = Vec::new();
    let mut cur_state: Option<RawState> = None;
    let mut cur_trans: Option<RawTrans> = None;

    #[derive(PartialEq)]
    enum Sect {
        Top,
        State,
        Transition,
    }
    let mut sect = Sect::Top;

    for (idx, raw_line) in text.lines().enumerate() {
        let ln = idx as u32 + 1;
        let line = strip_comment(raw_line).trim().to_string();
        if line.is_empty() {
            continue;
        }
        if line.starts_with("[[") {
            if let Some(s) = cur_state.take() { raw_states.push(s); }
            if let Some(t) = cur_trans.take() { raw_trans.push(t); }
            if line == "[[state]]" {
                sect = Sect::State;
                cur_state = Some(RawState {
                    line: ln,
                    name: None,
                    clip: None,
                    looping: None,
                    speed: None,
                });
            } else if line == "[[transition]]" {
                sect = Sect::Transition;
                cur_trans = Some(RawTrans {
                    line: ln,
                    name: None,
                    from: None,
                    to: None,
                    trigger: None,
                    conds: None,
                });
            } else {
                return Err(FsmError::new(
                    E_SYNTAX,
                    ln,
                    format!("unknown table header '{}' (allowed: [[state]], [[transition]])", line),
                ));
            }
            continue;
        }
        if line.starts_with('[') {
            return Err(FsmError::new(
                E_SYNTAX,
                ln,
                format!("unsupported table header '{}' (allowed: [[state]], [[transition]])", line),
            ));
        }
        let (key, val) = split_key_value(&line, ln)?;
        match sect {
            Sect::Top => match key {
                "format" => {
                    if format.is_some() {
                        return Err(FsmError::new(E_SYNTAX, ln, "duplicate `format` key"));
                    }
                    format = Some((parse_string(val, ln, "format")?, ln));
                }
                "version" => {
                    if version.is_some() {
                        return Err(FsmError::new(E_SYNTAX, ln, "duplicate `version` key"));
                    }
                    let v: u32 = val.parse().map_err(|_| {
                        FsmError::new(E_BAD_NUMBER, ln, format!("version must be an integer, got '{}'", val))
                    })?;
                    version = Some((v, ln));
                }
                "name" => {
                    if fsm_name.is_some() {
                        return Err(FsmError::new(E_SYNTAX, ln, "duplicate `name` key"));
                    }
                    fsm_name = Some(parse_string(val, ln, "name")?);
                }
                "initial" => {
                    if initial.is_some() {
                        return Err(FsmError::new(E_SYNTAX, ln, "duplicate `initial` key"));
                    }
                    let v = parse_string(val, ln, "initial")?;
                    if !is_ident(&v) {
                        return Err(FsmError::new(
                            E_BAD_NAME,
                            ln,
                            format!("initial state name '{}' is not an identifier", v),
                        ));
                    }
                    initial = Some((v, ln));
                }
                other => {
                    return Err(FsmError::new(
                        E_BAD_FIELD,
                        ln,
                        format!(
                            "unknown top-level key '{}' (allowed: format version name initial)",
                            other
                        ),
                    ))
                }
            },
            Sect::State => {
                let st = cur_state.as_mut().unwrap();
                let dup = |field: &str| {
                    FsmError::new(E_SYNTAX, ln, format!("duplicate `{}` key in [[state]]", field))
                };
                match key {
                    "name" => {
                        if st.name.is_some() { return Err(dup("name")); }
                        let v = parse_string(val, ln, "state name")?;
                        if !is_ident(&v) {
                            return Err(FsmError::new(
                                E_BAD_NAME,
                                ln,
                                format!("state name '{}' is not an identifier", v),
                            ));
                        }
                        st.name = Some((v, ln));
                    }
                    "clip" => {
                        if st.clip.is_some() { return Err(dup("clip")); }
                        let v = parse_string(val, ln, "clip")?;
                        if !is_ident(&v) {
                            return Err(FsmError::new(
                                E_BAD_CLIP,
                                ln,
                                format!("clip name '{}' is not an identifier", v),
                            ));
                        }
                        st.clip = Some((v, ln));
                    }
                    "loop" => {
                        if st.looping.is_some() { return Err(dup("loop")); }
                        st.looping = Some((parse_bool(val, ln, "loop")?, ln));
                    }
                    "speed" => {
                        if st.speed.is_some() { return Err(dup("speed")); }
                        let raw = parse_q8(val, ln, "speed", E_BAD_NUMBER)?;
                        if raw <= 0 || raw > 16 * 256 {
                            return Err(FsmError::new(
                                E_BAD_SPEED,
                                ln,
                                format!("speed must be > 0.0 and <= 16.0, got {}", val),
                            ));
                        }
                        st.speed = Some((raw, ln));
                    }
                    other => {
                        return Err(FsmError::new(
                            E_BAD_FIELD,
                            ln,
                            format!(
                                "unknown [[state]] key '{}' (allowed: name clip loop speed)",
                                other
                            ),
                        ))
                    }
                }
            }
            Sect::Transition => {
                let tr = cur_trans.as_mut().unwrap();
                let dup = |field: &str| {
                    FsmError::new(E_SYNTAX, ln, format!("duplicate `{}` key in [[transition]]", field))
                };
                match key {
                    "name" => {
                        if tr.name.is_some() { return Err(dup("name")); }
                        let v = parse_string(val, ln, "transition name")?;
                        if !is_ident(&v) {
                            return Err(FsmError::new(
                                E_BAD_NAME,
                                ln,
                                format!("transition name '{}' is not an identifier", v),
                            ));
                        }
                        tr.name = Some((v, ln));
                    }
                    "from" => {
                        if tr.from.is_some() { return Err(dup("from")); }
                        let v = parse_string(val, ln, "from")?;
                        if !is_ident(&v) {
                            return Err(FsmError::new(
                                E_BAD_NAME,
                                ln,
                                format!("from state '{}' is not an identifier", v),
                            ));
                        }
                        tr.from = Some((v, ln));
                    }
                    "to" => {
                        if tr.to.is_some() { return Err(dup("to")); }
                        let v = parse_string(val, ln, "to")?;
                        if !is_ident(&v) {
                            return Err(FsmError::new(
                                E_BAD_NAME,
                                ln,
                                format!("to state '{}' is not an identifier", v),
                            ));
                        }
                        tr.to = Some((v, ln));
                    }
                    "trigger" => {
                        if tr.trigger.is_some() { return Err(dup("trigger")); }
                        let v = parse_string(val, ln, "trigger")?;
                        if !is_ident(&v) {
                            return Err(FsmError::new(
                                E_BAD_TRIGGER,
                                ln,
                                format!("trigger name '{}' is not an identifier", v),
                            ));
                        }
                        tr.trigger = Some((v, ln));
                    }
                    "conditions" => {
                        if tr.conds.is_some() { return Err(dup("conditions")); }
                        let strings = parse_string_array(val, ln, "conditions")?;
                        let mut conds = Vec::new();
                        for s in strings {
                            conds.push(parse_condition(&s, ln)?);
                        }
                        tr.conds = Some((conds, ln));
                    }
                    other => {
                        return Err(FsmError::new(
                            E_BAD_FIELD,
                            ln,
                            format!(
                                "unknown [[transition]] key '{}' (allowed: name from to trigger conditions)",
                                other
                            ),
                        ))
                    }
                }
            }
        }
    }
    if let Some(s) = cur_state.take() { raw_states.push(s); }
    if let Some(t) = cur_trans.take() { raw_trans.push(t); }

    let (fmt, fmt_line) = match format {
        Some(v) => v,
        None => {
            return Err(FsmError::new(
                E_MISSING_FORMAT,
                1,
                "missing required `format = \"lilafsm\"`",
            ))
        }
    };
    if fmt != "lilafsm" {
        return Err(FsmError::new(
            E_BAD_FORMAT,
            fmt_line,
            format!("unsupported format '{}' (want \"lilafsm\")", fmt),
        ));
    }
    let (ver, ver_line) = match version {
        Some(v) => v,
        None => {
            return Err(FsmError::new(
                E_MISSING_VERSION,
                1,
                "missing required `version = 1` (version the schema from day one)",
            ))
        }
    };
    if ver != 1 {
        return Err(FsmError::new(
            E_BAD_VERSION,
            ver_line,
            format!("unsupported FSM format version {} (this lilac reads version 1)", ver),
        ));
    }
    if raw_states.is_empty() {
        return Err(FsmError::new(E_NO_STATES, 1, "FSM has no [[state]] entries"));
    }
    if raw_states.len() > MAX_STATES {
        let ln = raw_states[MAX_STATES].line;
        return Err(FsmError::new(
            E_STATE_LIMIT,
            ln,
            format!("too many states ({}; max {})", raw_states.len(), MAX_STATES),
        ));
    }
    if raw_trans.len() > MAX_TRANSITIONS {
        let ln = raw_trans[MAX_TRANSITIONS].line;
        return Err(FsmError::new(
            E_TRANSITION_LIMIT,
            ln,
            format!("too many transitions ({}; max {})", raw_trans.len(), MAX_TRANSITIONS),
        ));
    }

    let mut states: Vec<StateDef> = Vec::new();
    let mut state_lines: HashMap<String, usize> = HashMap::new();
    for rs in &raw_states {
        let (name, _nline) = rs.name.clone().ok_or_else(|| {
            FsmError::new(E_MISSING_FIELD, rs.line, "[[state]] is missing `name = \"...\"`")
        })?;
        let (clip, _cline) = rs.clip.clone().ok_or_else(|| {
            FsmError::new(E_MISSING_FIELD, rs.line, "[[state]] is missing `clip = \"...\"`")
        })?;
        let (looping, _lline) = rs.looping.ok_or_else(|| {
            FsmError::new(E_MISSING_FIELD, rs.line, "[[state]] is missing `loop = true|false`")
        })?;
        let (speed_raw, _sline) = rs.speed.ok_or_else(|| {
            FsmError::new(E_MISSING_FIELD, rs.line, "[[state]] is missing `speed = ...`")
        })?;
        if state_lines.contains_key(&name) {
            return Err(FsmError::new(
                E_DUP_STATE,
                rs.line,
                format!("duplicate state name '{}'", name),
            ));
        }
        state_lines.insert(name.clone(), states.len());
        states.push(StateDef { name, clip, looping, speed_raw, line: rs.line });
    }

    let mut transitions: Vec<TransitionDef> = Vec::new();
    let mut trans_names: HashMap<String, usize> = HashMap::new();
    for rt in &raw_trans {
        let (name, _nline) = rt.name.clone().ok_or_else(|| {
            FsmError::new(E_MISSING_FIELD, rt.line, "[[transition]] is missing `name = \"...\"`")
        })?;
        let (from, fline) = rt.from.clone().ok_or_else(|| {
            FsmError::new(E_MISSING_FIELD, rt.line, "[[transition]] is missing `from = \"...\"`")
        })?;
        let (to, tline) = rt.to.clone().ok_or_else(|| {
            FsmError::new(E_MISSING_FIELD, rt.line, "[[transition]] is missing `to = \"...\"`")
        })?;
        let (trigger, trig_line) = rt.trigger.clone().ok_or_else(|| {
            FsmError::new(E_MISSING_FIELD, rt.line, "[[transition]] is missing `trigger = \"...\"`")
        })?;
        if !state_lines.contains_key(&from) {
            return Err(FsmError::new(
                E_UNKNOWN_FROM,
                fline,
                format!("transition '{}' from unknown state '{}'", name, from),
            ));
        }
        if !state_lines.contains_key(&to) {
            return Err(FsmError::new(
                E_UNKNOWN_TO,
                tline,
                format!("transition '{}' to unknown state '{}'", name, to),
            ));
        }
        if from == to {
            return Err(FsmError::new(
                E_SELF_TRANSITION,
                rt.line,
                format!("transition '{}' goes from state '{}' to itself", name, from),
            ));
        }
        if trans_names.contains_key(&name) {
            return Err(FsmError::new(
                E_DUP_TRANSITION,
                rt.line,
                format!("duplicate transition name '{}'", name),
            ));
        }
        let conds = rt.conds.clone().map(|(c, _)| c).unwrap_or_default();
        if conds.len() > MAX_CONDITIONS {
            return Err(FsmError::new(
                E_CONDITION_LIMIT,
                rt.line,
                format!(
                    "transition '{}' has {} conditions (max {})",
                    name,
                    conds.len(),
                    MAX_CONDITIONS
                ),
            ));
        }
        trans_names.insert(name.clone(), transitions.len());
        transitions.push(TransitionDef {
            name,
            from,
            to,
            trigger,
            conds,
            line: rt.line,
            trigger_line: trig_line,
        });
    }

    let (initial_name, initial_line) = match initial {
        Some(v) => v,
        None => {
            return Err(FsmError::new(
                E_MISSING_FIELD,
                1,
                "missing required `initial = \"state\"`",
            ))
        }
    };
    if !state_lines.contains_key(&initial_name) {
        return Err(FsmError::new(
            E_UNKNOWN_INITIAL,
            initial_line,
            format!("initial state '{}' is not a declared state", initial_name),
        ));
    }

    Ok(Fsm {
        format: fmt,
        version: ver,
        name: fsm_name.unwrap_or_else(|| "fsm".to_string()),
        initial: initial_name,
        states,
        transitions,
    })
}

impl Fsm {
    pub fn initial_index(&self) -> usize {
        self.states.iter().position(|s| s.name == self.initial).unwrap_or(0)
    }
    pub fn state_index(&self, name: &str) -> Option<usize> {
        self.states.iter().position(|s| s.name == name)
    }
    /// Validate every trigger and condition action name against the loaded
    /// `.lainput` map (named error, file:line on the FSM file).
    pub fn validate_actions(&self, map: &InputMap) -> Result<(), FsmError> {
        for t in &self.transitions {
            if map.action_index(&t.trigger).is_none() {
                return Err(FsmError::new(
                    E_UNKNOWN_ACTION,
                    t.trigger_line,
                    format!(
                        "transition '{}' trigger '{}' is not an action in the input map",
                        t.name, t.trigger
                    ),
                ));
            }
            for c in &t.conds {
                if map.action_index(&c.action).is_none() {
                    return Err(FsmError::new(
                        E_UNKNOWN_ACTION,
                        c.line,
                        format!(
                            "transition '{}' condition action '{}' is not in the input map",
                            t.name, c.action
                        ),
                    ));
                }
            }
        }
        Ok(())
    }
}

pub fn load_fsm_file(path: &str) -> Result<Fsm, FsmError> {
    let text = std::fs::read_to_string(path).map_err(|e| {
        FsmError::new(E_SYNTAX, 0, format!("cannot read '{}': {}", path, e))
    })?;
    parse_fsm(&text)
}

fn q8_text(raw: i32) -> String {
    input_q8_text(raw)
}

fn input_q8_text(raw: i32) -> String {
    crate::input_format::q8_text(raw)
}

/// Canonical dump for `lilac fsm dump`.
pub fn dump_fsm(fsm: &Fsm) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "fsm {} format={} version={} initial={} states={} transitions={}\n",
        fsm.name,
        fsm.format,
        fsm.version,
        fsm.initial,
        fsm.states.len(),
        fsm.transitions.len()
    ));
    for (i, s) in fsm.states.iter().enumerate() {
        out.push_str(&format!(
            "state {} name={} clip={} loop={} speed={}\n",
            i,
            s.name,
            s.clip,
            if s.looping { "true" } else { "false" },
            q8_text(s.speed_raw)
        ));
    }
    for (i, t) in fsm.transitions.iter().enumerate() {
        out.push_str(&format!(
            "transition {} name={} from={} to={} trigger={}",
            i, t.name, t.from, t.to, t.trigger
        ));
        if t.conds.is_empty() {
            out.push_str(" conditions=[]\n");
        } else {
            out.push_str(" conditions=[");
            for (k, c) in t.conds.iter().enumerate() {
                if k > 0 {
                    out.push_str("; ");
                }
                out.push_str(&format!("{} {} {}", c.action, c.op.text(), q8_text(c.value_raw)));
            }
            out.push_str("]\n");
        }
    }
    out
}

/// Lower the validated FSM into ordinary LILA. Requires a matching input map
/// so triggers/conditions become action-state reads in the generated code.
pub fn lower_snippet(fsm: &Fsm, map: &InputMap) -> Result<String, FsmError> {
    fsm.validate_actions(map)?;
    let init_idx = fsm.initial_index();
    let init_st = &fsm.states[init_idx];
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from the named .lilafsm — do not edit.\n");
    out.push_str("global {\n");
    out.push_str(&format!("  arr u8[{}] __fsm_trig;\n", MAX_TRANSITIONS));
    out.push_str("}\n");
    out.push_str("entity FsmState {\n");
    out.push_str("  state: u8  clip: fixed  speed: fixed  loops: u8\n");
    out.push_str("}\n");
    out.push_str("fn __fsm_init() {\n");
    out.push_str(&format!(
        "  spawn FsmState {{ state: {}, clip: 0.0, speed: {}, loops: {} }};\n",
        init_idx,
        q8_text(init_st.speed_raw),
        if init_st.looping { 1 } else { 0 }
    ));
    for (ti, t) in fsm.transitions.iter().enumerate() {
        let ai = map.action_index(&t.trigger).unwrap_or(0);
        out.push_str(&format!("  __fsm_trig[{}] = {};\n", ti, ai));
    }
    out.push_str("}\n");
    out.push_str("fn __fsm_update() {\n");
    out.push_str("  for (f: FsmState) {\n");
    out.push_str("    f.clip += f.speed;\n");
    out.push_str(&format!(
        "    if (f.clip >= {}) {{\n",
        q8_text(CLIP_LEN_RAW)
    ));
    out.push_str(&format!("      if (f.loops == 1) {{ f.clip -= {}; }}\n", q8_text(CLIP_LEN_RAW)));
    out.push_str(&format!("      else {{ f.clip = {}; }}\n", q8_text(CLIP_LEN_RAW)));
    out.push_str("    }\n");
    out.push_str("    let fired = 0;\n");
    for (ti, t) in fsm.transitions.iter().enumerate() {
        let fi = fsm.state_index(&t.from).unwrap_or(0);
        let toi = fsm.state_index(&t.to).unwrap_or(0);
        let to_st = &fsm.states[toi];
        let mut cond = format!("__in_jp[__fsm_trig[{}]] != 0", ti);
        for c in &t.conds {
            cond.push_str(&format!(
                " && action_value(#{}) {} {}",
                c.action,
                c.op.text(),
                q8_text(c.value_raw)
            ));
        }
        out.push_str(&format!(
            "    if (fired == 0 && f.state == {}) {{ if ({}) {{ f.state = {}; f.clip = 0.0; f.speed = {}; f.loops = {}; fired = 1; }} }}\n",
            fi,
            cond,
            toi,
            q8_text(to_st.speed_raw),
            if to_st.looping { 1 } else { 0 }
        ));
    }
    out.push_str("  }\n}\n");
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::input_format::parse_input;

    const MAP: &str = r#"format = "lilainput"
version = 1
name = "fsm_test"
[[action]]
name = "next"
kind = "button"
[[action]]
name = "back"
kind = "button"
[[action]]
name = "move_x"
kind = "axis"
[[binding]]
action = "next"
device = "keyboard"
key = "KeyE"
[[binding]]
action = "back"
device = "keyboard"
key = "KeyQ"
[[binding]]
action = "move_x"
device = "keyboard"
key = "KeyD"
"#;

    const GOOD: &str = r#"format = "lilafsm"
version = 1
name = "hero"
initial = "idle"

[[state]]
name = "idle"
clip = "idle_clip"
loop = true
speed = 1.0

[[state]]
name = "run"
clip = "run_clip"
loop = true
speed = 2.0

[[transition]]
name = "start_run"
from = "idle"
to = "run"
trigger = "next"
conditions = ["move_x > 0.25"]
"#;

    #[test]
    fn parses_good_file() {
        let f = parse_fsm(GOOD).unwrap();
        assert_eq!(f.initial, "idle");
        assert_eq!(f.states.len(), 2);
        assert_eq!(f.transitions.len(), 1);
        assert_eq!(f.transitions[0].conds[0].action, "move_x");
        assert_eq!(f.states[1].speed_raw, 512);
        let map = parse_input(MAP).unwrap();
        f.validate_actions(&map).unwrap();
        let s = lower_snippet(&f, &map).unwrap();
        assert!(s.contains("fn __fsm_update()"));
        assert!(s.contains("__fsm_trig[0] = 0;"));
        assert!(s.contains("action_value(#move_x) > 0.25"));
    }

    #[test]
    fn each_error_code_has_a_fixture() {
        let map = parse_input(MAP).unwrap();
        let cases: Vec<(&str, &str)> = vec![
            (E_SYNTAX, "format = \"lilafsm\"\nversion = 1\nbroken\n"),
            (E_MISSING_FORMAT, "version = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n"),
            (E_BAD_FORMAT, "format = \"nope\"\nversion = 1\n"),
            (E_MISSING_VERSION, "format = \"lilafsm\"\n"),
            (E_BAD_VERSION, "format = \"lilafsm\"\nversion = 2\n"),
            (E_BAD_FIELD, "format = \"lilafsm\"\nversion = 1\nbogus = 1\n"),
            (E_MISSING_FIELD, "format = \"lilafsm\"\nversion = 1\n[[state]]\nname = \"a\"\n"),
            (E_BAD_NUMBER, "format = \"lilafsm\"\nversion = 1\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = fast\n"),
            (E_BAD_BOOL, "format = \"lilafsm\"\nversion = 1\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = yes\nspeed = 1.0\n"),
            (E_BAD_NAME, "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"bad name\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n"),
            (E_BAD_SPEED, "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 0.0\n"),
            (E_BAD_CLIP, "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"bad clip\"\nloop = true\nspeed = 1.0\n"),
            (E_BAD_TRIGGER, "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"a\"\ntrigger = \"bad trigger\"\n"),
            (E_BAD_CONDITION, "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"a\"\ntrigger = \"next\"\nconditions = [\"bad\"]\n"),
            (E_DUP_STATE, "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n"),
            (E_UNKNOWN_FROM, "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[state]]\nname = \"b\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"z\"\nto = \"b\"\ntrigger = \"next\"\n"),
            (E_UNKNOWN_TO, "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[state]]\nname = \"b\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"z\"\ntrigger = \"next\"\n"),
            (E_UNKNOWN_INITIAL, "format = \"lilafsm\"\nversion = 1\ninitial = \"z\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n"),
            (E_SELF_TRANSITION, "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"a\"\ntrigger = \"next\"\n"),
            (E_DUP_TRANSITION, "format = \"lilafsm\"\nversion = 1\ninitial = \"a\"\n[[state]]\nname = \"a\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[state]]\nname = \"b\"\nclip = \"c\"\nloop = true\nspeed = 1.0\n[[transition]]\nname = \"t\"\nfrom = \"a\"\nto = \"b\"\ntrigger = \"next\"\n[[transition]]\nname = \"t\"\nfrom = \"b\"\nto = \"a\"\ntrigger = \"back\"\n"),
            (E_NO_STATES, "format = \"lilafsm\"\nversion = 1\n"),
        ];
        for (code, text) in cases {
            let err = parse_fsm(text).unwrap_err();
            assert_eq!(err.code, code, "for {}: got {} ({})", code, err.code, err.msg);
        }
        // E_UNKNOWN_ACTION needs a valid FSM checked against a map.
        let mut f = parse_fsm(GOOD).unwrap();
        f.transitions[0].trigger = "missing_action".to_string();
        let err = f.validate_actions(&map).unwrap_err();
        assert_eq!(err.code, E_UNKNOWN_ACTION);
        // limits
        let mut big = String::from("format = \"lilafsm\"\nversion = 1\ninitial = \"s0\"\n");
        for i in 0..=MAX_STATES {
            big.push_str(&format!(
                "[[state]]\nname = \"s{}\"\nclip = \"c{}\"\nloop = true\nspeed = 1.0\n",
                i, i
            ));
        }
        assert_eq!(parse_fsm(&big).unwrap_err().code, E_STATE_LIMIT);
        assert_eq!(ERROR_CODES.len(), 27);
        for code in ERROR_CODES {
            assert!(code.starts_with("E_FSM_"));
        }
    }
}
