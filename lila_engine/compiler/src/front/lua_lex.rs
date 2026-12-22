//! Lua 5.4 subset lexer (Slice 15a). Every rejection is a named E_LUA_* error
//! with a 1-based line and column.

#[derive(Clone, Debug, PartialEq)]
pub enum LTok {
    Ident(String),
    Num(f32),
    Str(String),
    Kw(&'static str),
    Sym(&'static str),
    Eof,
}

#[derive(Clone, Debug)]
pub struct Token {
    pub tok: LTok,
    pub line: u32,
    pub col: u32,
}

pub fn lerr(code: &str, line: u32, col: u32, msg: impl Into<String>) -> String {
    format!("E_LUA_{}:{}:{}: {}", code, line, col, msg.into())
}

const KWS: &[&str] = &[
    "and", "break", "do", "else", "elseif", "end", "false", "for", "function",
    "goto", "if", "in", "local", "nil", "not", "or", "repeat", "return",
    "then", "true", "until", "while",
];

pub fn lex(src: &str) -> Result<Vec<Token>, String> {
    let b = src.as_bytes();
    let mut i = 0usize;
    let mut line = 1u32;
    let mut line_start = 0usize;
    let mut out = Vec::new();
    let pos = |i: usize, line: u32, ls: usize| (line, (i - ls + 1) as u32);
    while i < b.len() {
        let c = b[i];
        if c == b'\n' {
            i += 1;
            line += 1;
            line_start = i;
            continue;
        }
        if c == b' ' || c == b'\t' || c == b'\r' {
            i += 1;
            continue;
        }
        // comments
        if c == b'-' && i + 1 < b.len() && b[i + 1] == b'-' {
            i += 2;
            if i + 1 < b.len() && b[i] == b'[' && b[i + 1] == b'[' {
                i += 2;
                while i + 1 < b.len() && !(b[i] == b']' && b[i + 1] == b']') {
                    if b[i] == b'\n' { line += 1; line_start = i + 1; }
                    i += 1;
                }
                if i + 1 >= b.len() {
                    let (l, cc) = pos(i, line, line_start);
                    return Err(lerr("LEX", l, cc, "unterminated block comment"));
                }
                i += 2;
            } else {
                while i < b.len() && b[i] != b'\n' { i += 1; }
            }
            continue;
        }
        let (l, cc) = pos(i, line, line_start);
        // numbers
        if c.is_ascii_digit() || (c == b'.' && i + 1 < b.len() && b[i + 1].is_ascii_digit()) {
            let start = i;
            if c == b'0' && i + 1 < b.len() && (b[i + 1] == b'x' || b[i + 1] == b'X') {
                i += 2;
                let hs = i;
                while i < b.len() && b[i].is_ascii_hexdigit() { i += 1; }
                if i == hs {
                    return Err(lerr("LEX", l, cc, "hex number has no digits"));
                }
                let s = std::str::from_utf8(&b[hs..i]).unwrap_or("");
                let v = u64::from_str_radix(s, 16)
                    .map_err(|_| lerr("LEX", l, cc, "bad hex number"))?;
                out.push(Token { tok: LTok::Num(v as f32), line: l, col: cc });
                continue;
            }
            let mut seen_dot = false;
            let mut seen_exp = false;
            while i < b.len() {
                let d = b[i];
                if d.is_ascii_digit() {
                    i += 1;
                } else if d == b'.' && !seen_dot && !seen_exp {
                    seen_dot = true;
                    i += 1;
                } else if (d == b'e' || d == b'E') && !seen_exp {
                    seen_exp = true;
                    i += 1;
                    if i < b.len() && (b[i] == b'+' || b[i] == b'-') { i += 1; }
                } else {
                    break;
                }
            }
            let s = std::str::from_utf8(&b[start..i]).unwrap_or("");
            let v: f32 = s.parse().map_err(|_| lerr("LEX", l, cc, format!("bad number '{}'", s)))?;
            out.push(Token { tok: LTok::Num(v), line: l, col: cc });
            continue;
        }
        // identifiers / keywords
        if c.is_ascii_alphabetic() || c == b'_' {
            let start = i;
            i += 1;
            while i < b.len() && (b[i].is_ascii_alphanumeric() || b[i] == b'_') { i += 1; }
            let s = std::str::from_utf8(&b[start..i]).unwrap_or("").to_string();
            if let Some(k) = KWS.iter().find(|k| **k == s) {
                out.push(Token { tok: LTok::Kw(k), line: l, col: cc });
            } else {
                out.push(Token { tok: LTok::Ident(s), line: l, col: cc });
            }
            continue;
        }
        // short strings
        if c == b'"' || c == b'\'' {
            let quote = c;
            i += 1;
            let mut s = String::new();
            let mut closed = false;
            while i < b.len() {
                let d = b[i];
                if d == quote {
                    i += 1;
                    closed = true;
                    break;
                }
                if d == b'\n' || d == b'\r' {
                    return Err(lerr("LEX", l, cc, "unterminated string literal"));
                }
                if d == b'\\' {
                    i += 1;
                    if i >= b.len() {
                        return Err(lerr("LEX", l, cc, "bad escape at end of string"));
                    }
                    let e = b[i];
                    i += 1;
                    match e {
                        b'n' => s.push('\n'),
                        b't' => s.push('\t'),
                        b'r' => s.push('\r'),
                        b'\\' => s.push('\\'),
                        b'"' => s.push('"'),
                        b'\'' => s.push('\''),
                        b'0' => s.push('\0'),
                        other => return Err(lerr("LEX", l, cc, format!("unsupported string escape \\{}", other as char))),
                    }
                    continue;
                }
                s.push(d as char);
                i += 1;
            }
            if !closed {
                return Err(lerr("LEX", l, cc, "unterminated string literal"));
            }
            out.push(Token { tok: LTok::Str(s), line: l, col: cc });
            continue;
        }
        // long string [[...]]
        if c == b'[' && i + 1 < b.len() && b[i + 1] == b'[' {
            i += 2;
            let mut s = String::new();
            let mut closed = false;
            while i + 1 < b.len() {
                if b[i] == b']' && b[i + 1] == b']' {
                    i += 2;
                    closed = true;
                    break;
                }
                if b[i] == b'\n' { line += 1; line_start = i + 1; }
                s.push(b[i] as char);
                i += 1;
            }
            if !closed {
                return Err(lerr("LEX", l, cc, "unterminated long string"));
            }
            out.push(Token { tok: LTok::Str(s), line: l, col: cc });
            continue;
        }
        // symbols (longest first)
        let rest = &src[i..];
        let syms: &[&str] = &[
            "...", "..", "//", "==", "~=", "<=", ">=", "<<", ">>", "::",
            "+", "-", "*", "/", "%", "^", "#", "(", ")", "{", "}", "[", "]",
            ";", ":", ",", ".", "<", ">", "=",
        ];
        let mut hit = None;
        for s in syms {
            if rest.starts_with(s) { hit = Some(*s); break; }
        }
        if let Some(s) = hit {
            if s == "..." {
                return Err(lerr("UNSUPPORTED_VARARG", l, cc, "varargs (...) are not in the Lua subset"));
            }
            i += s.len();
            out.push(Token { tok: LTok::Sym(s), line: l, col: cc });
            continue;
        }
        if c == b'&' || c == b'|' || c == b'~' {
            return Err(lerr("UNSUPPORTED_BITWISE", l, cc, "bitwise operators are not in the Lua subset"));
        }
        return Err(lerr("LEX", l, cc, format!("unexpected character '{}'", c as char)));
    }
    let (l, cc) = pos(i, line, line_start);
    out.push(Token { tok: LTok::Eof, line: l, col: cc });
    Ok(out)
}
