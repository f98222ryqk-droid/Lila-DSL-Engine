//! OMNIJSON — the in-house JSON plane (v2.20).
//!
//! What was: serde + serde_json + serde_derive (dragging syn / quote /
//! proc-macro2 with them — 11 crates, a proc-macro build step) standing
//! between the TS bridge and the engine. What is: this module — the same
//! JSON contract, owned end-to-end, specialized for the job plane:
//!
//!   * PARSE ERRORS NAME THE PLACE — every scanner failure carries the
//!     byte offset ("unexpected 'x' at byte 412"); schema decode failures
//!     carry the KEY PATH ("blocks[2].roots[0].tree.op: unknown op
//!     'sh1'"). The old stderr line ("expected value at line 3 column
//!     41") is replaced by text the job-runner can surface to a human.
//!   * DUPLICATE KEYS REFUSED — serde_json silently overwrites; for a
//!     machine-written contract a duplicate is corruption, and refusing
//!     it is the cheapest tripwire we can buy.
//!   * UNKNOWN FIELDS REFUSED (at the schema layer, job.rs) — serde
//!     silently drops them. Dropping a future semantic field (say, a
//!     poison marker) would let the engine accept a rewrite under
//!     semantics it never saw. Refusing makes a bridge/binary version
//!     skew FAIL LOUDLY instead of silently wrong.
//!   * DEPTH-CAPPED — recursive descent with a nesting cap (the generic
//!     stack descended until the stack blew).
//!   * THE NUMBER PLANE IS THE JOB PLANE — integers decode through i64
//!     (the schema's widest integer is i64 and every field is ≤ u32);
//!     an integer that does not fit is a REFUSAL, never a silent float
//!     demotion. Constants never ride this plane at all — they are
//!     decimal STRINGS at the contract level (two's-complement text of
//!     the .ll constant).
//!   * EMISSION IS DETERMINISTIC — struct-declaration field order, no
//!     maps anywhere, compact and serde_json-compatible pretty forms, so
//!     byte-diffing two engines' outputs stays meaningful (the A/B gate).
//!   * ZERO DEPENDENCIES — the crate builds with an empty
//!     [dependencies] section; the proc-macro tree is gone.

use std::fmt;

/* ------------------------------------------------------------------ */
/* the value tree                                                      */
/* ------------------------------------------------------------------ */

/// A parsed JSON value. Objects keep insertion order (schema emission is
/// declaration-ordered anyway; the tree is only read back by the codecs).
#[derive(Clone, Debug, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    /// an integer literal that fits i64 (the whole job plane fits)
    Int(i64),
    /// a literal with a fraction/exponent component
    Float(f64),
    Str(String),
    Arr(Vec<Json>),
    Obj(Vec<(String, Json)>),
}

impl Json {
    pub fn as_str(&self) -> Option<&str> {
        match self {
            Json::Str(s) => Some(s),
            _ => None,
        }
    }
    pub fn kind(&self) -> &'static str {
        match self {
            Json::Null => "null",
            Json::Bool(_) => "a bool",
            Json::Int(_) | Json::Float(_) => "a number",
            Json::Str(_) => "a string",
            Json::Arr(_) => "an array",
            Json::Obj(_) => "an object",
        }
    }
}

/* ------------------------------------------------------------------ */
/* errors                                                              */
/* ------------------------------------------------------------------ */

/// A parse or decode failure. `byte` is set by the scanner (the whole
/// document is one byte plane); `path` is set by the schema codecs.
#[derive(Clone, Debug)]
pub struct JErr {
    /// e.g. `blocks[2].roots[0].tree.op` — empty for pure scanner errors
    pub path: String,
    pub msg: String,
    pub byte: Option<usize>,
}

impl JErr {
    pub fn parse(msg: impl Into<String>, byte: usize) -> JErr {
        JErr { path: String::new(), msg: msg.into(), byte: Some(byte) }
    }
    pub fn schema(path: String, msg: impl Into<String>) -> JErr {
        JErr { path, msg: msg.into(), byte: None }
    }
}

impl fmt::Display for JErr {
    /// `blocks[2].roots[0].tree.op: unknown op 'sh1'` — the path first
    /// (it is what a human needs), the byte offset last when known.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        if !self.path.is_empty() {
            write!(f, "{}: {}", self.path, self.msg)?;
        } else {
            write!(f, "{}", self.msg)?;
        }
        if let Some(b) = self.byte {
            write!(f, " (at byte {})", b)?;
        }
        Ok(())
    }
}

/* ------------------------------------------------------------------ */
/* the scanner                                                         */
/* ------------------------------------------------------------------ */

/// the nesting cap. Real bridge trees are < 100 deep (one JSON object per
/// op node plus the block/roots wrappers); the junk fuzzer tops out at 12.
/// 1024 is two orders of magnitude past anything real and ~4 orders below
/// the point where a default 8 MB stack could be at risk.
pub const DEPTH_CAP: u32 = 1024;

/// Parse one JSON document. Strictness: RFC 8259 grammar, duplicate keys
/// refused, trailing content refused, depth capped, integer literals that
/// leave the i64 plane refused, floats that overflow to infinity refused.
pub fn parse(text: &str) -> Result<Json, JErr> {
    let b = text.as_bytes();
    let mut p = Parser { b, pos: 0 };
    p.skip_ws();
    let v = p.value(0)?;
    p.skip_ws();
    if p.pos != b.len() {
        return Err(JErr::parse("unexpected trailing content after the top-level value", p.pos));
    }
    Ok(v)
}

struct Parser<'a> {
    b: &'a [u8],
    pos: usize,
}

impl<'a> Parser<'a> {
    fn peek(&self) -> Option<u8> {
        self.b.get(self.pos).copied()
    }

    fn skip_ws(&mut self) {
        while let Some(c) = self.peek() {
            match c {
                b' ' | b'\t' | b'\n' | b'\r' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn expect(&mut self, c: u8) -> Result<(), JErr> {
        if self.peek() == Some(c) {
            self.pos += 1;
            Ok(())
        } else {
            Err(JErr::parse(
                format!("expected '{}' found {}", c as char, self.describe()),
                self.pos,
            ))
        }
    }

    fn describe(&self) -> String {
        match self.peek() {
            None => "end of input".into(),
            Some(c) if (c as char).is_ascii_graphic() => format!("'{}'", c as char),
            Some(c) => format!("byte 0x{:02x}", c),
        }
    }

    fn value(&mut self, depth: u32) -> Result<Json, JErr> {
        if depth > DEPTH_CAP {
            return Err(JErr::parse(
                format!("nesting depth exceeds the {} cap", DEPTH_CAP),
                self.pos,
            ));
        }
        match self.peek() {
            None => Err(JErr::parse("unexpected end of input", self.pos)),
            Some(b'{') => self.object(depth),
            Some(b'[') => self.array(depth),
            Some(b'"') => Ok(Json::Str(self.string()?)),
            Some(b't') => self.literal("true", Json::Bool(true)),
            Some(b'f') => self.literal("false", Json::Bool(false)),
            Some(b'n') => self.literal("null", Json::Null),
            Some(c) if c == b'-' || c.is_ascii_digit() => self.number(),
            Some(_) => Err(JErr::parse(format!("unexpected {}", self.describe()), self.pos)),
        }
    }

    fn literal(&mut self, word: &str, v: Json) -> Result<Json, JErr> {
        if self.b[self.pos..].starts_with(word.as_bytes()) {
            self.pos += word.len();
            Ok(v)
        } else {
            Err(JErr::parse(
                format!("invalid literal — expected '{}' found {}", word, self.describe()),
                self.pos,
            ))
        }
    }

    fn object(&mut self, depth: u32) -> Result<Json, JErr> {
        self.expect(b'{')?;
        let mut pairs: Vec<(String, Json)> = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b'}') {
            self.pos += 1;
            return Ok(Json::Obj(pairs));
        }
        loop {
            self.skip_ws();
            let key = self.string()?;
            self.skip_ws();
            self.expect(b':')?;
            self.skip_ws();
            let val = self.value(depth + 1)?;
            if pairs.iter().any(|(k, _)| *k == key) {
                return Err(JErr::parse(
                    format!(
                        "duplicate key {:?} — a machine-written contract does not repeat keys",
                        key
                    ),
                    self.pos,
                ));
            }
            pairs.push((key, val));
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(Json::Obj(pairs));
                }
                _ => {
                    return Err(JErr::parse(
                        format!("expected ',' or '}}' found {}", self.describe()),
                        self.pos,
                    ))
                }
            }
        }
    }

    fn array(&mut self, depth: u32) -> Result<Json, JErr> {
        self.expect(b'[')?;
        let mut items = Vec::new();
        self.skip_ws();
        if self.peek() == Some(b']') {
            self.pos += 1;
            return Ok(Json::Arr(items));
        }
        loop {
            self.skip_ws();
            items.push(self.value(depth + 1)?);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    return Ok(Json::Arr(items));
                }
                _ => {
                    return Err(JErr::parse(
                        format!("expected ',' or ']' found {}", self.describe()),
                        self.pos,
                    ))
                }
            }
        }
    }

    /// A string with escape decoding. The input is &str (already valid
    /// UTF-8); only \uXXXX escapes can produce non-ASCII, decoded with
    /// surrogate-pair joining; lone surrogates are refused (serde_json
    /// refuses them too).
    fn string(&mut self) -> Result<String, JErr> {
        let start = self.pos;
        self.expect(b'"')?;
        let mut out = String::new();
        loop {
            match self.peek() {
                None => return Err(JErr::parse("unterminated string", start)),
                Some(b'"') => {
                    self.pos += 1;
                    return Ok(out);
                }
                Some(b'\\') => {
                    self.pos += 1;
                    let esc = self
                        .peek()
                        .ok_or_else(|| JErr::parse("unterminated escape", self.pos))?;
                    self.pos += 1;
                    match esc {
                        b'"' => out.push('"'),
                        b'\\' => out.push('\\'),
                        b'/' => out.push('/'),
                        b'b' => out.push('\u{0008}'),
                        b'f' => out.push('\u{000C}'),
                        b'n' => out.push('\n'),
                        b'r' => out.push('\r'),
                        b't' => out.push('\t'),
                        b'u' => {
                            let hi = self.hex4()?;
                            let cp = if (0xD800..0xDC00).contains(&hi) {
                                // high surrogate — must be followed by \uXXXX low
                                if self.peek() != Some(b'\\') {
                                    return Err(JErr::parse(
                                        "lone high surrogate in \\u escape",
                                        self.pos,
                                    ));
                                }
                                self.pos += 1;
                                if self.peek() != Some(b'u') {
                                    return Err(JErr::parse(
                                        "lone high surrogate in \\u escape",
                                        self.pos,
                                    ));
                                }
                                self.pos += 1;
                                let lo = self.hex4()?;
                                if !(0xDC00..0xE000).contains(&lo) {
                                    return Err(JErr::parse(
                                        "invalid low surrogate in \\u escape",
                                        self.pos,
                                    ));
                                }
                                0x10000 + ((hi - 0xD800) << 10) + (lo - 0xDC00)
                            } else if (0xDC00..0xE000).contains(&hi) {
                                return Err(JErr::parse(
                                    "lone low surrogate in \\u escape",
                                    self.pos,
                                ));
                            } else {
                                hi
                            };
                            out.push(char::from_u32(cp).ok_or_else(|| {
                                JErr::parse("invalid codepoint in \\u escape", self.pos)
                            })?);
                        }
                        _ => {
                            return Err(JErr::parse(
                                format!("invalid escape '\\{}'", esc as char),
                                self.pos - 1,
                            ))
                        }
                    }
                }
                Some(c) if c < 0x20 => {
                    return Err(JErr::parse(
                        format!("raw control byte 0x{:02x} inside a string", c),
                        self.pos,
                    ))
                }
                Some(_) => {
                    // copy one UTF-8 scalar run verbatim (input is &str)
                    let s = &self.b[self.pos..];
                    let len = utf8_len(s[0]).min(s.len());
                    let chunk = std::str::from_utf8(&s[..len])
                        .map_err(|_| JErr::parse("invalid UTF-8 in input", self.pos))?;
                    out.push_str(chunk);
                    self.pos += len;
                }
            }
        }
    }

    fn hex4(&mut self) -> Result<u32, JErr> {
        if self.pos + 4 > self.b.len() {
            return Err(JErr::parse("truncated \\u escape", self.pos));
        }
        let mut v = 0u32;
        for _ in 0..4 {
            let c = self.b[self.pos];
            let d = match c {
                b'0'..=b'9' => (c - b'0') as u32,
                b'a'..=b'f' => (c - b'a' + 10) as u32,
                b'A'..=b'F' => (c - b'A' + 10) as u32,
                _ => return Err(JErr::parse("invalid hex digit in \\u escape", self.pos)),
            };
            v = v * 16 + d;
            self.pos += 1;
        }
        Ok(v)
    }

    /// A number literal. Integer text that fits i64 → Json::Int. Anything
    /// with a fraction/exponent → Json::Float. Out-of-plane integers are a
    /// REFUSAL (no silent float demotion — every integer field in the job
    /// contract is ≤ u32 and the widest legal integer is i64); floats that
    /// overflow to infinity are a refusal too.
    fn number(&mut self) -> Result<Json, JErr> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        // integer part: 0 | [1-9][0-9]*
        match self.peek() {
            Some(b'0') => self.pos += 1,
            Some(c) if c.is_ascii_digit() => {
                while matches!(self.peek(), Some(c) if c.is_ascii_digit()) {
                    self.pos += 1;
                }
            }
            _ => {
                return Err(JErr::parse(
                    format!("invalid number — {}", self.describe()),
                    self.pos,
                ))
            }
        }
        let mut is_float = false;
        if self.peek() == Some(b'.') {
            is_float = true;
            self.pos += 1;
            if !matches!(self.peek(), Some(c) if c.is_ascii_digit()) {
                return Err(JErr::parse("digit expected after '.'", self.pos));
            }
            while matches!(self.peek(), Some(c) if c.is_ascii_digit()) {
                self.pos += 1;
            }
        }
        if matches!(self.peek(), Some(b'e') | Some(b'E')) {
            is_float = true;
            self.pos += 1;
            if matches!(self.peek(), Some(b'+') | Some(b'-')) {
                self.pos += 1;
            }
            if !matches!(self.peek(), Some(c) if c.is_ascii_digit()) {
                return Err(JErr::parse("digit expected after exponent", self.pos));
            }
            while matches!(self.peek(), Some(c) if c.is_ascii_digit()) {
                self.pos += 1;
            }
        }
        let text = std::str::from_utf8(&self.b[start..self.pos]).unwrap();
        if !is_float {
            if let Ok(i) = text.parse::<i64>() {
                return Ok(Json::Int(i));
            }
            return Err(JErr::parse(
                format!(
                    "integer literal {} exceeds the i64 plane — the job contract has no field for it",
                    text
                ),
                start,
            ));
        }
        let f: f64 = text
            .parse()
            .map_err(|_| JErr::parse(format!("invalid number literal {}", text), start))?;
        if f.is_infinite() {
            return Err(JErr::parse(
                format!("number literal {} overflows the f64 plane", text),
                start,
            ));
        }
        Ok(Json::Float(f))
    }
}

/// length in bytes of the UTF-8 scalar starting with byte `b0`
fn utf8_len(b0: u8) -> usize {
    match b0 {
        0x00..=0x7F => 1,
        0xC0..=0xDF => 2,
        0xE0..=0xEF => 3,
        _ => 4,
    }
}

/* ------------------------------------------------------------------ */
/* the writer                                                          */
/* ------------------------------------------------------------------ */

/// Buffered emission. `pretty` reproduces serde_json's to_string_pretty
/// shape exactly (2-space indent, `"key": value`, empty containers stay
/// on one line) so byte-diffing old and new engines' outputs is honest.
///
/// Member discipline: the emitter opens a container (begin_obj/begin_arr),
/// then for each member either calls `obj_key` (which handles the leading
/// comma, the newline+indent, and the `": "`) or `arr_sep` between items,
/// then closes with end_obj/end_arr (which handle the closing newline).
pub struct Writer {
    pub buf: String,
    pretty: bool,
    /// one entry per open container — "any member emitted yet?"
    opened: Vec<bool>,
}

impl Writer {
    pub fn compact() -> Writer {
        Writer { buf: String::new(), pretty: false, opened: Vec::new() }
    }
    pub fn pretty() -> Writer {
        Writer { buf: String::new(), pretty: true, opened: Vec::new() }
    }
    pub fn into_string(self) -> String {
        self.buf
    }

    /// newline + indentation for a container's members at `depth`
    /// (the container itself sits at `depth`, its members at `depth + 1`)
    fn nl(&mut self, depth: u16) {
        if self.pretty {
            self.buf.push('\n');
            for _ in 0..(depth as usize + 1) * 2 {
                self.buf.push(' ');
            }
        }
    }

    /// closing newline+indent for a non-empty container sitting at `depth`
    fn nl_close(&mut self, depth: u16) {
        if self.pretty {
            self.buf.push('\n');
            for _ in 0..depth as usize * 2 {
                self.buf.push(' ');
            }
        }
    }

    pub fn str_val(&mut self, s: &str) {
        self.buf.push('"');
        for c in s.chars() {
            match c {
                '"' => self.buf.push_str("\\\""),
                '\\' => self.buf.push_str("\\\\"),
                '\n' => self.buf.push_str("\\n"),
                '\r' => self.buf.push_str("\\r"),
                '\t' => self.buf.push_str("\\t"),
                '\u{0008}' => self.buf.push_str("\\b"),
                '\u{000C}' => self.buf.push_str("\\f"),
                c if (c as u32) < 0x20 => {
                    self.buf.push_str(&format!("\\u{:04x}", c as u32));
                }
                c => self.buf.push(c),
            }
        }
        self.buf.push('"');
    }

    pub fn u32_val(&mut self, v: u32) {
        self.buf.push_str(&v.to_string());
    }
    pub fn u64_val(&mut self, v: u64) {
        self.buf.push_str(&v.to_string());
    }
    pub fn bool_val(&mut self, v: bool) {
        self.buf.push_str(if v { "true" } else { "false" });
    }
    pub fn usize_val(&mut self, v: usize) {
        self.buf.push_str(&v.to_string());
    }
    pub fn i64_val(&mut self, v: i64) {
        self.buf.push_str(&v.to_string());
    }

    /// f64 emission, serde_json (ryu) parity across the stats plane:
    /// wall milliseconds in [0, 2^53) with fractional digits. Rust's
    /// Display is already shortest-round-trip; the one divergence class
    /// is integral values (ryu writes `926.0`, Display writes `926`) —
    /// fixed here. Non-finite → `null` (serde_json's choice). Beyond the
    /// plane (≥ 1e16) the contract is VALUE parity: both spellings parse
    /// to the same f64.
    pub fn f64_val(&mut self, v: f64) {
        if v.is_finite() {
            if v.fract() == 0.0 && v.abs() < 1e16 {
                self.buf.push_str(&format!("{:.1}", v));
            } else {
                self.buf.push_str(&format!("{}", v));
            }
        } else {
            self.buf.push_str("null");
        }
    }

    /// begin an object sitting at `depth`
    pub fn begin_obj(&mut self, _depth: u16) {
        self.buf.push('{');
        self.opened.push(false);
    }
    pub fn end_obj(&mut self, depth: u16) {
        let opened = self.opened.pop().unwrap_or(false);
        if opened {
            self.nl_close(depth);
        }
        self.buf.push('}');
    }
    /// begin an array sitting at `depth`
    pub fn begin_arr(&mut self, _depth: u16) {
        self.buf.push('[');
        self.opened.push(false);
    }
    pub fn end_arr(&mut self, depth: u16) {
        let opened = self.opened.pop().unwrap_or(false);
        if opened {
            self.nl_close(depth);
        }
        self.buf.push(']');
    }
    /// a member key inside the object opened at `depth` — handles the
    /// leading comma, the newline+indent, and the `": "`
    pub fn obj_key(&mut self, k: &str, depth: u16) {
        if self.opened.last().copied().unwrap_or(false) {
            self.buf.push(',');
        }
        if let Some(slot) = self.opened.last_mut() {
            *slot = true;
        }
        self.nl(depth);
        self.str_val(k);
        self.buf.push(':');
        if self.pretty {
            self.buf.push(' ');
        }
    }
    /// a separator between array items inside the array opened at `depth`
    pub fn arr_sep(&mut self, depth: u16) {
        if self.opened.last().copied().unwrap_or(false) {
            self.buf.push(',');
        }
        if let Some(slot) = self.opened.last_mut() {
            *slot = true;
        }
        self.nl(depth);
    }
}

/// Types the job/result schema knows how to emit. One method, declaration
/// field order, skip semantics matching the old serde attributes.
pub trait Emit {
    fn emit(&self, w: &mut Writer, depth: u16);
}

/// Emit any schema value compact (the old to_string).
pub fn to_string<T: Emit + ?Sized>(v: &T) -> String {
    let mut w = Writer::compact();
    v.emit(&mut w, 0);
    w.into_string()
}

/// Emit any schema value pretty (the old to_string_pretty).
pub fn to_string_pretty<T: Emit + ?Sized>(v: &T) -> String {
    let mut w = Writer::pretty();
    v.emit(&mut w, 0);
    w.into_string()
}

/// sequences of schema values emit as bare arrays (the old
/// serde_json::to_string(&vec) sites: the selftest's determinism diffs,
/// the --rules-out file)
impl<T: Emit> Emit for [T] {
    fn emit(&self, w: &mut Writer, depth: u16) {
        w.begin_arr(depth);
        for item in self {
            w.arr_sep(depth);
            item.emit(w, depth + 1);
        }
        w.end_arr(depth);
    }
}

impl<T: Emit> Emit for Vec<T> {
    fn emit(&self, w: &mut Writer, depth: u16) {
        self.as_slice().emit(w, depth)
    }
}

/// Option emits as the value, or null (the old serde Option semantics —
/// the selftest's Option<Node> determinism diff)
impl<T: Emit> Emit for Option<T> {
    fn emit(&self, w: &mut Writer, depth: u16) {
        match self {
            Some(v) => v.emit(w, depth),
            None => w.buf.push_str("null"),
        }
    }
}

/// bare strings emit as JSON string literals (the witness tuple/outs rows)
impl Emit for String {
    fn emit(&self, w: &mut Writer, depth: u16) {
        self.as_str().emit(w, depth)
    }
}

impl Emit for str {
    fn emit(&self, w: &mut Writer, _depth: u16) {
        w.str_val(self)
    }
}

/// Emit a bare &str as a JSON string literal.
pub fn quote(s: &str) -> String {
    let mut w = Writer::compact();
    w.str_val(s);
    w.into_string()
}

/* ------------------------------------------------------------------ */
/* schema-side decode helpers                                          */
/* ------------------------------------------------------------------ */

/// the key path being decoded — materialized into a string only on error
#[derive(Default)]
pub struct Path {
    segs: Vec<Seg>,
}

enum Seg {
    Key(&'static str),
    Idx(usize),
}

impl Path {
    pub fn new() -> Path {
        Path { segs: Vec::new() }
    }
    pub fn push_key(&mut self, k: &'static str) {
        self.segs.push(Seg::Key(k));
    }
    pub fn push_idx(&mut self, i: usize) {
        self.segs.push(Seg::Idx(i));
    }
    pub fn pop(&mut self) {
        self.segs.pop();
    }
    pub fn err(&self, msg: impl Into<String>) -> JErr {
        let mut s = String::new();
        for seg in &self.segs {
            match seg {
                Seg::Key(k) => {
                    if !s.is_empty() {
                        s.push('.');
                    }
                    s.push_str(k);
                }
                Seg::Idx(i) => {
                    s.push_str(&format!("[{}]", i));
                }
            }
        }
        JErr::schema(s, msg)
    }
}

/// Decompose an object against its known key set: one pass, unknown keys
/// refused, duplicate keys refused (the scanner already refuses them; the
/// second check keeps this helper self-contained), absent keys → None.
pub fn obj_fields<'a>(
    v: &'a Json,
    keys: &[&'static str],
    p: &Path,
) -> Result<Vec<Option<&'a Json>>, JErr> {
    let pairs = match v {
        Json::Obj(pairs) => pairs,
        other => return Err(p.err(format!("expected an object (found {})", other.kind()))),
    };
    let mut slots: Vec<Option<&Json>> = vec![None; keys.len()];
    for (k, val) in pairs {
        match keys.iter().position(|known| known == k) {
            Some(i) => {
                if slots[i].is_some() {
                    return Err(p.err(format!("duplicate key {:?}", k)));
                }
                slots[i] = Some(val);
            }
            None => {
                return Err(p.err(format!(
                    "unknown field {:?} — the contract is closed (known: {})",
                    k,
                    keys.join(", ")
                )))
            }
        }
    }
    Ok(slots)
}

/// require a string field's slot
pub fn req_str<'a>(
    slots: &[Option<&'a Json>],
    i: usize,
    key: &'static str,
    p: &Path,
) -> Result<&'a str, JErr> {
    slots[i]
        .and_then(|v| v.as_str())
        .ok_or_else(|| p.err(format!("expected string field {:?}", key)))
}

/// require an integer field's slot (floats refused — the plane is integers)
pub fn req_u32(slots: &[Option<&Json>], i: usize, key: &str, p: &Path) -> Result<u32, JErr> {
    match slots[i] {
        Some(Json::Int(v)) if *v >= 0 && *v <= u32::MAX as i64 => Ok(*v as u32),
        Some(Json::Int(v)) => Err(p.err(format!("field {:?} = {} out of the u32 range", key, v))),
        Some(other) => Err(p.err(format!(
            "field {:?} must be an integer (found {})",
            key,
            other.kind()
        ))),
        None => Err(p.err(format!("missing required field {:?}", key))),
    }
}

pub fn opt_bool(slots: &[Option<&Json>], i: usize, key: &str, p: &Path) -> Result<bool, JErr> {
    match slots[i] {
        None => Ok(false),
        Some(Json::Bool(b)) => Ok(*b),
        Some(other) => Err(p.err(format!(
            "field {:?} must be a bool (found {})",
            key,
            other.kind()
        ))),
    }
}
