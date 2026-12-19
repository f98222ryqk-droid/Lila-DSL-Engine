//! opt/glsl.rs — Slice 4/6: the GLSL subset compiler for liblila_dom.
//!
//! A vertex or fragment shader in the deterministic subset lowers
//! MECHANICALLY to two artifacts from ONE typed AST:
//!   * a Mosaic style node program (float word table evaluated by the runtime), and
//!   * a WGSL module validated by naga before success.
//!
//! Slice 6 broadens the subset in a general way: multi-name declarations,
//! uniform arrays, user scalar/vector functions (inlined), branchless `if`
//! (lazy select node), constant-bounded `for` unrolling, comparisons/logical
//! ops, mat3(mat4)*vec3, exp/smoothstep, target swizzles and compound assigns.

use std::collections::HashMap;
use std::fmt::Write as _;

pub const E_SYNTAX: &str = "E_GLSL_SYNTAX";
pub const E_UNSUPPORTED: &str = "E_GLSL_UNSUPPORTED";
pub const E_TYPE: &str = "E_GLSL_TYPE";
pub const E_STAGE: &str = "E_GLSL_STAGE";
pub const E_WGSL: &str = "E_GLSL_WGSL";

pub const NODE_MAGIC: f32 = 7.0;
pub const NODE_HEADER: u32 = 16;
pub const NODE_WORDS: u32 = 6;

// node ops (mirrored by runtime/src/dom_webgl.zig and dom_gl.zig)
pub const OP_CONST1: f32 = 0.0;
pub const OP_UCOMP: f32 = 1.0;
pub const OP_ATTRIB: f32 = 2.0;
pub const OP_VARYING: f32 = 3.0;
pub const OP_ADD: f32 = 4.0;
pub const OP_SUB: f32 = 5.0;
pub const OP_MUL: f32 = 6.0;
pub const OP_DIV: f32 = 7.0;
pub const OP_NEG: f32 = 8.0;
pub const OP_DOT: f32 = 9.0;
pub const OP_NORMALIZE: f32 = 10.0;
pub const OP_LENGTH: f32 = 11.0;
pub const OP_MAX: f32 = 12.0;
pub const OP_MIN: f32 = 13.0;
pub const OP_CLAMP: f32 = 14.0;
pub const OP_MIX: f32 = 15.0;
pub const OP_SIN: f32 = 16.0;
pub const OP_COS: f32 = 17.0;
pub const OP_ABS: f32 = 18.0;
pub const OP_POW: f32 = 19.0;
pub const OP_SQRT: f32 = 20.0;
pub const OP_FLOOR: f32 = 21.0;
pub const OP_CEIL: f32 = 22.0;
pub const OP_COMP: f32 = 23.0;
pub const OP_VEC2: f32 = 24.0;
pub const OP_VEC3: f32 = 25.0;
pub const OP_VEC4: f32 = 26.0;
pub const OP_FRAGCOORD: f32 = 27.0;
// Slice 6 additions
pub const OP_LT: f32 = 28.0;
pub const OP_LE: f32 = 29.0;
pub const OP_GT: f32 = 30.0;
pub const OP_GE: f32 = 31.0;
pub const OP_EQ: f32 = 32.0;
pub const OP_NE: f32 = 33.0;
pub const OP_AND: f32 = 34.0;
pub const OP_OR: f32 = 35.0;
pub const OP_NOT: f32 = 36.0;
pub const OP_SELECT: f32 = 37.0;
pub const OP_EXP: f32 = 38.0;
pub const OP_SMOOTHSTEP: f32 = 39.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stage { Vertex, Fragment }

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Ty { Float, Vec2, Vec3, Vec4, Mat3, Mat4, Void }

impl Ty {
    fn name(self) -> &'static str {
        match self {
            Ty::Float => "float", Ty::Vec2 => "vec2", Ty::Vec3 => "vec3",
            Ty::Vec4 => "vec4", Ty::Mat3 => "mat3", Ty::Mat4 => "mat4", Ty::Void => "void",
        }
    }
    fn wgsl(self) -> &'static str {
        match self {
            Ty::Float => "f32", Ty::Vec2 => "vec2<f32>", Ty::Vec3 => "vec3<f32>",
            Ty::Vec4 => "vec4<f32>", Ty::Mat3 => "mat3x3<f32>",
            Ty::Mat4 => "mat4x4<f32>", Ty::Void => "void",
        }
    }
    fn lanes(self) -> usize {
        match self {
            Ty::Float => 1, Ty::Vec2 => 2, Ty::Vec3 => 3, Ty::Vec4 => 4, _ => 0,
        }
    }
}

/// Shared name -> slot registry across a cart's shaders. Resource slots are
/// global across programs so getAttribLocation/getUniformLocation return
/// stable small integers.
#[derive(Debug, Clone, Default)]
pub struct SlotRegistry {
    pub uniforms: Vec<(String, Ty)>,
    pub attributes: Vec<String>,
    pub varyings: Vec<String>,
}
impl SlotRegistry {
    pub fn new() -> Self { Self::default() }
    pub fn uniform_slot(&mut self, name: &str, ty: Ty) -> Result<u8, String> {
        if let Some((_, t)) = self.uniforms.iter().find(|(n, _)| n == name) {
            if *t != ty {
                return Err(format!("{}: uniform '{}' redeclared with type {} (was {})", E_TYPE, name, ty.name(), t.name()));
            }
            return Ok(self.uniforms.iter().position(|(n, _)| n == name).unwrap() as u8);
        }
        if self.uniforms.len() >= 32 {
            return Err(format!("{}: more than 32 uniforms in one cart", E_UNSUPPORTED));
        }
        let id = self.uniforms.len() as u8;
        self.uniforms.push((name.to_string(), ty));
        Ok(id)
    }
    pub fn attr_slot(&mut self, name: &str) -> Result<u8, String> {
        if let Some(i) = self.attributes.iter().position(|n| n == name) { return Ok(i as u8); }
        if self.attributes.len() >= 8 { return Err(format!("{}: more than 8 vertex attributes", E_UNSUPPORTED)); }
        let id = self.attributes.len() as u8;
        self.attributes.push(name.to_string());
        Ok(id)
    }
    pub fn varying_slot(&mut self, name: &str) -> Result<u8, String> {
        if let Some(i) = self.varyings.iter().position(|n| n == name) { return Ok(i as u8); }
        if self.varyings.len() >= 8 { return Err(format!("{}: more than 8 varyings", E_UNSUPPORTED)); }
        let id = self.varyings.len() as u8;
        self.varyings.push(name.to_string());
        Ok(id)
    }
}

#[derive(Debug, Clone, PartialEq)]
enum Tok { Ident(String), Num(f32), Punct(String) }

fn lex(src: &str) -> Result<Vec<Tok>, String> {
    let b = src.as_bytes();
    let mut i = 0usize;
    let mut out = Vec::new();
    while i < b.len() {
        let c = b[i] as char;
        if c.is_ascii_whitespace() { i += 1; continue; }
        if c == '/' && i + 1 < b.len() && b[i + 1] == b'/' {
            while i < b.len() && b[i] != b'\n' { i += 1; }
            continue;
        }
        if c == '/' && i + 1 < b.len() && b[i + 1] == b'*' {
            i += 2;
            let mut closed = false;
            while i + 1 < b.len() {
                if b[i] == b'*' && b[i + 1] == b'/' { i += 2; closed = true; break; }
                i += 1;
            }
            if !closed { return Err(format!("{}: unterminated block comment", E_SYNTAX)); }
            continue;
        }
        if c == '#' { return Err(format!("{}: preprocessor directives are outside the LILA GLSL subset", E_UNSUPPORTED)); }
        if c.is_ascii_alphabetic() || c == '_' {
            let st = i;
            i += 1;
            while i < b.len() && ((b[i] as char).is_ascii_alphanumeric() || b[i] == b'_') { i += 1; }
            out.push(Tok::Ident(src[st..i].to_string()));
            continue;
        }
        if c.is_ascii_digit() || (c == '.' && i + 1 < b.len() && (b[i + 1] as char).is_ascii_digit()) {
            let st = i;
            if c == '.' { i += 1; }
            while i < b.len() && (b[i] as char).is_ascii_digit() { i += 1; }
            if i < b.len() && b[i] == b'.' {
                i += 1;
                while i < b.len() && (b[i] as char).is_ascii_digit() { i += 1; }
            }
            if i < b.len() && (b[i] == b'e' || b[i] == b'E') {
                i += 1;
                if i < b.len() && (b[i] == b'+' || b[i] == b'-') { i += 1; }
                while i < b.len() && (b[i] as char).is_ascii_digit() { i += 1; }
            }
            let s = &src[st..i];
            let v: f32 = s.parse().map_err(|_| format!("{}: bad numeric literal '{}'", E_SYNTAX, s))?;
            if i < b.len() && ((b[i] as char).is_ascii_alphabetic() || b[i] == b'_') {
                return Err(format!("{}: numeric suffix in '{}' is not supported", E_UNSUPPORTED, s));
            }
            out.push(Tok::Num(v));
            continue;
        }
        if i + 1 < b.len() {
            let two = &src[i..i + 2];
            if matches!(two, "&&" | "||" | "==" | "!=" | "<=" | ">=" | "+=" | "-=" | "*=" | "/=" | "++" | "--") {
                out.push(Tok::Punct(two.to_string()));
                i += 2;
                continue;
            }
        }
        if "+-*/(){};,.?:=<>[]!%".contains(c) {
            out.push(Tok::Punct(c.to_string()));
            i += 1;
            continue;
        }
        return Err(format!("{}: unexpected character '{}'", E_SYNTAX, c));
    }
    Ok(out)
}

#[derive(Debug, Clone, PartialEq)]
enum Expr {
    Lit(f32),
    Var(String),
    Swizzle(Box<Expr>, String),
    Index(Box<Expr>, Box<Expr>),
    UnaryNeg(Box<Expr>),
    UnaryNot(Box<Expr>),
    Bin(String, Box<Expr>, Box<Expr>),
    Call(String, Vec<Expr>),
}

#[derive(Debug, Clone)]
enum Stmt {
    Decl(Ty, String, Expr),
    Assign { name: String, swizzle: Option<String>, index: Option<Expr>, op: String, rhs: Expr },
    If { cond: Expr, body: Vec<Stmt> },
    For { var: String, init: Expr, cond: Expr, step: f32, body: Vec<Stmt> },
    Return(Option<Expr>),
}

#[derive(Debug, Clone)]
struct Decl { ty: Ty, name: String, array_len: usize }

#[derive(Debug, Clone)]
struct FnDef { ret: Ty, params: Vec<(Ty, String)>, body: Vec<Stmt> }

struct Parsed {
    stage: Stage,
    uniforms: Vec<Decl>,
    attributes: Vec<Decl>,
    varyings: Vec<Decl>,
    funcs: HashMap<String, FnDef>,
    main: Vec<Stmt>,
}

struct P { t: Vec<Tok>, i: usize }

impl P {
    fn peek(&self) -> Option<&Tok> { self.t.get(self.i) }
    fn bump(&mut self) -> Option<Tok> {
        let x = self.t.get(self.i).cloned();
        if x.is_some() { self.i += 1; }
        x
    }
    fn is_ident(&self, s: &str) -> bool { matches!(self.peek(), Some(Tok::Ident(k)) if k == s) }
    fn is_punct(&self, s: &str) -> bool { matches!(self.peek(), Some(Tok::Punct(k)) if k == s) }
    fn eat_punct(&mut self, s: &str) -> bool { if self.is_punct(s) { self.i += 1; true } else { false } }
    fn expect_punct(&mut self, s: &str) -> Result<(), String> {
        if self.eat_punct(s) { Ok(()) } else { Err(format!("{}: expected '{}' near token {}", E_SYNTAX, s, self.i)) }
    }
    fn ident(&mut self) -> Result<String, String> {
        match self.bump() { Some(Tok::Ident(s)) => Ok(s), _ => Err(format!("{}: expected identifier near token {}", E_SYNTAX, self.i)) }
    }
    fn ty(&mut self) -> Result<Ty, String> {
        let name = self.ident()?;
        match name.as_str() {
            "float" => Ok(Ty::Float), "int" => Ok(Ty::Float),
            "vec2" => Ok(Ty::Vec2), "vec3" => Ok(Ty::Vec3), "vec4" => Ok(Ty::Vec4),
            "mat3" => Ok(Ty::Mat3), "mat4" => Ok(Ty::Mat4), "void" => Ok(Ty::Void),
            other => Err(format!("{}: type '{}' is not in the LILA GLSL subset (float/int/vec2/vec3/vec4/mat3/mat4)", E_UNSUPPORTED, other)),
        }
    }
    fn const_num(&mut self) -> Result<f32, String> {
        match self.bump() {
            Some(Tok::Num(v)) => Ok(v),
            Some(Tok::Punct(p)) if p == "-" => match self.bump() { Some(Tok::Num(v)) => Ok(-v), _ => Err(format!("{}: bad negative constant", E_SYNTAX)) },
            other => Err(format!("{}: expected constant number, got {:?}", E_SYNTAX, other)),
        }
    }
    fn primitive_expr(&mut self) -> Result<Expr, String> {
        let tok = self.bump().ok_or_else(|| format!("{}: unexpected end of shader", E_SYNTAX))?;
        match tok {
            Tok::Num(v) => Ok(Expr::Lit(v)),
            Tok::Ident(s) => {
                if s == "true" || s == "false" {
                    return Err(format!("{}: boolean literal '{}' is outside the LILA GLSL subset", E_UNSUPPORTED, s));
                }
                if self.eat_punct("(") {
                    let mut args = Vec::new();
                    if !self.eat_punct(")") {
                        loop {
                            args.push(self.expr(0)?);
                            if self.eat_punct(")") { break; }
                            self.expect_punct(",")?;
                        }
                    }
                    Ok(Expr::Call(s, args))
                } else { Ok(Expr::Var(s)) }
            }
            Tok::Punct(p) if p == "(" => {
                let e = self.expr(0)?;
                self.expect_punct(")")?;
                Ok(e)
            }
            Tok::Punct(p) if p == "-" => Ok(Expr::UnaryNeg(Box::new(self.expr(7)?))),
            Tok::Punct(p) if p == "+" => self.expr(7),
            Tok::Punct(p) if p == "!" => Ok(Expr::UnaryNot(Box::new(self.expr(7)?))),
            other => Err(format!("{}: unexpected token {:?} in expression", E_SYNTAX, other)),
        }
    }
    fn postfix(&mut self) -> Result<Expr, String> {
        let mut e = self.primitive_expr()?;
        loop {
            if self.eat_punct(".") {
                let sw = match self.bump() {
                    Some(Tok::Ident(s)) => s,
                    _ => return Err(format!("{}: expected swizzle after '.'", E_SYNTAX)),
                };
                if sw.is_empty() || sw.len() > 4 || !sw.chars().all(|c| "xyzwrgbastpq".contains(c)) {
                    return Err(format!("{}: bad swizzle '.{}'", E_SYNTAX, sw));
                }
                e = Expr::Swizzle(Box::new(e), sw);
            } else if self.eat_punct("[") {
                let ix = self.expr(0)?;
                self.expect_punct("]")?;
                e = Expr::Index(Box::new(e), Box::new(ix));
            } else { break; }
        }
        if self.is_punct("++") || self.is_punct("--") {
            return Err(format!("{}: increment/decrement is outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        Ok(e)
    }
    fn expr(&mut self, min_prec: u8) -> Result<Expr, String> {
        let mut lhs = self.postfix()?;
        loop {
            let op = match self.peek() { Some(Tok::Punct(p)) => p.clone(), _ => break };
            let prec = match op.as_str() {
                "||" => 1, "&&" => 2,
                "==" | "!=" => 3,
                "<" | ">" | "<=" | ">=" => 4,
                "+" | "-" => 5,
                "*" | "/" => 6,
                _ => 0,
            };
            if prec == 0 || prec <= min_prec {
                if op == "?" && min_prec == 0 {
                    self.bump();
                    let a = self.expr(0)?;
                    self.expect_punct(":")?;
                    let b = self.expr(0)?;
                    lhs = Expr::Call("__ternary".into(), vec![lhs, a, b]);
                    continue;
                }
                break;
            }
            self.bump();
            let rhs = self.expr(prec)?;
            lhs = Expr::Bin(op, Box::new(lhs), Box::new(rhs));
        }
        Ok(lhs)
    }
    fn block(&mut self) -> Result<Vec<Stmt>, String> {
        self.expect_punct("{")?;
        let mut out = Vec::new();
        while !self.eat_punct("}") {
            if self.peek().is_none() { return Err(format!("{}: unterminated block", E_SYNTAX)); }
            self.stmt(&mut out)?;
        }
        Ok(out)
    }
    fn parse(&mut self, want: Option<Stage>) -> Result<Parsed, String> {
        let mut uniforms = Vec::new();
        let mut attributes = Vec::new();
        let mut varyings = Vec::new();
        let mut funcs = HashMap::new();
        let mut main = Vec::new();
        let mut saw_main = false;
        while let Some(tok) = self.peek().cloned() {
            match tok {
                Tok::Punct(p) if p == ";" => { self.i += 1; continue; }
                Tok::Ident(k) if k == "precision" => {
                    self.i += 1;
                    if matches!(self.bump(), Some(Tok::Ident(_))) {}
                    let _ = self.ty()?;
                    self.expect_punct(";")?;
                    continue;
                }
                Tok::Ident(k) if k == "uniform" || k == "attribute" || k == "varying" => {
                    self.i += 1;
                    let ty = self.ty()?;
                    if ty == Ty::Void { return Err(format!("{}: declaration cannot be void", E_TYPE)); }
                    loop {
                        let name = self.ident()?;
                        let mut array_len = 0usize;
                        if self.eat_punct("[") {
                            let n = self.const_num()?;
                            self.expect_punct("]")?;
                            if n.fract() != 0.0 || n < 1.0 || n > 8.0 { return Err(format!("{}: bad array size {}", E_UNSUPPORTED, n)); }
                            array_len = n as usize;
                        }
                        let d = Decl { ty, name, array_len };
                        match k.as_str() {
                            "uniform" => uniforms.push(d),
                            "attribute" => attributes.push(d),
                            _ => varyings.push(d),
                        }
                        if !self.eat_punct(",") { break; }
                    }
                    self.expect_punct(";")?;
                    continue;
                }
                Tok::Ident(k) if k == "const" => {
                    return Err(format!("{}: global const declarations are outside the LILA GLSL subset", E_UNSUPPORTED));
                }
                Tok::Ident(k) if matches!(k.as_str(), "void" | "float" | "vec2" | "vec3" | "vec4" | "mat3" | "mat4") => {
                    let ret = self.ty()?;
                    let fname = self.ident()?;
                    self.expect_punct("(")?;
                    let mut params = Vec::new();
                    if !self.eat_punct(")") {
                        loop {
                            let pty = self.ty()?;
                            let pname = self.ident()?;
                            params.push((pty, pname));
                            if self.eat_punct(")") { break; }
                            self.expect_punct(",")?;
                        }
                    }
                    if fname == "main" {
                        if ret != Ty::Void { return Err(format!("{}: main() must return void", E_STAGE)); }
                        if !params.is_empty() { return Err(format!("{}: main() takes no parameters", E_UNSUPPORTED)); }
                        main = self.block()?;
                        saw_main = true;
                    } else {
                        if ret == Ty::Void { return Err(format!("{}: helper function '{}' must return a value", E_UNSUPPORTED, fname)); }
                        let body = self.block()?;
                        funcs.insert(fname, FnDef { ret, params, body });
                    }
                    continue;
                }
                other => return Err(format!("{}: top-level construct {:?} is not in the LILA GLSL subset", E_UNSUPPORTED, other)),
            }
        }
        if !saw_main { return Err(format!("{}: shader has no void main()", E_SYNTAX)); }
        let uses_pos = has_var(&main, "gl_Position");
        let uses_frag = has_var(&main, "gl_FragColor");
        let stage = match want {
            Some(s) => {
                match s {
                    Stage::Vertex if uses_frag => return Err(format!("{}: vertex shader writes gl_FragColor", E_STAGE)),
                    Stage::Fragment if uses_pos => return Err(format!("{}: fragment shader writes gl_Position", E_STAGE)),
                    _ => s,
                }
            }
            None => {
                if uses_pos && !uses_frag { Stage::Vertex }
                else if uses_frag && !uses_pos { Stage::Fragment }
                else { return Err(format!("{}: cannot infer stage (need exactly one of gl_Position / gl_FragColor)", E_STAGE)); }
            }
        };
        if stage == Stage::Vertex && !uses_pos { return Err(format!("{}: vertex shader must assign gl_Position", E_STAGE)); }
        if stage == Stage::Fragment && !uses_frag { return Err(format!("{}: fragment shader must assign gl_FragColor", E_STAGE)); }
        Ok(Parsed { stage, uniforms, attributes, varyings, funcs, main })
    }
    fn stmt(&mut self, out: &mut Vec<Stmt>) -> Result<(), String> {
        if self.is_ident("if") {
            self.i += 1;
            self.expect_punct("(")?;
            let cond = self.expr(0)?;
            self.expect_punct(")")?;
            let body = self.block()?;
            if self.is_ident("else") {
                return Err(format!("{}: else is outside the LILA GLSL subset", E_UNSUPPORTED));
            }
            out.push(Stmt::If { cond, body });
            return Ok(());
        }
        if self.is_ident("for") {
            self.i += 1;
            self.expect_punct("(")?;
            if !self.is_ident("int") { return Err(format!("{}: for init must be 'int i = N'", E_UNSUPPORTED)); }
            self.i += 1;
            let var = self.ident()?;
            self.expect_punct("=")?;
            let init = Expr::Lit(self.const_num()?);
            self.expect_punct(";")?;
            let cond = self.expr(0)?;
            self.expect_punct(";")?;
            let step = if self.is_ident(&var) {
                self.i += 1;
                if self.eat_punct("++") { 1.0 }
                else if self.eat_punct("--") { -1.0 }
                else if self.eat_punct("+=") { self.const_num()? }
                else if self.eat_punct("-=") { -self.const_num()? }
                else { return Err(format!("{}: for step must be i++/i--/i+=N/i-=N", E_UNSUPPORTED)); }
            } else {
                return Err(format!("{}: for step must update loop variable", E_UNSUPPORTED));
            };
            self.expect_punct(")")?;
            let body = self.block()?;
            out.push(Stmt::For { var, init, cond, step, body });
            return Ok(());
        }
        if self.is_ident("while") || self.is_ident("switch") || self.is_ident("do") {
            let k = match self.bump() { Some(Tok::Ident(s)) => s, _ => unreachable!() };
            return Err(format!("{}: '{}' control flow is outside the LILA GLSL subset", E_UNSUPPORTED, k));
        }
        if self.is_ident("discard") {
            return Err(format!("{}: discard is outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        if self.is_ident("return") {
            self.i += 1;
            if self.eat_punct(";") { out.push(Stmt::Return(None)); return Ok(()); }
            let e = self.expr(0)?;
            self.expect_punct(";")?;
            out.push(Stmt::Return(Some(e)));
            return Ok(());
        }
        if self.is_ident("const") { self.i += 1; }
        let maybe_ty = match self.peek() {
            Some(Tok::Ident(k)) if matches!(k.as_str(), "float" | "int" | "vec2" | "vec3" | "vec4" | "mat3" | "mat4") => true,
            _ => false,
        };
        if maybe_ty {
            let ty = self.ty()?;
            let name = self.ident()?;
            if self.is_punct("[") {
                return Err(format!("{}: local arrays are outside the LILA GLSL subset", E_UNSUPPORTED));
            }
            if !self.eat_punct("=") {
                return Err(format!("{}: local '{}' needs an initializer (LILA GLSL is SSA-style)", E_SYNTAX, name));
            }
            let e = self.expr(0)?;
            self.expect_punct(";")?;
            out.push(Stmt::Decl(ty, name, e));
            return Ok(());
        }
        let name = match self.bump() {
            Some(Tok::Ident(s)) => s,
            other => return Err(format!("{}: unsupported statement starting with {:?}", E_UNSUPPORTED, other)),
        };
        if self.is_punct("(") {
            return Err(format!("{}: function call statements are outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        let mut swizzle = None;
        let mut index = None;
        if self.eat_punct(".") {
            let sw = match self.bump() { Some(Tok::Ident(s)) => s, _ => return Err(format!("{}: expected swizzle", E_SYNTAX)) };
            swizzle = Some(sw);
        }
        if self.eat_punct("[") {
            let ix = self.expr(0)?;
            self.expect_punct("]")?;
            index = Some(ix);
        }
        let op: String = match self.peek() {
            Some(Tok::Punct(p)) if matches!(p.as_str(), "=" | "+=" | "-=" | "*=" | "/=") => {
                let s = p.clone(); self.i += 1; s
            }
            _ => return Err(format!("{}: only assignments are supported in main()", E_UNSUPPORTED)),
        };
        let rhs = self.expr(0)?;
        self.expect_punct(";")?;
        out.push(Stmt::Assign { name, swizzle, index, op, rhs });
        Ok(())
    }
}

fn has_var(stmts: &[Stmt], name: &str) -> bool {
    stmts.iter().any(|s| match s {
        Stmt::Assign { name: n, rhs, index, .. } => n == name || expr_has_var(rhs, name) || index.as_ref().map_or(false, |e| expr_has_var(e, name)),
        Stmt::Decl(_, _, e) | Stmt::Return(Some(e)) => expr_has_var(e, name),
        Stmt::If { cond, body } => expr_has_var(cond, name) || has_var(body, name),
        Stmt::For { body, .. } => has_var(body, name),
        Stmt::Return(None) => false,
    })
}
fn expr_has_var(e: &Expr, name: &str) -> bool {
    match e {
        Expr::Var(v) => v == name,
        Expr::Swizzle(a, _) | Expr::UnaryNeg(a) | Expr::UnaryNot(a) => expr_has_var(a, name),
        Expr::Index(a, b) | Expr::Bin(_, a, b) => expr_has_var(a, name) || expr_has_var(b, name),
        Expr::Call(_, a) => a.iter().any(|x| expr_has_var(x, name)),
        Expr::Lit(_) => false,
    }
}

fn ty_lanes_code(t: Ty) -> f32 {
    match t { Ty::Float => 0.0, Ty::Vec2 => 1.0, Ty::Vec3 => 2.0, Ty::Vec4 => 3.0, _ => 0.0 }
}

fn sg_swizzle_indices(sw: &str, lanes: usize, tyname: &str) -> Result<Vec<usize>, String> {
    let mut idx = Vec::new();
    for c in sw.chars() {
        let ix = match c {
            'x' | 'r' | 's' => 0, 'y' | 'g' | 't' => 1,
            'z' | 'b' | 'p' => 2, 'w' | 'a' | 'q' => 3,
            _ => return Err(format!("{}: bad swizzle '{}'", E_SYNTAX, sw)),
        };
        if ix >= lanes { return Err(format!("{}: swizzle '.{}' reads component {} of {}", E_TYPE, sw, ix, tyname)); }
        idx.push(ix);
    }
    Ok(idx)
}

fn fmt_wgsl(v: f32) -> String {
    if v == 0.0 { return "0.0".into(); }
    if v.fract() == 0.0 && v.abs() < 1.0e9 { format!("{:.1}", v) }
    else {
        let s = format!("{}", v);
        if s.contains('.') || s.contains('e') || s.contains('E') { s } else { format!("{}.0", s) }
    }
}

fn subst_expr(e: &Expr, map: &HashMap<String, Expr>) -> Expr {
    match e {
        Expr::Lit(v) => Expr::Lit(*v),
        Expr::Var(n) => map.get(n).cloned().unwrap_or_else(|| Expr::Var(n.clone())),
        Expr::Swizzle(a, s) => Expr::Swizzle(Box::new(subst_expr(a, map)), s.clone()),
        Expr::Index(a, b) => Expr::Index(Box::new(subst_expr(a, map)), Box::new(subst_expr(b, map))),
        Expr::UnaryNeg(a) => Expr::UnaryNeg(Box::new(subst_expr(a, map))),
        Expr::UnaryNot(a) => Expr::UnaryNot(Box::new(subst_expr(a, map))),
        Expr::Bin(op, a, b) => Expr::Bin(op.clone(), Box::new(subst_expr(a, map)), Box::new(subst_expr(b, map))),
        Expr::Call(n, args) => Expr::Call(n.clone(), args.iter().map(|x| subst_expr(x, map)).collect()),
    }
}

fn const_eval_expr(e: &Expr, consts: &HashMap<String, f32>) -> Option<f32> {
    match e {
        Expr::Lit(v) => Some(*v),
        Expr::Var(n) => consts.get(n).copied(),
        Expr::UnaryNeg(a) => Some(-const_eval_expr(a, consts)?),
        Expr::Bin(op, a, b) => {
            let x = const_eval_expr(a, consts)?;
            let y = const_eval_expr(b, consts)?;
            Some(match op.as_str() {
                "+" => x + y, "-" => x - y, "*" => x * y, "/" => x / y,
                _ => return None,
            })
        }
        _ => None,
    }
}

#[derive(Debug, Clone)]
struct Val { node: u32, wgsl: String, ty: Ty }

struct Lower {
    stage: Stage,
    nodes: Vec<[f32; 6]>,
    cse: HashMap<[u32; 6], u32>,
    vals: HashMap<String, (u32, Ty)>,
    wnames: HashMap<String, (String, Ty)>,
    wlines: Vec<String>,
    uniforms: HashMap<String, (u8, Ty)>,
    uniform_arrays: HashMap<String, usize>,
    attrs: HashMap<String, (u8, Ty)>,
    varyings: HashMap<String, (u8, Ty)>,
    funcs: HashMap<String, FnDef>,
    consts: HashMap<String, f32>,
    out_varyings: HashMap<String, (u8, u32, Ty)>,
    out_roots: HashMap<String, u32>,
    tmp: u32,
    call_depth: u32,
}

impl Lower {
    fn node(&mut self, ty: Ty, op: f32, a: f32, b: f32, c: f32, d: f32) -> u32 {
        let lanes = ty_lanes_code(ty);
        let key = [op.to_bits(), lanes.to_bits(), a.to_bits(), b.to_bits(), c.to_bits(), d.to_bits()];
        if let Some(&ix) = self.cse.get(&key) { return ix; }
        let idx = self.nodes.len() as u32;
        self.nodes.push([op, lanes, a, b, c, d]);
        self.cse.insert(key, idx);
        idx
    }
    fn lit(&mut self, v: f32) -> Val {
        let n = self.node(Ty::Float, OP_CONST1, v, 0.0, 0.0, 0.0);
        Val { node: n, wgsl: fmt_wgsl(v), ty: Ty::Float }
    }
    fn comp(&mut self, child: u32, i: usize) -> u32 {
        self.node(Ty::Float, OP_COMP, child as f32, i as f32, 0.0, 0.0)
    }
    fn vec_ctor(&mut self, ty: Ty, parts: &[Val]) -> Result<Val, String> {
        let n = match ty {
            Ty::Vec2 => self.node(ty, OP_VEC2, parts[0].node as f32, parts[1].node as f32, 0.0, 0.0),
            Ty::Vec3 => self.node(ty, OP_VEC3, parts[0].node as f32, parts[1].node as f32, parts[2].node as f32, 0.0),
            Ty::Vec4 => self.node(ty, OP_VEC4, parts[0].node as f32, parts[1].node as f32, parts[2].node as f32, parts[3].node as f32),
            Ty::Float => parts[0].node,
            _ => return Err(format!("{}: cannot construct {}", E_TYPE, ty.name())),
        };
        let wargs: Vec<String> = parts.iter().map(|p| p.wgsl.clone()).collect();
        Ok(Val { node: n, wgsl: format!("{}({})", ty.wgsl(), wargs.join(", ")), ty })
    }
    fn comp_val(&mut self, v: &Val, i: usize) -> Result<Val, String> {
        if v.ty == Ty::Float {
            if i == 0 { return Ok(Val { node: v.node, wgsl: v.wgsl.clone(), ty: Ty::Float }); }
            return Err(format!("{}: component {} of float", E_TYPE, i));
        }
        let lanes = v.ty.lanes();
        if lanes == 0 { return Err(format!("{}: component of {}", E_TYPE, v.ty.name())); }
        let sw = ["x", "y", "z", "w"][i];
        let n = self.comp(v.node, i);
        Ok(Val { node: n, wgsl: format!("({}).{}", v.wgsl, sw), ty: Ty::Float })
    }
    fn emit(&mut self, ty: Ty, expr: String) -> String {
        let name = format!("t{}", self.tmp);
        self.tmp += 1;
        self.wlines.push(format!("    let {}: {} = {};", name, ty.wgsl(), expr));
        name
    }
    fn swizzle_parts(&mut self, sw: &str, lanes: usize, tyname: &str) -> Result<Vec<usize>, String> {
        sg_swizzle_indices(sw, lanes, tyname)
    }
    fn lower_expr(&mut self, e: &Expr) -> Result<Val, String> {
        match e {
            Expr::Lit(v) => Ok(self.lit(*v)),
            Expr::Var(name) => {
                if let Some(c) = self.consts.get(name).copied() {
                    let v = self.lit(c);
                    return Ok(Val { node: v.node, wgsl: fmt_wgsl(c), ty: Ty::Float });
                }
                if let Some((n, t)) = self.vals.get(name).copied() {
                    let w = self.wnames.get(name).cloned().unwrap_or_else(|| (name.clone(), t));
                    return Ok(Val { node: n, wgsl: w.0, ty: t });
                }
                if self.uniform_arrays.contains_key(name) {
                    return Err(format!("{}: uniform array '{}' needs a constant index", E_UNSUPPORTED, name));
                }
                if let Some((slot, ty)) = self.uniforms.get(name).copied() {
                    if ty == Ty::Mat4 || ty == Ty::Mat3 {
                        return Err(format!("{}: {} '{}' can only be multiplied by a vector", E_TYPE, ty.name(), name));
                    }
                    let n = ty.lanes();
                    if n == 1 {
                        let cn = self.node(Ty::Float, OP_UCOMP, slot as f32, 0.0, 0.0, 0.0);
                        return Ok(Val { node: cn, wgsl: format!("u.{}", name), ty: Ty::Float });
                    }
                    let mut parts = Vec::new();
                    for i in 0..n {
                        let cn = self.node(Ty::Float, OP_UCOMP, slot as f32, i as f32, 0.0, 0.0);
                        let sw = ["x", "y", "z", "w"][i];
                        parts.push(Val { node: cn, wgsl: format!("u.{}.{}", name, sw), ty: Ty::Float });
                    }
                    let mut out = self.vec_ctor(ty, &parts)?;
                    out.wgsl = format!("u.{}", name);
                    return Ok(out);
                }
                if let Some((slot, ty)) = self.attrs.get(name).copied() {
                    if self.stage != Stage::Vertex {
                        return Err(format!("{}: attribute '{}' read in a fragment shader", E_TYPE, name));
                    }
                    let n = self.node(ty, OP_ATTRIB, slot as f32, 0.0, 0.0, 0.0);
                    return Ok(Val { node: n, wgsl: name.clone(), ty });
                }
                if let Some((slot, ty)) = self.varyings.get(name).copied() {
                    if self.stage == Stage::Vertex {
                        return Err(format!("{}: varying '{}' read in a vertex shader", E_TYPE, name));
                    }
                    let n = self.node(ty, OP_VARYING, slot as f32, 0.0, 0.0, 0.0);
                    return Ok(Val { node: n, wgsl: name.clone(), ty });
                }
                if name == "gl_FragCoord" {
                    let x = self.node(Ty::Float, OP_FRAGCOORD, 0.0, 0.0, 0.0, 0.0);
                    let y = self.node(Ty::Float, OP_FRAGCOORD, 1.0, 0.0, 0.0, 0.0);
                    let z = self.lit(0.0);
                    let w = self.lit(1.0);
                    let parts = vec![
                        Val { node: x, wgsl: "frag_coord.x".into(), ty: Ty::Float },
                        Val { node: y, wgsl: "frag_coord.y".into(), ty: Ty::Float },
                        Val { node: z.node, wgsl: "frag_coord.z".into(), ty: Ty::Float },
                        Val { node: w.node, wgsl: "frag_coord.w".into(), ty: Ty::Float },
                    ];
                    return self.vec_ctor(Ty::Vec4, &parts);
                }
                Err(format!("{}: unknown identifier '{}'", E_TYPE, name))
            }
            Expr::Swizzle(inner, sw) => {
                let base = self.lower_expr(inner)?;
                if base.ty.lanes() == 0 { return Err(format!("{}: swizzle on non-vector", E_TYPE)); }
                let idx = self.swizzle_parts(sw, base.ty.lanes(), base.ty.name())?;
                let ty = match idx.len() { 1 => Ty::Float, 2 => Ty::Vec2, 3 => Ty::Vec3, 4 => Ty::Vec4, _ => return Err(format!("{}: bad swizzle '{}'", E_SYNTAX, sw)) };
                let mut parts = Vec::new();
                for &ix in &idx {
                    parts.push(self.comp_val(&base, ix)?);
                }
                if ty == Ty::Float { return Ok(parts.remove(0)); }
                self.vec_ctor(ty, &parts)
            }
            Expr::Index(base, ix) => {
                if let Expr::Var(uname) = &**base {
                    if let Some(alen) = self.uniform_arrays.get(uname).copied() {
                        let (slot, ty) = self.uniforms.get(uname).copied().ok_or_else(|| format!("{}: unknown uniform array '{}'", E_TYPE, uname))?;
                        let kf = const_eval_expr(ix, &self.consts).ok_or_else(|| format!("{}: uniform array index for '{}' must be a constant", E_UNSUPPORTED, uname))?;
                        let k = kf.round() as i64;
                        if k < 0 || k >= alen as i64 { return Err(format!("{}: uniform array index {} out of range for '{}'", E_TYPE, k, uname)); }
                        let lanes = ty.lanes();
                        let mut parts = Vec::new();
                        for c in 0..lanes {
                            let cell = (k as usize) * 4 + c;
                            let cn = self.node(Ty::Float, OP_UCOMP, slot as f32, cell as f32, 0.0, 0.0);
                            let sw = ["x", "y", "z", "w"][c];
                            parts.push(Val { node: cn, wgsl: format!("u.{}[{}].{}", uname, k, sw), ty: Ty::Float });
                        }
                        if lanes == 1 { return Ok(parts.remove(0)); }
                        let mut v = self.vec_ctor(ty, &parts)?;
                        v.wgsl = format!("u.{}[{}]", uname, k);
                        return Ok(v);
                    }
                }
                Err(format!("{}: indexing is only supported on uniform arrays", E_UNSUPPORTED))
            }
            Expr::UnaryNeg(inner) => {
                let a = self.lower_expr(inner)?;
                if !matches!(a.ty, Ty::Float | Ty::Vec2 | Ty::Vec3 | Ty::Vec4) {
                    return Err(format!("{}: unary '-' on {}", E_TYPE, a.ty.name()));
                }
                let n = self.node(a.ty, OP_NEG, a.node as f32, 0.0, 0.0, 0.0);
                Ok(Val { node: n, wgsl: format!("(-({}))", a.wgsl), ty: a.ty })
            }
            Expr::UnaryNot(inner) => {
                let a = self.lower_expr(inner)?;
                let n = self.node(Ty::Float, OP_NOT, a.node as f32, 0.0, 0.0, 0.0);
                Ok(Val { node: n, wgsl: format!("select(1.0, 0.0, ({} > 0.5))", a.wgsl), ty: Ty::Float })
            }
            Expr::Bin(op, lhs, rhs) => self.lower_bin(op, lhs, rhs),
            Expr::Call(name, args) => self.lower_call(name, args),
        }
    }

    fn lower_bin(&mut self, op: &str, lhs: &Expr, rhs: &Expr) -> Result<Val, String> {
        if op == "*" {
            if let Expr::Var(vn) = lhs {
                if let Some((slot, Ty::Mat4)) = self.uniforms.get(vn).copied() {
                    let v = self.lower_expr(rhs)?;
                    if v.ty != Ty::Vec4 { return Err(format!("{}: mat4 '{}' can only be multiplied by vec4", E_TYPE, vn)); }
                    let mut rows = Vec::new();
                    for i in 0..4usize {
                        let mut comps = Vec::new();
                        for j in 0..4usize {
                            let cn = self.node(Ty::Float, OP_UCOMP, slot as f32, (j * 4 + i) as f32, 0.0, 0.0);
                            let sw = ["x", "y", "z", "w"][j];
                            comps.push(Val { node: cn, wgsl: format!("u.{}[{}].{}", vn, j, sw), ty: Ty::Float });
                        }
                        let row = self.vec_ctor(Ty::Vec4, &comps)?;
                        let dn = self.node(Ty::Float, OP_DOT, row.node as f32, v.node as f32, 0.0, 0.0);
                        rows.push(Val { node: dn, wgsl: format!("dot({}, {})", row.wgsl, v.wgsl), ty: Ty::Float });
                    }
                    let mut out = self.vec_ctor(Ty::Vec4, &rows)?;
                    out.wgsl = format!("(u.{} * {})", vn, v.wgsl);
                    return Ok(out);
                }
            }
            if let Expr::Call(cn, cargs) = lhs {
                if cn == "mat3" && cargs.len() == 1 {
                    if let Expr::Var(vn) = &cargs[0] {
                        if let Some((slot, Ty::Mat4)) = self.uniforms.get(vn).copied() {
                            let v = self.lower_expr(rhs)?;
                            if v.ty != Ty::Vec3 { return Err(format!("{}: mat3 '{}' can only be multiplied by vec3", E_TYPE, vn)); }
                            let mut rows = Vec::new();
                            for i in 0..3usize {
                                let mut comps = Vec::new();
                                for j in 0..3usize {
                                    let cn2 = self.node(Ty::Float, OP_UCOMP, slot as f32, (j * 4 + i) as f32, 0.0, 0.0);
                                    let sw = ["x", "y", "z"][j];
                                    comps.push(Val { node: cn2, wgsl: format!("u.{}[{}].{}", vn, j, sw), ty: Ty::Float });
                                }
                                let row = self.vec_ctor(Ty::Vec3, &comps)?;
                                let dn = self.node(Ty::Float, OP_DOT, row.node as f32, v.node as f32, 0.0, 0.0);
                                rows.push(Val { node: dn, wgsl: format!("dot({}, {})", row.wgsl, v.wgsl), ty: Ty::Float });
                            }
                            let mut out = self.vec_ctor(Ty::Vec3, &rows)?;
                            out.wgsl = format!("(mat3x3<f32>(u.{}[0].xyz, u.{}[1].xyz, u.{}[2].xyz) * {})", vn, vn, vn, v.wgsl);
                            return Ok(out);
                        }
                    }
                }
            }
        }
        let a = self.lower_expr(lhs)?;
        let b = self.lower_expr(rhs)?;
        if a.ty == Ty::Mat4 || b.ty == Ty::Mat4 || a.ty == Ty::Mat3 || b.ty == Ty::Mat3 {
            return Err(format!("{}: matrix only supports matrix * vector", E_UNSUPPORTED));
        }
        if a.ty == Ty::Void || b.ty == Ty::Void || a.ty.lanes() == 0 || b.ty.lanes() == 0 {
            return Err(format!("{}: operator '{}' on {} and {}", E_TYPE, op, a.ty.name(), b.ty.name()));
        }
        match op {
            "+" | "-" | "*" | "/" => {
                let want = if a.ty == Ty::Float { b.ty } else if b.ty == Ty::Float { a.ty } else {
                    if a.ty != b.ty { return Err(format!("{}: operator '{}' on {} and {}", E_TYPE, op, a.ty.name(), b.ty.name())); }
                    a.ty
                };
                let nop = match op { "+" => OP_ADD, "-" => OP_SUB, "*" => OP_MUL, _ => OP_DIV };
                let n = self.node(want, nop, a.node as f32, b.node as f32, 0.0, 0.0);
                let (la, lb) = if want == Ty::Float {
                    (a.wgsl.clone(), b.wgsl.clone())
                } else {
                    let a_s = if a.ty == Ty::Float { format!("{}({})", want.wgsl(), a.wgsl) } else { a.wgsl.clone() };
                    let b_s = if b.ty == Ty::Float { format!("{}({})", want.wgsl(), b.wgsl) } else { b.wgsl.clone() };
                    (a_s, b_s)
                };
                Ok(Val { node: n, wgsl: format!("({} {} {})", la, op, lb), ty: want })
            }
            "<" | "<=" | ">" | ">=" | "==" | "!=" => {
                if a.ty != Ty::Float || b.ty != Ty::Float {
                    return Err(format!("{}: comparison needs scalar floats", E_TYPE));
                }
                let nop = match op { "<" => OP_LT, "<=" => OP_LE, ">" => OP_GT, ">=" => OP_GE, "==" => OP_EQ, _ => OP_NE };
                let n = self.node(Ty::Float, nop, a.node as f32, b.node as f32, 0.0, 0.0);
                Ok(Val { node: n, wgsl: format!("select(0.0, 1.0, ({} {} {}))", a.wgsl, op, b.wgsl), ty: Ty::Float })
            }
            "&&" | "||" => {
                let nop = if op == "&&" { OP_AND } else { OP_OR };
                let n = self.node(Ty::Float, nop, a.node as f32, b.node as f32, 0.0, 0.0);
                Ok(Val { node: n, wgsl: format!("select(0.0, 1.0, ({} > 0.5 {} {} > 0.5))", a.wgsl, op, b.wgsl), ty: Ty::Float })
            }
            _ => Err(format!("{}: operator '{}' not supported", E_UNSUPPORTED, op)),
        }
    }

    fn inline_call(&mut self, name: &str, args: &[Expr]) -> Result<Expr, String> {
        let f = self.funcs.get(name).cloned().ok_or_else(|| format!("{}: function '{}' is not in the LILA GLSL subset", E_UNSUPPORTED, name))?;
        if args.len() != f.params.len() {
            return Err(format!("{}: {}() expects {} args, got {}", E_TYPE, name, f.params.len(), args.len()));
        }
        let mut map: HashMap<String, Expr> = HashMap::new();
        for ((_pt, pn), a) in f.params.iter().zip(args.iter()) {
            map.insert(pn.clone(), a.clone());
        }
        let mut ret: Option<Expr> = None;
        for s in &f.body {
            match s {
                Stmt::Decl(_ty, n, e) => {
                    let se = subst_expr(e, &map);
                    map.insert(n.clone(), se);
                }
                Stmt::Return(Some(e)) => {
                    ret = Some(subst_expr(e, &map));
                    break;
                }
                Stmt::Return(None) => return Err(format!("{}: helper '{}' returns no value", E_TYPE, name)),
                _ => return Err(format!("{}: helper '{}' body only supports local declarations and return", E_UNSUPPORTED, name)),
            }
        }
        ret.ok_or_else(|| format!("{}: helper '{}' returns no value", E_TYPE, name))
    }

    fn lower_call(&mut self, name: &str, args: &[Expr]) -> Result<Val, String> {
        if name == "__ternary" {
            return Err(format!("{}: ternary expressions are outside the LILA GLSL subset", E_UNSUPPORTED));
        }
        if name == "mat3" {
            return Err(format!("{}: mat3() is only supported in mat3(uniform mat4) * vec3", E_UNSUPPORTED));
        }
        if let Some(t) = match name { "vec2" => Some(Ty::Vec2), "vec3" => Some(Ty::Vec3), "vec4" => Some(Ty::Vec4), _ => None } {
            if args.is_empty() { return Err(format!("{}: {}() needs arguments", E_SYNTAX, name)); }
            let mut parts: Vec<Val> = Vec::new();
            let mut orig: Vec<Val> = Vec::new();
            for a in args {
                let v = self.lower_expr(a)?;
                orig.push(v.clone());
                match v.ty {
                    Ty::Float => parts.push(v),
                    Ty::Vec2 | Ty::Vec3 | Ty::Vec4 => {
                        for i in 0..v.ty.lanes() { parts.push(self.comp_val(&v, i)?); }
                    }
                    _ => return Err(format!("{}: {}() argument type {}", E_TYPE, name, v.ty.name())),
                }
            }
            if parts.len() == 1 && t.lanes() > 1 {
                let p = parts.remove(0);
                let mut ps = Vec::new();
                for _ in 0..t.lanes() { ps.push(p.clone()); }
                let mut out = self.vec_ctor(t, &ps)?;
                out.wgsl = format!("{}({})", t.wgsl(), orig[0].wgsl);
                return Ok(out);
            }
            if parts.len() != t.lanes() {
                return Err(format!("{}: {}() has {} components, got {}", E_TYPE, name, t.lanes(), parts.len()));
            }
            let mut out = self.vec_ctor(t, &parts)?;
            if orig.len() != 1 || orig[0].ty != t {
                let ws: Vec<String> = orig.iter().map(|v| v.wgsl.clone()).collect();
                out.wgsl = format!("{}({})", t.wgsl(), ws.join(", "));
            }
            return Ok(out);
        }
        if name == "mat4" {
            return Err(format!("{}: mat4 constructors are outside the LILA GLSL subset (use a uniform mat4)", E_UNSUPPORTED));
        }
        if self.funcs.contains_key(name) {
            self.call_depth += 1;
            if self.call_depth > 16 { return Err(format!("{}: helper inlining recursion limit", E_UNSUPPORTED)); }
            let inlined = self.inline_call(name, args)?;
            let out = self.lower_expr(&inlined);
            self.call_depth -= 1;
            return out;
        }
        let mut nargs = Vec::new();
        let mut tys = Vec::new();
        for a in args {
            let v = self.lower_expr(a)?;
            tys.push(v.ty);
            nargs.push(v);
        }
        let arity = |want: usize| -> Result<(), String> {
            if nargs.len() != want { Err(format!("{}: {}() expects {} args, got {}", E_TYPE, name, want, nargs.len())) } else { Ok(()) }
        };
        match name {
            "dot" => {
                arity(2)?;
                if tys[0] != tys[1] || tys[0].lanes() == 0 || tys[0] == Ty::Float {
                    return Err(format!("{}: dot needs two equal vectors", E_TYPE));
                }
                let n = self.node(Ty::Float, OP_DOT, nargs[0].node as f32, nargs[1].node as f32, 0.0, 0.0);
                Ok(Val { node: n, wgsl: format!("dot({}, {})", nargs[0].wgsl, nargs[1].wgsl), ty: Ty::Float })
            }
            "normalize" => {
                arity(1)?;
                let t = tys[0];
                if !matches!(t, Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: normalize needs a vector", E_TYPE)); }
                let n = self.node(t, OP_NORMALIZE, nargs[0].node as f32, 0.0, 0.0, 0.0);
                Ok(Val { node: n, wgsl: format!("normalize({})", nargs[0].wgsl), ty: t })
            }
            "length" => {
                arity(1)?;
                let t = tys[0];
                if !matches!(t, Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: length needs a vector", E_TYPE)); }
                let n = self.node(Ty::Float, OP_LENGTH, nargs[0].node as f32, 0.0, 0.0, 0.0);
                Ok(Val { node: n, wgsl: format!("length({})", nargs[0].wgsl), ty: Ty::Float })
            }
            "max" | "min" | "pow" => {
                arity(2)?;
                let want = if tys[0] == Ty::Float { tys[1] } else { tys[0] };
                if (want != tys[0] && tys[0] != Ty::Float) || (want != tys[1] && tys[1] != Ty::Float) {
                    return Err(format!("{}: {} operand types differ", E_TYPE, name));
                }
                if want.lanes() == 0 { return Err(format!("{}: {} matrix operand", E_TYPE, name)); }
                let op = match name { "max" => OP_MAX, "min" => OP_MIN, _ => OP_POW };
                let n = self.node(want, op, nargs[0].node as f32, nargs[1].node as f32, 0.0, 0.0);
                let w = wgsl_broadcast_call(name, &nargs, &tys, want, &[false, false]);
                Ok(Val { node: n, wgsl: w, ty: want })
            }
            "clamp" => {
                arity(3)?;
                let want = if tys[0] != Ty::Float { tys[0] } else if tys[1] != Ty::Float { tys[1] } else if tys[2] != Ty::Float { tys[2] } else { Ty::Float };
                if want.lanes() == 0 { return Err(format!("{}: clamp matrix operand", E_TYPE)); }
                if (tys[0] != want && tys[0] != Ty::Float) || (tys[1] != want && tys[1] != Ty::Float) || (tys[2] != want && tys[2] != Ty::Float) {
                    return Err(format!("{}: clamp operand types differ", E_TYPE));
                }
                let n = self.node(want, OP_CLAMP, nargs[0].node as f32, nargs[1].node as f32, nargs[2].node as f32, 0.0);
                let w = wgsl_broadcast_call("clamp", &nargs, &tys, want, &[false, false, false]);
                Ok(Val { node: n, wgsl: w, ty: want })
            }
            "mix" => {
                arity(3)?;
                let want = tys[0];
                if !matches!(want, Ty::Float | Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: mix type {}", E_TYPE, want.name())); }
                if tys[1] != want || (tys[2] != want && tys[2] != Ty::Float) { return Err(format!("{}: mix operand types differ", E_TYPE)); }
                let n = self.node(want, OP_MIX, nargs[0].node as f32, nargs[1].node as f32, nargs[2].node as f32, 0.0);
                let w = wgsl_broadcast_call("mix", &nargs, &tys, want, &[false, false, true]);
                Ok(Val { node: n, wgsl: w, ty: want })
            }
            "sin" | "cos" | "exp" | "abs" | "sqrt" | "floor" | "ceil" => {
                arity(1)?;
                let t = tys[0];
                if !matches!(t, Ty::Float | Ty::Vec2 | Ty::Vec3 | Ty::Vec4) { return Err(format!("{}: {} type {}", E_TYPE, name, t.name())); }
                let op = match name {
                    "sin" => OP_SIN, "cos" => OP_COS, "exp" => OP_EXP, "abs" => OP_ABS,
                    "sqrt" => OP_SQRT, "floor" => OP_FLOOR, _ => OP_CEIL,
                };
                let n = self.node(t, op, nargs[0].node as f32, 0.0, 0.0, 0.0);
                Ok(Val { node: n, wgsl: format!("{}({})", name, nargs[0].wgsl), ty: t })
            }
            "smoothstep" => {
                arity(3)?;
                let want = if tys[0] != Ty::Float { tys[0] } else if tys[1] != Ty::Float { tys[1] } else if tys[2] != Ty::Float { tys[2] } else { Ty::Float };
                if want.lanes() == 0 { return Err(format!("{}: smoothstep matrix operand", E_TYPE)); }
                if (tys[0] != want && tys[0] != Ty::Float) || (tys[1] != want && tys[1] != Ty::Float) || (tys[2] != want && tys[2] != Ty::Float) {
                    return Err(format!("{}: smoothstep operand types differ", E_TYPE));
                }
                let n = self.node(want, OP_SMOOTHSTEP, nargs[0].node as f32, nargs[1].node as f32, nargs[2].node as f32, 0.0);
                let w = wgsl_broadcast_call("smoothstep", &nargs, &tys, want, &[false, false, false]);
                Ok(Val { node: n, wgsl: w, ty: want })
            }
            other => Err(format!("{}: function '{}' is not in the LILA GLSL subset", E_UNSUPPORTED, other)),
        }
    }

    fn lower_stmts(&mut self, stmts: &[Stmt]) -> Result<(), String> {
        for s in stmts { self.lower_stmt(s)?; }
        Ok(())
    }
    fn lower_stmt(&mut self, s: &Stmt) -> Result<(), String> {
        match s {
            Stmt::Decl(ty, name, e) => {
                let v = self.lower_expr(e)?;
                if *ty != Ty::Void && *ty != Ty::Mat3 && *ty != Ty::Mat4 && *ty != v.ty {
                    return Err(format!("{}: '{}' declared {} but initialized with {}", E_TYPE, name, ty.name(), v.ty.name()));
                }
                let tn = self.emit(v.ty, v.wgsl.clone());
                self.vals.insert(name.clone(), (v.node, v.ty));
                self.wnames.insert(name.clone(), (tn, v.ty));
                Ok(())
            }
            Stmt::Assign { name, swizzle, index, op, rhs } => {
                if index.is_some() { return Err(format!("{}: assignment to indexed value is outside the LILA GLSL subset", E_UNSUPPORTED)); }
                let rhs_v = self.lower_expr(rhs)?;
                if swizzle.is_none() && op != "=" {
                    let (old_node, old_ty) = match self.vals.get(name).copied() {
                        Some(x) => x,
                        None => return Err(format!("{}: compound assignment to undeclared '{}'", E_TYPE, name)),
                    };
                    let old_w = self.wnames.get(name).cloned().ok_or_else(|| format!("{}: missing wgsl var '{}'", E_TYPE, name))?;
                    if rhs_v.ty != old_ty && !(old_ty.lanes() > 1 && rhs_v.ty == Ty::Float) {
                        return Err(format!("{}: compound assignment to '{}' type mismatch", E_TYPE, name));
                    }
                    let bop = &op[0..op.len()-1];
                    let nop = match bop { "+" => OP_ADD, "-" => OP_SUB, "*" => OP_MUL, _ => OP_DIV };
                    let n = self.node(old_ty, nop, old_node as f32, rhs_v.node as f32, 0.0, 0.0);
                    let rw = if old_ty.lanes() > 1 && rhs_v.ty == Ty::Float {
                        format!("{}({})", old_ty.wgsl(), rhs_v.wgsl)
                    } else { rhs_v.wgsl.clone() };
                    let wexpr = format!("({} {} {})", old_w.0, bop, rw);
                    let tn = self.emit(old_ty, wexpr);
                    self.vals.insert(name.clone(), (n, old_ty));
                    self.wnames.insert(name.clone(), (tn, old_ty));
                    return Ok(());
                }
                if let Some(sw) = swizzle {
                    let old_node_t = self.vals.get(name).copied();
                    let (old_node, old_ty) = match old_node_t {
                        Some(x) => x,
                        None => return Err(format!("{}: assignment to undeclared '{}'", E_TYPE, name)),
                    };
                    let old_w = self.wnames.get(name).cloned().ok_or_else(|| format!("{}: missing wgsl var '{}'", E_TYPE, name))?;
                    let idx = self.swizzle_parts(sw, old_ty.lanes(), old_ty.name())?;
                    if idx.len() != 1 { return Err(format!("{}: multi-component assignment swizzle is unsupported", E_UNSUPPORTED)); }
                    let target = idx[0];
                    let old_val = Val { node: old_node, wgsl: old_w.0.clone(), ty: old_ty };
                    let mut parts_n = Vec::new();
                    let mut parts_w: Vec<Val> = Vec::new();
                    for i in 0..old_ty.lanes() {
                        let ov = self.comp_val(&old_val, i)?;
                        if i == target {
                            if op == "=" {
                                let rv = self.comp_val(&rhs_v, 0)?;
                                parts_n.push(Val { node: rv.node, wgsl: rv.wgsl.clone(), ty: Ty::Float });
                                parts_w.push(rv);
                            } else {
                                let bop = &op[0..op.len()-1];
                                let nop = match bop { "+" => OP_ADD, "-" => OP_SUB, "*" => OP_MUL, _ => OP_DIV };
                                let n = self.node(Ty::Float, nop, ov.node as f32, rhs_v.node as f32, 0.0, 0.0);
                                parts_n.push(Val { node: n, wgsl: format!("({} {} {})", ov.wgsl, bop, rhs_v.wgsl), ty: Ty::Float });
                                parts_w.push(Val { node: n, wgsl: format!("({} {} {})", ov.wgsl, bop, rhs_v.wgsl), ty: Ty::Float });
                            }
                        } else {
                            parts_n.push(Val { node: ov.node, wgsl: ov.wgsl.clone(), ty: Ty::Float });
                            parts_w.push(Val { node: ov.node, wgsl: ov.wgsl.clone(), ty: Ty::Float });
                        }
                    }
                    let newv = self.vec_ctor(old_ty, &parts_n)?;
                    let wparts: Vec<String> = parts_w.iter().map(|p| p.wgsl.clone()).collect();
                    let wexpr = format!("{}({})", old_ty.wgsl(), wparts.join(", "));
                    if self.varyings.contains_key(name) { return Err(format!("{}: varying swizzle assignment unsupported", E_UNSUPPORTED)); }
                    let tn = self.emit(old_ty, wexpr);
                    self.vals.insert(name.clone(), (newv.node, old_ty));
                    self.wnames.insert(name.clone(), (tn, old_ty));
                    return Ok(());
                }
                match name.as_str() {
                    "gl_Position" => {
                        if self.stage != Stage::Vertex || rhs_v.ty != Ty::Vec4 {
                            return Err(format!("{}: gl_Position must be vec4 in a vertex shader", E_TYPE));
                        }
                        let tn = self.emit(Ty::Vec4, rhs_v.wgsl.clone());
                        self.out_roots.insert("gl_Position".into(), rhs_v.node);
                        self.wnames.insert("gl_Position".into(), (tn, Ty::Vec4));
                    }
                    "gl_FragColor" => {
                        if self.stage != Stage::Fragment || rhs_v.ty != Ty::Vec4 {
                            return Err(format!("{}: gl_FragColor must be vec4 in a fragment shader", E_TYPE));
                        }
                        let tn = self.emit(Ty::Vec4, rhs_v.wgsl.clone());
                        self.out_roots.insert("gl_FragColor".into(), rhs_v.node);
                        self.wnames.insert("gl_FragColor".into(), (tn, Ty::Vec4));
                    }
                    _ => {
                        if let Some((slot, dty)) = self.varyings.get(name).copied() {
                            if self.stage != Stage::Vertex { return Err(format!("{}: varying '{}' assigned in a fragment shader", E_TYPE, name)); }
                            if rhs_v.ty != dty { return Err(format!("{}: varying '{}' is {} but assigned {}", E_TYPE, name, dty.name(), rhs_v.ty.name())); }
                            self.out_varyings.insert(name.clone(), (slot, rhs_v.node, rhs_v.ty));
                            let tn = self.emit(rhs_v.ty, rhs_v.wgsl.clone());
                            self.wnames.insert(name.clone(), (tn, rhs_v.ty));
                        } else if let Some((_, dty)) = self.vals.get(name).copied() {
                            if op != "=" { return Err(format!("{}: compound assignment only on swizzles", E_UNSUPPORTED)); }
                            if rhs_v.ty != dty { return Err(format!("{}: assignment to '{}' type mismatch ({} vs {})", E_TYPE, name, dty.name(), rhs_v.ty.name())); }
                            let tn = self.emit(dty, rhs_v.wgsl.clone());
                            self.vals.insert(name.clone(), (rhs_v.node, dty));
                            self.wnames.insert(name.clone(), (tn, dty));
                        } else {
                            return Err(format!("{}: assignment to undeclared '{}'", E_TYPE, name));
                        }
                    }
                }
                Ok(())
            }
            Stmt::If { cond, body } => {
                let c = self.lower_expr(cond)?;
                let before_vals = self.vals.clone();
                let before_w = self.wnames.clone();
                self.lower_stmts(body)?;
                let mut keys: Vec<String> = before_vals.keys().cloned().collect();
                keys.sort();
                for k in keys {
                    let old = before_vals.get(&k).unwrap().clone();
                    let new = self.vals.get(&k).cloned().unwrap_or(old);
                    let oldw = before_w.get(&k).cloned().unwrap();
                    let neww = self.wnames.get(&k).cloned().unwrap_or_else(|| oldw.clone());
                    if new.0 != old.0 || neww.0 != oldw.0 {
                        let sel = self.node(new.1, OP_SELECT, c.node as f32, new.0 as f32, old.0 as f32, 0.0);
                        let wexpr = format!("select({}, {}, ({} > 0.5))", oldw.0, neww.0, c.wgsl);
                        let tn = self.emit(new.1, wexpr);
                        self.vals.insert(k.clone(), (sel, new.1));
                        self.wnames.insert(k, (tn, new.1));
                    }
                }
                self.vals.retain(|k, _| before_vals.contains_key(k));
                self.wnames.retain(|k, _| before_w.contains_key(k));
                Ok(())
            }
            Stmt::For { var, init, cond, step, body } => {
                let start = const_eval_expr(init, &self.consts).ok_or_else(|| format!("{}: for init must be constant", E_UNSUPPORTED))?;
                let bound: f32 = match cond {
                    Expr::Bin(op, l, r) if **l == Expr::Var(var.clone()) => {
                        let b = const_eval_expr(r, &self.consts).ok_or_else(|| format!("{}: for bound must be constant", E_UNSUPPORTED))?;
                        match op.as_str() {
                            "<" => b,
                            "<=" => b + if *step > 0.0 { 1.0 } else { -1.0 },
                            _ => return Err(format!("{}: for condition must compare loop var", E_UNSUPPORTED)),
                        }
                    }
                    _ => return Err(format!("{}: for condition must be 'i < N'", E_UNSUPPORTED)),
                };
                if *step == 0.0 { return Err(format!("{}: zero for step", E_UNSUPPORTED)); }
                let before_vals = self.vals.clone();
                let before_w = self.wnames.clone();
                let mut i = start;
                let mut guard = 0;
                while (if *step > 0.0 { i < bound } else { i > bound }) {
                    guard += 1;
                    if guard > 64 { return Err(format!("{}: for loop exceeds 64 unrolled iterations", E_UNSUPPORTED)); }
                    self.consts.insert(var.clone(), i);
                    self.lower_stmts(body)?;
                    self.vals.retain(|k, _| before_vals.contains_key(k));
                    self.wnames.retain(|k, _| before_w.contains_key(k));
                    i += *step;
                }
                self.consts.remove(var);
                Ok(())
            }
            Stmt::Return(_) => Ok(()),
        }
    }
}

fn wgsl_broadcast_call(name: &str, args: &[Val], tys: &[Ty], want: Ty, scalar_ok: &[bool]) -> String {
    let mut parts = Vec::new();
    for (i, a) in args.iter().enumerate() {
        let allow_scalar = scalar_ok.get(i).copied().unwrap_or(false);
        if want.lanes() > 1 && tys[i] == Ty::Float && !allow_scalar {
            parts.push(format!("{}({})", want.wgsl(), a.wgsl));
        } else {
            parts.push(a.wgsl.clone());
        }
    }
    format!("{}({})", name, parts.join(", "))
}

/// Compile one shader into node words + WGSL using a shared slot registry.
pub fn compile_shader(src: &str, stage: Option<Stage>, reg: &mut SlotRegistry) -> Result<crate::opt::glsl::CompiledShader, String> {
    let toks = lex(src)?;
    let mut p = P { t: toks, i: 0 };
    let parsed = p.parse(stage)?;
    let stage = parsed.stage;

    let mut uniforms: HashMap<String, (u8, Ty)> = HashMap::new();
    let mut uniform_arrays: HashMap<String, usize> = HashMap::new();
    let mut attributes: HashMap<String, (u8, Ty)> = HashMap::new();
    let mut varyings: HashMap<String, (u8, Ty)> = HashMap::new();
    for d in &parsed.uniforms {
        let slot = reg.uniform_slot(&d.name, d.ty)?;
        uniforms.insert(d.name.clone(), (slot, d.ty));
        if d.array_len > 0 { uniform_arrays.insert(d.name.clone(), d.array_len); }
    }
    for d in &parsed.attributes {
        if stage != Stage::Vertex { return Err(format!("{}: attribute '{}' declared in a fragment shader", E_STAGE, d.name)); }
        let slot = reg.attr_slot(&d.name)?;
        attributes.insert(d.name.clone(), (slot, d.ty));
    }
    for d in &parsed.varyings {
        let slot = reg.varying_slot(&d.name)?;
        varyings.insert(d.name.clone(), (slot, d.ty));
    }
    let mut l = Lower {
        stage,
        nodes: Vec::new(),
        cse: HashMap::new(),
        vals: HashMap::new(),
        wnames: HashMap::new(),
        wlines: Vec::new(),
        uniforms,
        uniform_arrays,
        attrs: attributes,
        varyings,
        funcs: parsed.funcs.clone(),
        consts: HashMap::new(),
        out_varyings: HashMap::new(),
        out_roots: HashMap::new(),
        tmp: 0,
        call_depth: 0,
    };
    l.lower_stmts(&parsed.main)?;

    if stage == Stage::Vertex && !l.out_roots.contains_key("gl_Position") {
        return Err(format!("{}: vertex shader never assigns gl_Position", E_STAGE));
    }
    if stage == Stage::Fragment && !l.out_roots.contains_key("gl_FragColor") {
        return Err(format!("{}: fragment shader never assigns gl_FragColor", E_STAGE));
    }

    let meta_off = NODE_HEADER as usize + l.nodes.len() * NODE_WORDS as usize;
    let mut words: Vec<f32> = vec![0.0; NODE_HEADER as usize];
    words[0] = NODE_MAGIC;
    words[1] = if stage == Stage::Vertex { 1.0 } else { 2.0 };
    words[2] = l.nodes.len() as f32;
    words[3] = meta_off as f32;
    let root = if stage == Stage::Vertex { *l.out_roots.get("gl_Position").unwrap() } else { *l.out_roots.get("gl_FragColor").unwrap() };
    words[4] = root as f32;
    if stage == Stage::Vertex {
        let mut outs: Vec<(u8, u32)> = l.out_varyings.values().map(|(s, n, _)| (*s, *n)).collect();
        outs.sort_by_key(|x| x.0);
        for (slot, n) in outs { words[5 + slot as usize] = n as f32; }
    }
    for nd in &l.nodes { for w in nd { words.push(*w); } }

    let mut meta: Vec<f32> = Vec::new();
    meta.push(reg.uniforms.len() as f32);
    for (n, _t) in &reg.uniforms {
        meta.push(n.len() as f32);
        for b in n.bytes() { meta.push(b as f32); }
    }
    meta.push(reg.attributes.len() as f32);
    for n in &reg.attributes {
        meta.push(n.len() as f32);
        for b in n.bytes() { meta.push(b as f32); }
    }
    meta.push(reg.varyings.len() as f32);
    for n in &reg.varyings {
        meta.push(n.len() as f32);
        for b in n.bytes() { meta.push(b as f32); }
    }
    words.extend_from_slice(&meta);
    if words.len() > 20000 {
        return Err(format!("{}: shader node program is too large ({} words)", E_UNSUPPORTED, words.len()));
    }

    let mut w = String::new();
    w.push_str("// generated by LILA opt/glsl.rs (GLSL subset -> WGSL)\n");
    if !parsed.uniforms.is_empty() {
        w.push_str("struct Uniforms {\n");
        for d in &parsed.uniforms {
            if d.array_len > 0 {
                let _ = writeln!(w, "    {}: array<{}, {}>,", d.name, d.ty.wgsl(), d.array_len);
            } else {
                let _ = writeln!(w, "    {}: {},", d.name, d.ty.wgsl());
            }
        }
        w.push_str("};\n@group(0) @binding(0) var<uniform> u: Uniforms;\n");
    }
    if stage == Stage::Vertex {
        let mut inputs = Vec::new();
        for d in &parsed.attributes {
            let slot = reg.attributes.iter().position(|n| *n == d.name).unwrap_or(0);
            inputs.push(format!("@location({}) {}: {}", slot, d.name, d.ty.wgsl()));
        }
        let mut vout = String::new();
        vout.push_str("@builtin(position) pos: vec4<f32>,\n");
        for d in &parsed.varyings {
            let slot = reg.varyings.iter().position(|n| *n == d.name).unwrap_or(0);
            let _ = writeln!(vout, "    @location({}) {}: {},", slot, d.name, d.ty.wgsl());
        }
        let _ = writeln!(w, "struct VOut {{\n    {}\n}};", vout.trim_end().trim_end_matches(','));
        let _ = writeln!(w, "@vertex fn vs_main({}) -> VOut {{", inputs.join(", "));
        w.push_str("    var out: VOut;\n");
        for line in &l.wlines { w.push_str(line); w.push('\n'); }
        let pos = l.wnames.get("gl_Position").map(|x| x.0.clone()).ok_or_else(|| format!("{}: WGSL: gl_Position missing", E_STAGE))?;
        let _ = writeln!(w, "    out.pos = {};", pos);
        for d in &parsed.varyings {
            let v = l.wnames.get(&d.name).map(|x| x.0.clone())
                .ok_or_else(|| format!("{}: WGSL: vertex varying '{}' never assigned", E_STAGE, d.name))?;
            let _ = writeln!(w, "    out.{} = {};", d.name, v);
        }
        w.push_str("    return out;\n}\n");
    } else {
        let mut params = Vec::new();
        for d in &parsed.varyings {
            let slot = reg.varyings.iter().position(|n| *n == d.name).unwrap_or(0);
            params.push(format!("@location({}) {}: {}", slot, d.name, d.ty.wgsl()));
        }
        let _ = writeln!(w, "@fragment fn fs_main({}) -> @location(0) vec4<f32> {{", params.join(", "));
        for line in &l.wlines { w.push_str(line); w.push('\n'); }
        let col = l.wnames.get("gl_FragColor").map(|x| x.0.clone()).ok_or_else(|| format!("{}: WGSL: gl_FragColor missing", E_STAGE))?;
        let _ = writeln!(w, "    return {};", col);
        w.push_str("}\n");
    }
    crate::opt::wgsl::validate_wgsl(&w, if stage == Stage::Vertex { "glsl_vertex" } else { "glsl_fragment" })
        .map_err(|e| format!("{}: {}", E_WGSL, e))?;
    Ok(CompiledShader { stage, node_words: words, wgsl: w, uniforms: l.uniforms.clone(), attributes: l.attrs.clone(), varyings: l.varyings.clone() })
}

#[derive(Debug, Clone)]
pub struct CompiledShader {
    pub stage: Stage,
    pub node_words: Vec<f32>,
    pub wgsl: String,
    pub uniforms: HashMap<String, (u8, Ty)>,
    pub attributes: HashMap<String, (u8, Ty)>,
    pub varyings: HashMap<String, (u8, Ty)>,
}

/// Fresh-registry single shader compile (CLI / tests).
pub fn compile_to_wgsl(src: &str, stage: Option<Stage>) -> Result<CompiledShader, String> {
    let mut reg = SlotRegistry::new();
    compile_shader(src, stage, &mut reg)
}

/// Decode the packet's header stage (used by the frontend runtime contract).
pub fn packet_stage(words: &[f32]) -> Option<Stage> {
    match words.get(1).copied() {
        Some(v) if v == 1.0 => Some(Stage::Vertex),
        Some(v) if v == 2.0 => Some(Stage::Fragment),
        _ => None,
    }
}

pub fn lit_f32(v: f32) -> String { fmt_wgsl(v) }

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn compiles_the_gate_shaders_and_naga_accepts() {
        let vs = "attribute vec3 aPos;\nattribute vec3 aNormal;\nuniform mat4 uMVP;\nvarying vec3 vNormal;\nvarying vec3 vPos;\nvoid main() {\n gl_Position = uMVP * vec4(aPos, 1.0);\n vNormal = aNormal;\n vPos = aPos;\n}\n";
        let fs = "precision mediump float;\nuniform vec3 uColor;\nuniform float uTime;\nvarying vec3 vNormal;\nvarying vec3 vPos;\nvoid main() {\n float d = max(dot(normalize(vNormal), normalize(vec3(0.4, 0.8, 0.6))), 0.0);\n float wave = 0.5 + 0.5 * sin(uTime + vPos.x * 3.0 + vPos.y * 2.0);\n vec3 c = uColor * (0.25 + 0.75 * d) * (0.6 + 0.4 * wave);\n gl_FragColor = vec4(c, 1.0);\n}\n";
        let mut reg = SlotRegistry::new();
        let v = compile_shader(vs, None, &mut reg).expect("vs");
        let f = compile_shader(fs, None, &mut reg).expect("fs");
        assert_eq!(v.stage, Stage::Vertex);
        assert_eq!(f.stage, Stage::Fragment);
        assert!(!v.node_words.is_empty());
        assert!(f.wgsl.contains("@fragment fn fs_main"));
        assert!(v.wgsl.contains("@vertex fn vs_main"));
    }
    #[test]
    fn unsupported_glsl_fails_with_a_named_error() {
        let src = "void main() { if (true) { gl_FragColor = vec4(1.0); } }";
        let e = compile_to_wgsl(src, None).expect_err("must reject");
        assert!(e.contains(E_UNSUPPORTED), "{}", e);
    }
}
