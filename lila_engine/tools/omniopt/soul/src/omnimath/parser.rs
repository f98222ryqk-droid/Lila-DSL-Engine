//! OmniMath·parser — C-like front end (the Rust port of `parser.py`).
//!
//! Grammar (left-associative binary ops, C precedence):
//!
//! ```text
//! program := ('let' IDENT '=' expr ';')* ('ret'|'return') expr [';']
//!     expr    := lor ('?' expr ':' expr)?
//!     lor     := land ('||' land)*
//!     land    := cmp ('&&' cmp)*
//!     cmp     := add (('=='|'!='|'<'|'<='|'>'|'>=') add)?
//!     add     := mul (('+'|'-') mul)*
//!     mul     := unary (('*'|'/') unary)*
//!     unary   := ('-') unary | primary
//!     primary := NUM | IDENT | IDENT '(' expr (',' expr)* ')' | '(' expr ')'
//! ```
//!
//! Builtins: sqrt abs min max copysign.
//! Numeric literals are decimal (or hex-float); they are rounded to the
//! nearest binary32 value exactly like a compiler would — via the EXACT
//! decimal rational, round-half-even (never through f64).

use super::ast::{BinOp, CmpOp, Let, Node, Program, UnOp};
use super::big::{BigInt, Frac};
use super::f32 as F;

#[derive(Clone, Debug, PartialEq)]
enum Tok {
    Num(String),
    Id(String),
    Op(String),
    Eof,
}

fn tokenize(src: &str) -> Result<Vec<Tok>, String> {
    let b: Vec<char> = src.chars().collect();
    let (mut i, n) = (0usize, b.len());
    let mut toks = Vec::new();
    while i < n {
        let c = b[i];
        if c.is_whitespace() {
            i += 1;
            continue;
        }
        if b.get(i) == Some(&'/') && b.get(i + 1) == Some(&'/') {
            while i < n && b[i] != '\n' {
                i += 1;
            }
            continue;
        }
        if b.get(i) == Some(&'/') && b.get(i + 1) == Some(&'*') {
            let mut j = i + 2;
            let mut closed = false;
            while j + 1 < n {
                if b[j] == '*' && b[j + 1] == '/' {
                    i = j + 2;
                    closed = true;
                    break;
                }
                j += 1;
            }
            if !closed {
                return Err("unterminated block comment".into());
            }
            continue;
        }
        // numbers (incl. leading '.'), with optional trailing f/F suffix
        if c.is_ascii_digit() || (c == '.' && b.get(i + 1).map(|c| c.is_ascii_digit()).unwrap_or(false)) {
            let mut j = i;
            let (mut seen_dot, mut seen_e) = (false, false);
            while j < n {
                let ch = b[j];
                if ch.is_ascii_digit() {
                    j += 1;
                } else if ch == '.' && !seen_dot && !seen_e {
                    seen_dot = true;
                    j += 1;
                } else if (ch == 'e' || ch == 'E')
                    && !seen_e
                    && j + 1 < n
                    && (b[j + 1].is_ascii_digit() || b[j + 1] == '+' || b[j + 1] == '-')
                {
                    seen_e = true;
                    j += if b[j + 1] == '+' || b[j + 1] == '-' { 2 } else { 1 };
                } else {
                    break;
                }
            }
            if j < n && (b[j] == 'f' || b[j] == 'F') {
                j += 1;
            }
            toks.push(Tok::Num(b[i..j].iter().collect()));
            i = j;
            continue;
        }
        if c.is_ascii_alphabetic() || c == '_' {
            let mut j = i;
            while j < n && (b[j].is_ascii_alphanumeric() || b[j] == '_') {
                j += 1;
            }
            toks.push(Tok::Id(b[i..j].iter().collect()));
            i = j;
            continue;
        }
        // operators, multi-char first
        let mut matched = false;
        for op in [
            "&&", "||", "==", "!=", "<=", ">=", "?", ":", ";", ",", "(", ")",
            "+", "-", "*", "/", "<", ">", "=",
        ] {
            let oc: Vec<char> = op.chars().collect();
            if i + oc.len() <= n && b[i..i + oc.len()] == oc[..] {
                toks.push(Tok::Op(op.to_string()));
                i += oc.len();
                matched = true;
                break;
            }
        }
        if !matched {
            return Err(format!("unexpected character {c:?} at {i}"));
        }
    }
    toks.push(Tok::Eof);
    Ok(toks)
}

const BUILTINS: [&str; 5] = ["sqrt", "abs", "min", "max", "copysign"];

struct Parser {
    toks: Vec<Tok>,
    i: usize,
}

impl Parser {
    fn peek(&self) -> &Tok {
        self.toks.get(self.i).unwrap_or(&Tok::Eof)
    }

    fn next(&mut self) -> Tok {
        let t = self.peek().clone();
        self.i += 1;
        t
    }

    fn expect_op(&mut self, val: &str) -> Result<(), String> {
        match self.next() {
            Tok::Op(v) if v == val => Ok(()),
            other => Err(format!("expected {val:?}, got {other:?}")),
        }
    }

    fn expect_id(&mut self) -> Result<String, String> {
        match self.next() {
            Tok::Id(v) => Ok(v),
            other => Err(format!("expected identifier, got {other:?}")),
        }
    }

    fn at_op(&self, ops: &[&str]) -> Option<String> {
        if let Tok::Op(v) = self.peek() {
            if ops.contains(&v.as_str()) {
                return Some(v.clone());
            }
        }
        None
    }

    fn program(&mut self) -> Result<Program, String> {
        let mut lets = Vec::new();
        loop {
            match self.peek().clone() {
                Tok::Id(v) if v == "let" => {
                    self.next();
                    let name = self.expect_id()?;
                    self.expect_op("=")?;
                    let e = self.expr()?;
                    self.expect_op(";")?;
                    lets.push(Let { name, expr: e });
                }
                Tok::Id(v) if v == "ret" || v == "return" => {
                    self.next();
                    let ret = self.expr()?;
                    if self.at_op(&[";"]).is_some() {
                        self.next();
                    }
                    return Ok(Program { lets, ret });
                }
                Tok::Eof => return Err("program needs a 'ret <expr>' tail".into()),
                Tok::Id(v) => return Err(format!("expected 'let' or 'ret', got {v:?}")),
                other => return Err(format!("expected 'let' or 'ret', got {other:?}")),
            }
        }
    }

    fn expr(&mut self) -> Result<Node, String> {
        let c = self.lor()?;
        if self.at_op(&["?"]).is_some() {
            self.next();
            let t = self.expr()?;
            self.expect_op(":")?;
            let e = self.expr()?;
            return Ok(Node::Sel(Box::new(c), Box::new(t), Box::new(e)));
        }
        Ok(c)
    }

    fn lor(&mut self) -> Result<Node, String> {
        let mut a = self.land()?;
        while self.at_op(&["||"]).is_some() {
            self.next();
            a = Node::Or(Box::new(a), Box::new(self.land()?));
        }
        Ok(a)
    }

    fn land(&mut self) -> Result<Node, String> {
        let mut a = self.cmp()?;
        while self.at_op(&["&&"]).is_some() {
            self.next();
            a = Node::And(Box::new(a), Box::new(self.cmp()?));
        }
        Ok(a)
    }

    fn cmp(&mut self) -> Result<Node, String> {
        let a = self.add()?;
        let op = self.at_op(&["==", "!=", "<=", ">=", "<", ">"]);
        if let Some(v) = op {
            self.next();
            let cop = match v.as_str() {
                "==" => CmpOp::Eq,
                "!=" => CmpOp::Ne,
                "<=" => CmpOp::Le,
                ">=" => CmpOp::Ge,
                "<" => CmpOp::Lt,
                _ => CmpOp::Gt,
            };
            return Ok(Node::Cmp(cop, Box::new(a), Box::new(self.add()?)));
        }
        Ok(a)
    }

    fn add(&mut self) -> Result<Node, String> {
        let mut a = self.mul()?;
        loop {
            let op = self.at_op(&["+", "-"]);
            let bin = match op.as_deref() {
                Some("+") => BinOp::Add,
                Some("-") => BinOp::Sub,
                _ => return Ok(a),
            };
            self.next();
            a = Node::Bin(bin, Box::new(a), Box::new(self.mul()?));
        }
    }

    fn mul(&mut self) -> Result<Node, String> {
        let mut a = self.unary()?;
        loop {
            let op = self.at_op(&["*", "/"]);
            let bin = match op.as_deref() {
                Some("*") => BinOp::Mul,
                Some("/") => BinOp::Div,
                _ => return Ok(a),
            };
            self.next();
            a = Node::Bin(bin, Box::new(a), Box::new(self.unary()?));
        }
    }

    fn unary(&mut self) -> Result<Node, String> {
        if self.at_op(&["-"]).is_some() {
            self.next();
            return Ok(Node::Un(UnOp::Neg, Box::new(self.unary()?)));
        }
        self.primary()
    }

    fn primary(&mut self) -> Result<Node, String> {
        match self.next() {
            Tok::Num(text) => Ok(Node::constant(parse_num(&text)?)),
            Tok::Id(v) => {
                if BUILTINS.contains(&v.as_str()) {
                    self.expect_op("(")?;
                    let mut args = vec![self.expr()?];
                    while self.at_op(&[","]).is_some() {
                        self.next();
                        args.push(self.expr()?);
                    }
                    self.expect_op(")")?;
                    if v == "sqrt" || v == "abs" {
                        if args.len() != 1 {
                            return Err(format!("{v} takes 1 arg"));
                        }
                        let a = args.pop().unwrap();
                        return Ok(Node::Un(
                            if v == "sqrt" { UnOp::Sqrt } else { UnOp::Abs },
                            Box::new(a),
                        ));
                    }
                    if args.len() != 2 {
                        return Err(format!("{v} takes 2 args"));
                    }
                    let b = args.pop().unwrap();
                    let a = args.pop().unwrap();
                    let op = match v.as_str() {
                        "min" => BinOp::Min,
                        "max" => BinOp::Max,
                        _ => BinOp::Copysign,
                    };
                    return Ok(Node::Bin(op, Box::new(a), Box::new(b)));
                }
                if self.at_op(&["("]).is_some() {
                    return Err(format!("unknown function {v:?}"));
                }
                Ok(Node::Var(v))
            }
            Tok::Op(ref v) if v == "(" => {
                let e = self.expr()?;
                self.expect_op(")")?;
                Ok(e)
            }
            other => Err(format!("unexpected token {other:?}")),
        }
    }
}

/// decimal (or hex-float) literal → exact rational → correctly-rounded f32
pub fn parse_num(text: &str) -> Result<f64, String> {
    let t = text.trim_end_matches(|c| c == 'f' || c == 'F');
    if t.starts_with("0x") || t.starts_with("0X") {
        return hex_frac(t).map(|fr| F::round_f32(&fr));
    }
    // exact decimal: intpart[.fracpart][eE±exp]
    let (mant, exp) = match t.split_once(['e', 'E']) {
        Some((m, e)) => (m, e.parse::<i64>().map_err(|_| format!("bad exponent {e:?}"))?),
        None => (t, 0i64),
    };
    let (int_part, frac_part) = match mant.split_once('.') {
        Some((a, b)) => (a, b),
        None => (mant, ""),
    };
    let int_digits = if int_part.is_empty() { "0" } else { int_part };
    if !int_digits.chars().all(|c| c.is_ascii_digit())
        || !frac_part.chars().all(|c| c.is_ascii_digit())
    {
        return Err(format!("bad numeric literal {text:?}"));
    }
    let joined = format!("{int_digits}{frac_part}");
    let mut num = BigInt::parse_decimal(&joined)
        .ok_or_else(|| format!("bad numeric literal {text:?}"))?;
    let mut den = BigInt::pow2(0); // 1
    if exp > 0 {
        num = num.mul(&pow10(exp as usize));
    } else if exp < 0 {
        den = den.mul(&pow10((-exp) as usize));
    }
    if !frac_part.is_empty() {
        den = den.mul(&pow10(frac_part.len()));
    }
    let fr = Frac::new(num, den);
    Ok(F::round_f32(&fr))
}

fn pow10(k: usize) -> BigInt {
    let mut v = BigInt::from_i64(1);
    let ten = BigInt::from_i64(10);
    for _ in 0..k {
        v = v.mul(&ten);
    }
    v
}

/// C-style hex float: [+-]0x h.hhh p±d → exact rational
fn hex_frac(t: &str) -> Result<Frac, String> {
    let body = t.trim_start_matches(['+', '-']);
    let hexs = body
        .strip_prefix("0x")
        .or_else(|| body.strip_prefix("0X"))
        .ok_or_else(|| format!("bad hex literal {t:?}"))?;
    let (mant, exp) = match hexs.split_once(['p', 'P']) {
        Some((m, e)) => (
            m,
            e.parse::<i64>().map_err(|_| format!("bad hex exponent {e:?}"))?,
        ),
        None => (hexs, 0i64),
    };
    let (int_part, frac_part) = match mant.split_once('.') {
        Some((a, b)) => (a, b),
        None => (mant, ""),
    };
    let int_digits = if int_part.is_empty() { "0" } else { int_part };
    if int_digits.is_empty() && frac_part.is_empty() {
        return Err(format!("bad hex literal {t:?}"));
    }
    let joined = format!("{int_digits}{frac_part}");
    let mut num = BigInt::zero();
    for c in joined.chars() {
        let d = c.to_digit(16).ok_or_else(|| format!("bad hex digit {c:?}"))?;
        num = num.shl(4).add(&BigInt::from_u64(d as u64));
    }
    // frac digits scale by 16^-len
    let mut fr = if frac_part.is_empty() {
        Frac { n: num, d: BigInt::from_i64(1) }
    } else {
        Frac::new(num, BigInt::pow2(4 * frac_part.len()))
    };
    fr = fr.mul_pow2(exp);
    Ok(fr)
}

pub fn parse_program(src: &str) -> Result<Program, String> {
    let toks = tokenize(src)?;
    let mut p = Parser { toks, i: 0 };
    p.program()
}
