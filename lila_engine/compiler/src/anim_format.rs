//! Slice 6b — `.lilaanim` animation clip format (TOML), compile-time
//! validation, canonical dump and lowering into ordinary LILA.
//!
//! The runtime never reads this text. The compiler validates the file, then
//! bakes the named active clip's keyframes into hidden LILA global arrays
//! (`__anim_tick`, `__anim_val`) and generates `__anim_init` /
//! `__anim_update` (an entity `AnimState` tick + sampled fixed channel
//! fields). Sampling uses only Q24.8 integer math so all four backends agree
//! bit for bit; the exact rounding rule is in docs/ANIM_TIMELINE.md.

use std::collections::HashMap;

pub const MAX_CLIPS: usize = 8;
pub const MAX_TRACKS: usize = 4;
pub const MAX_KEYS_PER_TRACK: usize = 8;
pub const MAX_KEYS: usize = 32;
pub const MAX_CLIP_TICKS: i32 = 4096;

pub const E_SYNTAX: &str = "E_ANIM_SYNTAX";
pub const E_MISSING_FORMAT: &str = "E_ANIM_MISSING_FORMAT";
pub const E_BAD_FORMAT: &str = "E_ANIM_BAD_FORMAT";
pub const E_MISSING_VERSION: &str = "E_ANIM_MISSING_VERSION";
pub const E_BAD_VERSION: &str = "E_ANIM_BAD_VERSION";
pub const E_BAD_FIELD: &str = "E_ANIM_BAD_FIELD";
pub const E_MISSING_FIELD: &str = "E_ANIM_MISSING_FIELD";
pub const E_BAD_NUMBER: &str = "E_ANIM_BAD_NUMBER";
pub const E_BAD_BOOL: &str = "E_ANIM_BAD_BOOL";
pub const E_BAD_NAME: &str = "E_ANIM_BAD_NAME";
pub const E_BAD_CLIP: &str = "E_ANIM_BAD_CLIP";
pub const E_BAD_CHANNEL: &str = "E_ANIM_BAD_CHANNEL";
pub const E_BAD_DURATION: &str = "E_ANIM_BAD_DURATION";
pub const E_BAD_TICK: &str = "E_ANIM_BAD_TICK";
pub const E_BAD_VALUE: &str = "E_ANIM_BAD_VALUE";
pub const E_DUP_CLIP: &str = "E_ANIM_DUP_CLIP";
pub const E_DUP_TRACK: &str = "E_ANIM_DUP_TRACK";
pub const E_DUP_TICK: &str = "E_ANIM_DUP_TICK";
pub const E_UNSORTED_TICK: &str = "E_ANIM_UNSORTED_TICK";
pub const E_FIRST_TICK: &str = "E_ANIM_FIRST_TICK";
pub const E_LAST_TICK: &str = "E_ANIM_LAST_TICK";
pub const E_TICK_RANGE: &str = "E_ANIM_TICK_RANGE";
pub const E_EMPTY_TRACK: &str = "E_ANIM_EMPTY_TRACK";
pub const E_NO_CLIPS: &str = "E_ANIM_NO_CLIPS";
pub const E_NO_ACTIVE: &str = "E_ANIM_NO_ACTIVE";
pub const E_UNKNOWN_ACTIVE: &str = "E_ANIM_UNKNOWN_ACTIVE";
pub const E_CLIP_LIMIT: &str = "E_ANIM_CLIP_LIMIT";
pub const E_TRACK_LIMIT: &str = "E_ANIM_TRACK_LIMIT";
pub const E_KEY_LIMIT: &str = "E_ANIM_KEY_LIMIT";
pub const E_DUP_FILE: &str = "E_ANIM_DUP_FILE";

pub const ERROR_CODES: &[&str] = &[
    E_SYNTAX, E_MISSING_FORMAT, E_BAD_FORMAT, E_MISSING_VERSION, E_BAD_VERSION,
    E_BAD_FIELD, E_MISSING_FIELD, E_BAD_NUMBER, E_BAD_BOOL, E_BAD_NAME,
    E_BAD_CLIP, E_BAD_CHANNEL, E_BAD_DURATION, E_BAD_TICK, E_BAD_VALUE,
    E_DUP_CLIP, E_DUP_TRACK, E_DUP_TICK, E_UNSORTED_TICK, E_FIRST_TICK,
    E_LAST_TICK, E_TICK_RANGE, E_EMPTY_TRACK, E_NO_CLIPS, E_NO_ACTIVE,
    E_UNKNOWN_ACTIVE, E_CLIP_LIMIT, E_TRACK_LIMIT, E_KEY_LIMIT, E_DUP_FILE,
];

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Keyframe {
    pub tick: i32,
    pub value_raw: i32,
    pub line: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TrackDef {
    pub channel: String,
    pub keyframes: Vec<Keyframe>,
    pub line: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClipDef {
    pub name: String,
    pub duration: i32,
    pub looping: bool,
    pub tracks: Vec<TrackDef>,
    pub line: u32,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AnimFile {
    pub format: String,
    pub version: u32,
    pub name: String,
    pub active: String,
    pub clips: Vec<ClipDef>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct AnimError {
    pub code: &'static str,
    pub line: u32,
    pub msg: String,
}

impl AnimError {
    fn new(code: &'static str, line: u32, msg: impl Into<String>) -> Self {
        AnimError { code, line, msg: msg.into() }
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

fn parse_string(tok: &str, line: u32, what: &str) -> Result<String, AnimError> {
    let t = tok.trim();
    if t.len() < 2 || !t.starts_with('"') || !t.ends_with('"') {
        return Err(AnimError::new(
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
                    return Err(AnimError::new(
                        E_SYNTAX,
                        line,
                        format!("{}: bad escape sequence in string", what),
                    ))
                }
            }
        } else if c == '"' {
            return Err(AnimError::new(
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

fn parse_bool(tok: &str, line: u32, what: &str) -> Result<bool, AnimError> {
    match tok.trim() {
        "true" => Ok(true),
        "false" => Ok(false),
        other => Err(AnimError::new(
            E_BAD_BOOL,
            line,
            format!("{} must be true or false, got '{}'", what, other),
        )),
    }
}

fn split_key_value(t: &str, line: u32) -> Result<(&str, &str), AnimError> {
    let eq = t.find('=').ok_or_else(|| {
        AnimError::new(E_SYNTAX, line, format!("expected `key = value`, got '{}'", t))
    })?;
    let key = t[..eq].trim();
    let val = t[eq + 1..].trim();
    if key.is_empty() || val.is_empty() {
        return Err(AnimError::new(E_SYNTAX, line, format!("expected `key = value`, got '{}'", t)));
    }
    if !key.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
        return Err(AnimError::new(
            E_SYNTAX,
            line,
            format!("bad key '{}' (keys are identifier-like)", key),
        ));
    }
    Ok((key, val))
}

/// Parse an exact Q24.8 literal (at most 2 decimal digits, like the scene and
/// FSM formats). Returns the raw i32 cell.
fn parse_q8(tok: &str, line: u32, what: &str) -> Result<i32, AnimError> {
    let t = tok.trim();
    if t.is_empty() {
        return Err(AnimError::new(E_BAD_VALUE, line, format!("{} is missing", what)));
    }
    let bytes = t.as_bytes();
    let mut i = 0;
    if bytes[0] == b'-' || bytes[0] == b'+' {
        i = 1;
    }
    if i >= bytes.len() {
        return Err(AnimError::new(E_BAD_VALUE, line, format!("{}: bad value '{}'", what, t)));
    }
    let mut digits = 0;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
        digits += 1;
    }
    if digits == 0 {
        return Err(AnimError::new(E_BAD_VALUE, line, format!("{}: bad value '{}'", what, t)));
    }
    let mut frac_digits = 0;
    if i < bytes.len() && bytes[i] == b'.' {
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
            frac_digits += 1;
        }
        if frac_digits == 0 {
            return Err(AnimError::new(E_BAD_VALUE, line, format!("{}: bad value '{}'", what, t)));
        }
        if frac_digits > 2 {
            return Err(AnimError::new(
                E_BAD_VALUE,
                line,
                format!("{}: '{}' has more than 2 decimal digits (Q24.8 literals use at most 2)", what, t),
            ));
        }
    }
    if i != bytes.len() {
        return Err(AnimError::new(E_BAD_VALUE, line, format!("{}: bad value '{}'", what, t)));
    }
    let v: f64 = t.parse().map_err(|_| {
        AnimError::new(E_BAD_VALUE, line, format!("{}: bad value '{}'", what, t))
    })?;
    if !v.is_finite() || v < -8388608.0 || v > 8388607.0 {
        return Err(AnimError::new(E_BAD_VALUE, line, format!("{}: {} is outside the Q24.8 range", what, v)));
    }
    Ok((v * 256.0).round() as i32)
}

fn parse_int_i32(tok: &str, line: u32, code: &'static str, what: &str) -> Result<i32, AnimError> {
    let t = tok.trim();
    t.parse::<i32>().map_err(|_| {
        AnimError::new(code, line, format!("{} must be an integer, got '{}'", what, t))
    })
}

#[derive(Clone, Debug)]
struct RawKey {
    tick: Option<(i32, u32)>,
    value: Option<(i32, u32)>,
    line: u32,
}

#[derive(Clone, Debug)]
struct RawTrack {
    channel: Option<(String, u32)>,
    keys: Vec<RawKey>,
    line: u32,
}

#[derive(Clone, Debug)]
struct RawClip {
    name: Option<(String, u32)>,
    duration: Option<(i32, u32)>,
    looping: Option<(bool, u32)>,
    tracks: Vec<RawTrack>,
    line: u32,
}

pub fn parse_anim(text: &str) -> Result<AnimFile, AnimError> {
    let mut format: Option<(String, u32)> = None;
    let mut version: Option<(u32, u32)> = None;
    let mut anim_name: Option<String> = None;
    let mut active: Option<(String, u32)> = None;
    let mut raw_clips: Vec<RawClip> = Vec::new();
    let mut cur_clip: Option<RawClip> = None;
    let mut cur_track: Option<RawTrack> = None;
    let mut cur_key: Option<RawKey> = None;

    #[derive(PartialEq)]
    enum Sect {
        Top,
        Clip,
        Track,
        Key,
    }
    let mut sect = Sect::Top;

    let flush_track = |cur_clip: &mut Option<RawClip>, cur_track: &mut Option<RawTrack>| {
        if let Some(t) = cur_track.take() {
            if let Some(c) = cur_clip.as_mut() {
                c.tracks.push(t);
            }
        }
    };
    let flush_key = |cur_track: &mut Option<RawTrack>, cur_key: &mut Option<RawKey>| {
        if let Some(k) = cur_key.take() {
            if let Some(t) = cur_track.as_mut() {
                t.keys.push(k);
            }
        }
    };

    for (idx, raw_line) in text.lines().enumerate() {
        let ln = idx as u32 + 1;
        let line = strip_comment(raw_line).trim().to_string();
        if line.is_empty() {
            continue;
        }
        if line.starts_with("[[") {
            if sect == Sect::Key {
                flush_key(&mut cur_track, &mut cur_key);
            }
            if line == "[[clip]]" {
                flush_key(&mut cur_track, &mut cur_key);
                flush_track(&mut cur_clip, &mut cur_track);
                if let Some(c) = cur_clip.take() {
                    raw_clips.push(c);
                }
                sect = Sect::Clip;
                cur_clip = Some(RawClip {
                    name: None,
                    duration: None,
                    looping: None,
                    tracks: Vec::new(),
                    line: ln,
                });
            } else if line == "[[track]]" {
                flush_key(&mut cur_track, &mut cur_key);
                flush_track(&mut cur_clip, &mut cur_track);
                if cur_clip.is_none() {
                    return Err(AnimError::new(
                        E_SYNTAX,
                        ln,
                        "[[track]] must follow a [[clip]] table",
                    ));
                }
                sect = Sect::Track;
                cur_track = Some(RawTrack { channel: None, keys: Vec::new(), line: ln });
            } else if line == "[[keyframe]]" {
                flush_key(&mut cur_track, &mut cur_key);
                if cur_track.is_none() {
                    return Err(AnimError::new(
                        E_SYNTAX,
                        ln,
                        "[[keyframe]] must follow a [[track]] table",
                    ));
                }
                sect = Sect::Key;
                cur_key = Some(RawKey { tick: None, value: None, line: ln });
            } else {
                return Err(AnimError::new(
                    E_SYNTAX,
                    ln,
                    format!("unknown table header '{}' (allowed: [[clip]], [[track]], [[keyframe]])", line),
                ));
            }
            continue;
        }
        if line.starts_with('[') {
            return Err(AnimError::new(
                E_SYNTAX,
                ln,
                format!("unsupported table header '{}' (allowed: [[clip]], [[track]], [[keyframe]])", line),
            ));
        }
        let (key, val) = split_key_value(&line, ln)?;
        match sect {
            Sect::Top => match key {
                "format" => {
                    if format.is_some() {
                        return Err(AnimError::new(E_SYNTAX, ln, "duplicate `format` key"));
                    }
                    format = Some((parse_string(val, ln, "format")?, ln));
                }
                "version" => {
                    if version.is_some() {
                        return Err(AnimError::new(E_SYNTAX, ln, "duplicate `version` key"));
                    }
                    let v: u32 = val.parse().map_err(|_| {
                        AnimError::new(E_BAD_NUMBER, ln, format!("version must be an integer, got '{}'", val))
                    })?;
                    version = Some((v, ln));
                }
                "name" => {
                    if anim_name.is_some() {
                        return Err(AnimError::new(E_SYNTAX, ln, "duplicate `name` key"));
                    }
                    let v = parse_string(val, ln, "name")?;
                    if !is_ident(&v) {
                        return Err(AnimError::new(
                            E_BAD_NAME,
                            ln,
                            format!("animation name '{}' is not an identifier", v),
                        ));
                    }
                    anim_name = Some(v);
                }
                "active" => {
                    if active.is_some() {
                        return Err(AnimError::new(E_SYNTAX, ln, "duplicate `active` key"));
                    }
                    let v = parse_string(val, ln, "active")?;
                    active = Some((v, ln));
                }
                other => {
                    return Err(AnimError::new(
                        E_BAD_FIELD,
                        ln,
                        format!("unknown top-level key '{}' (allowed: format version name active)", other),
                    ))
                }
            },
            Sect::Clip => {
                let c = cur_clip.as_mut().unwrap();
                let dup = |field: &str| AnimError::new(E_SYNTAX, ln, format!("duplicate `{}` key in [[clip]]", field));
                match key {
                    "name" => {
                        if c.name.is_some() { return Err(dup("name")); }
                        let v = parse_string(val, ln, "clip name")?;
                        if !is_ident(&v) {
                            return Err(AnimError::new(
                                E_BAD_CLIP,
                                ln,
                                format!("clip name '{}' is not an identifier", v),
                            ));
                        }
                        c.name = Some((v, ln));
                    }
                    "duration" => {
                        if c.duration.is_some() { return Err(dup("duration")); }
                        let d = parse_int_i32(val, ln, E_BAD_DURATION, "duration")?;
                        if d <= 0 || d > MAX_CLIP_TICKS {
                            return Err(AnimError::new(
                                E_BAD_DURATION,
                                ln,
                                format!("duration must be 1..{}, got {}", MAX_CLIP_TICKS, d),
                            ));
                        }
                        c.duration = Some((d, ln));
                    }
                    "loop" => {
                        if c.looping.is_some() { return Err(dup("loop")); }
                        c.looping = Some((parse_bool(val, ln, "loop")?, ln));
                    }
                    other => {
                        return Err(AnimError::new(
                            E_BAD_FIELD,
                            ln,
                            format!("unknown [[clip]] key '{}' (allowed: name duration loop)", other),
                        ))
                    }
                }
            }
            Sect::Track => {
                let t = cur_track.as_mut().unwrap();
                match key {
                    "channel" => {
                        if t.channel.is_some() {
                            return Err(AnimError::new(E_SYNTAX, ln, "duplicate `channel` key in [[track]]"));
                        }
                        let v = parse_string(val, ln, "channel")?;
                        if !is_ident(&v) || v == "tick" {
                            return Err(AnimError::new(
                                E_BAD_CHANNEL,
                                ln,
                                format!("channel name '{}' must be an identifier and not `tick`", v),
                            ));
                        }
                        t.channel = Some((v, ln));
                    }
                    other => {
                        return Err(AnimError::new(
                            E_BAD_FIELD,
                            ln,
                            format!("unknown [[track]] key '{}' (allowed: channel)", other),
                        ))
                    }
                }
            }
            Sect::Key => {
                let k = cur_key.as_mut().unwrap();
                let dup = |field: &str| AnimError::new(E_SYNTAX, ln, format!("duplicate `{}` key in [[keyframe]]", field));
                match key {
                    "tick" => {
                        if k.tick.is_some() { return Err(dup("tick")); }
                        let t = parse_int_i32(val, ln, E_BAD_TICK, "tick")?;
                        if t < 0 {
                            return Err(AnimError::new(E_BAD_TICK, ln, format!("tick must be >= 0, got {}", t)));
                        }
                        k.tick = Some((t, ln));
                    }
                    "value" => {
                        if k.value.is_some() { return Err(dup("value")); }
                        k.value = Some((parse_q8(val, ln, "keyframe value")?, ln));
                    }
                    other => {
                        return Err(AnimError::new(
                            E_BAD_FIELD,
                            ln,
                            format!("unknown [[keyframe]] key '{}' (allowed: tick value)", other),
                        ))
                    }
                }
            }
        }
    }
    if sect == Sect::Key {
        flush_key(&mut cur_track, &mut cur_key);
    }
    flush_track(&mut cur_clip, &mut cur_track);
    if let Some(c) = cur_clip.take() {
        raw_clips.push(c);
    }

    let (fmt, fmt_line) = match format {
        Some(v) => v,
        None => {
            return Err(AnimError::new(
                E_MISSING_FORMAT,
                1,
                "missing required `format = \"lilaanim\"`",
            ))
        }
    };
    if fmt != "lilaanim" {
        return Err(AnimError::new(
            E_BAD_FORMAT,
            fmt_line,
            format!("unsupported format '{}' (want \"lilaanim\")", fmt),
        ));
    }
    let (ver, ver_line) = match version {
        Some(v) => v,
        None => {
            return Err(AnimError::new(
                E_MISSING_VERSION,
                1,
                "missing required `version = 1` (version the schema from day one)",
            ))
        }
    };
    if ver != 1 {
        return Err(AnimError::new(
            E_BAD_VERSION,
            ver_line,
            format!("unsupported animation format version {} (this lilac reads version 1)", ver),
        ));
    }
    if raw_clips.is_empty() {
        return Err(AnimError::new(E_NO_CLIPS, 1, "animation file has no [[clip]] entries"));
    }
    if raw_clips.len() > MAX_CLIPS {
        let ln = raw_clips[MAX_CLIPS].line;
        return Err(AnimError::new(
            E_CLIP_LIMIT,
            ln,
            format!("too many clips ({}; max {})", raw_clips.len(), MAX_CLIPS),
        ));
    }

    let mut clips: Vec<ClipDef> = Vec::new();
    let mut clip_names: HashMap<String, usize> = HashMap::new();
    for rc in &raw_clips {
        let (name, _nline) = rc.name.clone().ok_or_else(|| {
            AnimError::new(E_MISSING_FIELD, rc.line, "[[clip]] is missing `name = \"...\"`")
        })?;
        let (duration, _dline) = rc.duration.ok_or_else(|| {
            AnimError::new(E_MISSING_FIELD, rc.line, "[[clip]] is missing `duration = N`")
        })?;
        let (looping, _lline) = rc.looping.ok_or_else(|| {
            AnimError::new(E_MISSING_FIELD, rc.line, "[[clip]] is missing `loop = true|false`")
        })?;
        if clip_names.contains_key(&name) {
            return Err(AnimError::new(
                E_DUP_CLIP,
                rc.line,
                format!("duplicate clip name '{}'", name),
            ));
        }
        if rc.tracks.len() > MAX_TRACKS {
            let ln = rc.tracks[MAX_TRACKS].line;
            return Err(AnimError::new(
                E_TRACK_LIMIT,
                ln,
                format!("clip '{}' has too many tracks ({}; max {})", name, rc.tracks.len(), MAX_TRACKS),
            ));
        }
        let mut tracks: Vec<TrackDef> = Vec::new();
        let mut chan_names: HashMap<String, usize> = HashMap::new();
        for rt in &rc.tracks {
            let (channel, _cline) = rt.channel.clone().ok_or_else(|| {
                AnimError::new(E_MISSING_FIELD, rt.line, "[[track]] is missing `channel = \"...\"`")
            })?;
            if chan_names.contains_key(&channel) {
                return Err(AnimError::new(
                    E_DUP_TRACK,
                    rt.line,
                    format!("clip '{}' has duplicate channel '{}'", name, channel),
                ));
            }
            if rt.keys.len() > MAX_KEYS_PER_TRACK {
                let ln = rt.keys[MAX_KEYS_PER_TRACK].line;
                return Err(AnimError::new(
                    E_KEY_LIMIT,
                    ln,
                    format!(
                        "track '{}' has too many keyframes ({}; max {})",
                        channel, rt.keys.len(), MAX_KEYS_PER_TRACK
                    ),
                ));
            }
            let mut kfs: Vec<Keyframe> = Vec::new();
            for rk in &rt.keys {
                let (tick, _tline) = rk.tick.ok_or_else(|| {
                    AnimError::new(E_MISSING_FIELD, rk.line, "[[keyframe]] is missing `tick = N`")
                })?;
                let (value_raw, _vline) = rk.value.ok_or_else(|| {
                    AnimError::new(E_MISSING_FIELD, rk.line, "[[keyframe]] is missing `value = X`")
                })?;
                if tick > duration {
                    return Err(AnimError::new(
                        E_TICK_RANGE,
                        rk.line,
                        format!("keyframe tick {} is outside clip '{}' duration {}", tick, name, duration),
                    ));
                }
                if let Some(prev) = kfs.last() {
                    if tick == prev.tick {
                        return Err(AnimError::new(
                            E_DUP_TICK,
                            rk.line,
                            format!("track '{}' has duplicate tick {}", channel, tick),
                        ));
                    }
                    if tick < prev.tick {
                        return Err(AnimError::new(
                            E_UNSORTED_TICK,
                            rk.line,
                            format!(
                                "track '{}' ticks must be ascending (got {} after {})",
                                channel, tick, prev.tick
                            ),
                        ));
                    }
                }
                kfs.push(Keyframe { tick, value_raw, line: rk.line });
            }
            if kfs.is_empty() {
                return Err(AnimError::new(
                    E_EMPTY_TRACK,
                    rt.line,
                    format!("track '{}' has no [[keyframe]] entries", channel),
                ));
            }
            if kfs[0].tick != 0 {
                return Err(AnimError::new(
                    E_FIRST_TICK,
                    kfs[0].line,
                    format!("track '{}' first keyframe tick must be 0, got {}", channel, kfs[0].tick),
                ));
            }
            if kfs[kfs.len() - 1].tick != duration {
                return Err(AnimError::new(
                    E_LAST_TICK,
                    kfs[kfs.len() - 1].line,
                    format!(
                        "track '{}' last keyframe tick must be duration {}, got {}",
                        channel, duration, kfs[kfs.len() - 1].tick
                    ),
                ));
            }
            chan_names.insert(channel.clone(), tracks.len());
            tracks.push(TrackDef { channel, keyframes: kfs, line: rt.line });
        }
        clip_names.insert(name.clone(), clips.len());
        clips.push(ClipDef { name, duration, looping, tracks, line: rc.line });
    }

    let total_keys: usize = clips.iter().map(|c| c.tracks.iter().map(|t| t.keyframes.len()).sum::<usize>()).sum();
    if total_keys > MAX_KEYS {
        return Err(AnimError::new(
            E_KEY_LIMIT,
            1,
            format!("animation file has too many keyframes ({}; max {})", total_keys, MAX_KEYS),
        ));
    }

    let (active_name, active_line) = match active {
        Some(v) => v,
        None => {
            return Err(AnimError::new(
                E_NO_ACTIVE,
                1,
                "missing required `active = \"clip_name\"`",
            ))
        }
    };
    if !clip_names.contains_key(&active_name) {
        return Err(AnimError::new(
            E_UNKNOWN_ACTIVE,
            active_line,
            format!("active clip '{}' is not a declared [[clip]]", active_name),
        ));
    }

    Ok(AnimFile {
        format: fmt,
        version: ver,
        name: anim_name.unwrap_or_else(|| "anim".to_string()),
        active: active_name,
        clips,
    })
}

pub fn load_anim_file(path: &str) -> Result<AnimFile, AnimError> {
    let text = std::fs::read_to_string(path).map_err(|e| {
        AnimError::new(E_SYNTAX, 0, format!("cannot read '{}': {}", path, e))
    })?;
    parse_anim(&text)
}

fn q8_text(raw: i32) -> String {
    crate::input_format::q8_text(raw)
}

pub fn dump_anim(anim: &AnimFile) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "anim {} format={} version={} active={} clips={}\n",
        anim.name,
        anim.format,
        anim.version,
        anim.active,
        anim.clips.len()
    ));
    for (ci, c) in anim.clips.iter().enumerate() {
        out.push_str(&format!(
            "clip {} name={} duration={} loop={} tracks={}\n",
            ci,
            c.name,
            c.duration,
            if c.looping { "true" } else { "false" },
            c.tracks.len()
        ));
        for (ti, t) in c.tracks.iter().enumerate() {
            out.push_str(&format!("  track {} channel={} keys={}", ti, t.channel, t.keyframes.len()));
            for k in &t.keyframes {
                out.push_str(&format!(" [{} {}]", k.tick, q8_text(k.value_raw)));
            }
            out.push('\n');
        }
    }
    out
}

impl AnimFile {
    pub fn active_clip(&self) -> &ClipDef {
        self.clips
            .iter()
            .find(|c| c.name == self.active)
            .unwrap_or(&self.clips[0])
    }
}

/// Lower the active clip into ordinary LILA. All keyframes are baked into
/// hidden global arrays inside hashed memory so the editor's timeline edits
/// feed the sampler on the next tick and undo restores the exact cell.
pub fn lower_snippet(anim: &AnimFile) -> Result<String, AnimError> {
    let clip = anim.active_clip();
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from the named .lilaanim — do not edit.\n");
    out.push_str("global {\n");
    out.push_str(&format!("  arr u16[{}] __anim_tick;\n", MAX_KEYS));
    out.push_str(&format!("  arr fixed[{}] __anim_val;\n", MAX_KEYS));
    out.push_str("}\n");
    out.push_str("entity AnimState {\n  tick: u16");
    for t in &clip.tracks {
        out.push_str(&format!("  {}: fixed", t.channel));
    }
    out.push_str("\n}\n");

    out.push_str("fn __anim_init() {\n");
    let mut flat: Vec<&Keyframe> = Vec::new();
    let mut starts: Vec<usize> = Vec::new();
    for t in &clip.tracks {
        starts.push(flat.len());
        for k in &t.keyframes {
            flat.push(k);
        }
    }
    for (i, k) in flat.iter().enumerate() {
        out.push_str(&format!("  __anim_tick[{}] = {};\n", i, k.tick));
        out.push_str(&format!("  __anim_val[{}] = {};\n", i, q8_text(k.value_raw)));
    }
    out.push_str(&format!("  spawn AnimState {{ tick: 0"));
    for (ti, t) in clip.tracks.iter().enumerate() {
        let v0 = t.keyframes[0].value_raw;
        out.push_str(&format!(", {}: {}", t.channel, q8_text(v0)));
        let _ = starts[ti];
    }
    out.push_str(" };\n}\n");

    out.push_str("fn __anim_update() {\n");
    out.push_str("  for (a: AnimState) {\n");
    out.push_str("    a.tick += 1;\n");
    out.push_str("    let tk = 0;\n");
    if clip.looping {
        out.push_str(&format!("    tk = a.tick % {};\n", clip.duration));
    } else {
        out.push_str("    tk = a.tick;\n");
        out.push_str(&format!("    if (tk > {}) {{ tk = {}; }}\n", clip.duration, clip.duration));
    }
    let mut base = 0usize;
    for t in &clip.tracks {
        let kfs = &t.keyframes;
        out.push_str(&format!("    a.{} = __anim_val[{}];\n", t.channel, base));
        // Slice 6b: sample through the hashed globals for both key times and
        // values so timeline ticks/value edits change the next sim tick.
        for ki in 1..kfs.len() {
            out.push_str(&format!(
                "    if (tk >= __anim_tick[{}]) {{ a.{} = __anim_val[{}]; }}\n",
                base + ki,
                t.channel,
                base + ki
            ));
        }
        for ki in 0..kfs.len().saturating_sub(1) {
            out.push_str(&format!(
                "    if (tk > __anim_tick[{}] && tk < __anim_tick[{}]) {{ a.{} = __anim_val[{}] + (__anim_val[{}] - __anim_val[{}]) * fixed(tk - __anim_tick[{}]) / fixed(__anim_tick[{}] - __anim_tick[{}]); }}\n",
                base + ki,
                base + ki + 1,
                t.channel,
                base + ki,
                base + ki + 1,
                base + ki,
                base + ki,
                base + ki + 1,
                base + ki
            ));
        }
        base += kfs.len();
    }
    out.push_str("  }\n}\n");
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    const GOOD: &str = r#"format = "lilaanim"
version = 1
name = "demo"
active = "loop"

[[clip]]
name = "loop"
duration = 12
loop = true

[[track]]
channel = "h"

[[keyframe]]
tick = 0
value = 0.5

[[keyframe]]
tick = 4
value = 2.5

[[keyframe]]
tick = 12
value = 0.5
"#;

    #[test]
    fn parses_good_file() {
        let a = parse_anim(GOOD).unwrap();
        assert_eq!(a.active, "loop");
        assert_eq!(a.clips.len(), 1);
        assert_eq!(a.clips[0].duration, 12);
        assert!(a.clips[0].looping);
        assert_eq!(a.clips[0].tracks[0].keyframes[1].tick, 4);
        assert_eq!(a.clips[0].tracks[0].keyframes[1].value_raw, 640);
        let s = lower_snippet(&a).unwrap();
        assert!(s.contains("fn __anim_update()"));
        assert!(s.contains("__anim_tick[1] = 4;"));
        assert!(s.contains("if (tk >= __anim_tick[1]) { a.h = __anim_val[1]; }"));
        assert!(s.contains("a.tick % 12"));
        assert!(s.contains("a.h = __anim_val[0] + (__anim_val[1] - __anim_val[0]) * fixed(tk - __anim_tick[0]) / fixed(__anim_tick[1] - __anim_tick[0]);"));
        assert_eq!(dump_anim(&a).lines().count(), 3);
    }

    #[test]
    fn each_error_code_has_a_fixture() {
        let base = "format = \"lilaanim\"\nversion = 1\nname = \"d\"\nactive = \"c\"\n";
        let cases: Vec<(&str, String)> = vec![
            (E_SYNTAX, "format = \"lilaanim\"\nversion = 1\nbroken\n".to_string()),
            (E_MISSING_FORMAT, format!("version = 1\nactive = \"c\"\n[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"h\"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 4\nvalue = 1.0\n")),
            (E_BAD_FORMAT, "format = \"nope\"\nversion = 1\n".to_string()),
            (E_MISSING_VERSION, "format = \"lilaanim\"\n".to_string()),
            (E_BAD_VERSION, "format = \"lilaanim\"\nversion = 2\n".to_string()),
            (E_BAD_FIELD, format!("{}bogus = 1\n", base)),
            (E_MISSING_FIELD, format!("{}[[clip]]\nname = \"c\"\n", base)),
            (E_BAD_NUMBER, "format = \"lilaanim\"\nversion = abc\n".to_string()),
            (E_BAD_BOOL, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = yes\n", base)),
            (E_BAD_NAME, "format = \"lilaanim\"\nversion = 1\nname = \"bad name\"\nactive = \"c\"\n".to_string()),
            (E_BAD_CLIP, format!("{}[[clip]]\nname = \"bad name\"\nduration = 4\nloop = true\n", base)),
            (E_BAD_CHANNEL, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"tick\"\n", base)),
            (E_BAD_DURATION, format!("{}[[clip]]\nname = \"c\"\nduration = 0\nloop = true\n", base)),
            (E_BAD_TICK, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"h\"\n[[keyframe]]\ntick = -1\nvalue = 0.0\n", base)),
            (E_BAD_VALUE, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"h\"\n[[keyframe]]\ntick = 0\nvalue = fast\n", base)),
            (E_DUP_CLIP, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n", base)),
            (E_DUP_TRACK, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"h\"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 4\nvalue = 1.0\n[[track]]\nchannel = \"h\"\n", base)),
            (E_DUP_TICK, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"h\"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 0\nvalue = 1.0\n", base)),
            (E_UNSORTED_TICK, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"h\"\n[[keyframe]]\ntick = 2\nvalue = 0.0\n[[keyframe]]\ntick = 1\nvalue = 1.0\n", base)),
            (E_FIRST_TICK, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"h\"\n[[keyframe]]\ntick = 1\nvalue = 0.0\n[[keyframe]]\ntick = 4\nvalue = 1.0\n", base)),
            (E_LAST_TICK, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"h\"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 3\nvalue = 1.0\n", base)),
            (E_TICK_RANGE, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"h\"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 5\nvalue = 1.0\n", base)),
            (E_EMPTY_TRACK, format!("{}[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n[[track]]\nchannel = \"h\"\n", base)),
            (E_NO_CLIPS, "format = \"lilaanim\"\nversion = 1\nname = \"d\"\n".to_string()),
            (E_NO_ACTIVE, "format = \"lilaanim\"\nversion = 1\nname = \"d\"\n[[clip]]\nname = \"c\"\nduration = 4\nloop = true\n".to_string()),
            (E_UNKNOWN_ACTIVE, format!("{}[[clip]]\nname = \"z\"\nduration = 4\nloop = true\n", base)),
        ];
        for (code, text) in cases {
            let err = parse_anim(&text).unwrap_err();
            assert_eq!(err.code, code, "for {}: got {} ({})", code, err.code, err.msg);
        }
        // limits
        let mut big = String::from("format = \"lilaanim\"\nversion = 1\nactive = \"c\"\n");
        for i in 0..=MAX_CLIPS {
            big.push_str(&format!("[[clip]]\nname = \"c{}\"\nduration = 1\nloop = true\n", i));
        }
        assert_eq!(parse_anim(&big).unwrap_err().code, E_CLIP_LIMIT);
        let mut tracks = format!("{}[[clip]]\nname = \"c\"\nduration = 1\nloop = true\n", base);
        for i in 0..=MAX_TRACKS {
            tracks.push_str(&format!("[[track]]\nchannel = \"c{}\"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n[[keyframe]]\ntick = 1\nvalue = 0.0\n", i));
        }
        assert_eq!(parse_anim(&tracks).unwrap_err().code, E_TRACK_LIMIT);
        let mut keys = format!("{}[[clip]]\nname = \"c\"\nduration = 100\nloop = true\n[[track]]\nchannel = \"h\"\n[[keyframe]]\ntick = 0\nvalue = 0.0\n", base);
        for i in 1..=MAX_KEYS_PER_TRACK {
            keys.push_str(&format!("[[keyframe]]\ntick = {}\nvalue = 0.0\n", i * 10));
        }
        assert_eq!(parse_anim(&keys).unwrap_err().code, E_KEY_LIMIT);
        assert_eq!(ERROR_CODES.len(), 30);
        for code in ERROR_CODES {
            assert!(code.starts_with("E_ANIM_"));
        }
    }
}
