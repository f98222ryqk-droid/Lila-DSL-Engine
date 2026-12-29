//! LILA parser — recursive descent, Pratt expressions.
//! Keywords are matched by identifier TEXT (lexer is keyword-free).

use crate::ast::*;
use crate::lexer::Tok;

pub struct Parser {
    toks: Vec<(Tok, u32, u32)>,
    pos: usize,
    pub atom_names: Vec<String>,
    /// v23.2 ERROR RECOVERY: parse errors collected instead of aborting at
    /// the first one. parse_program/parse_block record + resync; callers
    /// drain after the parse (a non-empty list means the AST is partial —
    /// never check or codegen it).
    pub errors: Vec<String>,
    /// v23.2 STRUCTS: names seen so far — `parse_field_type` resolves a
    /// non-keyword ident to Ty::Struct iff it names a declared struct.
    /// Declaration-before-use, enforced at parse time with a clean error.
    struct_names: std::collections::HashSet<String>,
    /// v53 NAMESPACES: the enclosing namespace path (empty = root). The
    /// parser records one ScopeMark per declaration made inside a
    /// namespace block (or marked `private` at the root); scope::expand
    /// consumes them before synth/check, and the checker reads the
    /// surviving marks for the typed privacy rules.
    ns_path: Vec<String>,
    /// v53: (qualified name, kind) for every entity/struct/mixin parsed so
    /// far — the parse-time TYPE-NAME clash checks were scope-blind (two
    /// namespaces may each have a `Vec2`; one namespace may not have two).
    seen_type_decls: Vec<(String, &'static str)>,
    /// v53: `private global { ... }` — the block-level marker applies to
    /// every field and array inside the block; parse_global consumes it.
    pending_global_private: bool,
    light_points: u32,
    light_spots: u32,
    light_suns: u32,
    light_2d: u32,
    particle_emitters: u32,
}

impl Parser {
    pub fn new(toks: Vec<(Tok, u32, u32)>, atom_names: Vec<String>) -> Self {
        Parser { toks, pos: 0, atom_names, errors: Vec::new(), struct_names: std::collections::HashSet::new(), ns_path: Vec::new(), seen_type_decls: Vec::new(), pending_global_private: false, light_points: 0, light_spots: 0, light_suns: 0, light_2d: 0, particle_emitters: 0 }
    }

    /// v53: the enclosing namespace path joined with "::" (None = root).
    fn cur_ns(&self) -> Option<String> {
        if self.ns_path.is_empty() { None } else { Some(self.ns_path.join("::")) }
    }

    /// v53: the qualified spelling a declaration named `name` takes in the
    /// current namespace context (root decls stay bare).
    fn qualified(&self, name: &str) -> String {
        match self.cur_ns() {
            Some(ns) => format!("{}::{}", ns, name),
            None => name.to_string(),
        }
    }

    /// v53: record a scope mark for the declaration just parsed at index
    /// `kind` — only when it needs one (inside a namespace, or `private`).
    fn mark(&mut self, p: &mut Program, kind: ScopeKind, private: bool) {
        let ns = self.cur_ns();
        if ns.is_some() || private {
            p.scope_marks.push(ScopeMark { kind, ns, private });
        }
    }

    /// v53: parse a possibly-qualified identifier (`a`, `a::b`, `a::b::c`).
    /// The joined form uses "::" — the exact separator the scope layer's
    /// mangled registry names use, so a qualified reference arrives at
    /// scope::expand already carrying its final spelling. The lexer's ident
    /// charset excludes ':', so no user identifier can contain '::'.
    fn parse_qual_ident(&mut self) -> Result<String, String> {
        let mut name = self.expect_ident()?;
        while matches!(self.peek(), Tok::ColonColon) {
            self.pos += 1;
            let seg = self.expect_ident()?;
            name.push_str("::");
            name.push_str(&seg);
        }
        Ok(name)
    }

    // Every accessor clamps to the last slot (the lexer's trailing Eof):
    // `next()` may advance pos past the final Eof (error-recovery resync
    // paths consume it), and peek/line/col then ran one past the Vec — a
    // panic on any truncated source. The clamp makes Eof sticky: reading
    // past the end returns Eof at its line:col forever, so truncated input
    // produces the normal "unexpected end" diagnostics (peek_at already
    // used exactly this pattern).
    fn peek(&self) -> &Tok { &self.toks[std::cmp::min(self.pos, self.toks.len() - 1)].0 }
    fn line(&self) -> u32 { self.toks[std::cmp::min(self.pos, self.toks.len() - 1)].1 }
    fn col(&self) -> u32 { self.toks[std::cmp::min(self.pos, self.toks.len() - 1)].2 }
    fn peek_at(&self, off: usize) -> &Tok { &self.toks[std::cmp::min(self.pos + off, self.toks.len() - 1)].0 }

    fn next(&mut self) -> Tok {
        let i = std::cmp::min(self.pos, self.toks.len() - 1);
        let t = self.toks[i].0.clone();
        self.pos += 1;
        t
    }

    fn is_kw(&self, s: &str) -> bool {
        matches!(self.peek(), Tok::Ident(name) if name == s)
    }


    /// v86: is the token AFTER the current one the keyword `s`? (used by
    /// `math fn` — two-keyword decls must not eat `math` alone)
    fn peek_kw_is(&self, s: &str) -> bool {
        if self.pos + 1 >= self.toks.len() {
            return false;
        }
        matches!(&self.toks[self.pos + 1].0, Tok::Ident(name) if name == s)
    }

    fn eat_kw(&mut self, s: &str) -> bool {
        if self.is_kw(s) { self.pos += 1; true } else { false }
    }

    fn err(&self, msg: &str) -> String {
        format!("parse error at line {}:{}: {} (found {:?})", self.line(), self.col(), msg, self.peek())
    }

    fn expect(&mut self, t: Tok) -> Result<(), String> {
        if *self.peek() == t { self.pos += 1; Ok(()) }
        else { Err(self.err(&format!("expected {:?}", t))) }
    }

    fn expect_ident(&mut self) -> Result<String, String> {
        match self.next() {
            Tok::Ident(s) => Ok(s),
            other => Err(format!("parse error at line {}:{}: expected identifier, found {:?}", self.line(), self.col(), other)),
        }
    }

    fn expect_atom(&mut self) -> Result<u16, String> {
        match self.next() {
            Tok::Atom(a) => Ok(a),
            other => Err(format!("parse error at line {}:{}: expected #atom, found {:?}", self.line(), self.col(), other)),
        }
    }

    fn accept_semi_or_comma(&mut self) {
        // newline-separated items: separators optional
        if matches!(self.peek(), Tok::Semi | Tok::Comma) { self.pos += 1; }
    }

    // ---------------- top level ----------------

    /// Keywords that can start a top-level declaration (the recovery
    /// resync targets).
    const TOP_LEVEL_KWS: [&'static str; 31] = [
        "game", "sound", "key", "text", "scene", "sprite", "music", "sfx",
        "anim", "entity", "particles", "mixin", "pool", "dict", "queue",
        "stack", "collide", "level", "signal", "global", "table", "fsm", "sdf", "fn",
        "struct", "mesh", "style", "render", "world", "entities", "lighting",
    ];

    /// Skip forward to the next plausibly-parseable top-level declaration:
    /// balanced braces/parens/brackets are stepped over; at depth 0 a decl
    /// keyword (or EOF) stops the scan. Returns false at EOF.
    fn sync_top_level(&mut self) -> bool {
        let mut depth: i32 = 0;
        while !matches!(self.peek(), Tok::Eof) {
            if depth == 0 {
                if let Tok::Ident(name) = self.peek() {
                    if Self::TOP_LEVEL_KWS.contains(&name.as_str()) {
                        return true;
                    }
                }
            }
            match self.peek() {
                Tok::LBrace | Tok::LParen | Tok::LBracket => depth += 1,
                Tok::RBrace | Tok::RParen | Tok::RBracket
                    if depth > 0 => { depth -= 1; }
                _ => {}
            }
            self.pos += 1;
        }
        false
    }

    /// Skip to just past the end of a broken statement: a depth-0 Semi is
    /// consumed and stops the scan; a depth-0 RBrace stops WITHOUT being
    /// consumed (the enclosing block still closes). Returns false at EOF.
    fn sync_stmt(&mut self) -> bool {
        let mut depth: i32 = 0;
        while !matches!(self.peek(), Tok::Eof) {
            match self.peek() {
                Tok::LBrace | Tok::LParen | Tok::LBracket => depth += 1,
                Tok::Semi if depth == 0 => { self.pos += 1; return true; }
                Tok::RBrace if depth == 0 => return true,
                Tok::RBrace | Tok::RParen | Tok::RBracket
                    if depth > 0 => { depth -= 1; }
                _ => {}
            }
            self.pos += 1;
        }
        false
    }

    pub fn parse_program(&mut self) -> Result<Program, String> {
        let mut p = Program::default();
        while !matches!(self.peek(), Tok::Eof) {
            // v23.2 ERROR RECOVERY: each declaration parses independently —
            // a failure is recorded, the parser resyncs to the next top-level
            // keyword, and the round continues so ONE compile reports every
            // syntax error instead of the first.
            let res: Result<(), String> =
                if self.eat_kw("game") { self.parse_game(&mut p) }
            else if self.eat_kw("sound") { self.parse_sound(&mut p) }
            else if self.eat_kw("key") { self.parse_key(&mut p) }
            else if self.eat_kw("text") { self.parse_text(&mut p) }
            else if self.eat_kw("scene") { self.parse_scene(&mut p) }
            else if self.eat_kw("sprite") { self.parse_sprite(&mut p) }
            else if self.eat_kw("music") { self.parse_music(&mut p) }
            else if self.eat_kw("sfx") && matches!(self.peek(), Tok::Atom(_)) { self.parse_sfx(&mut p) }
            else if self.eat_kw("anim") { self.parse_anim(&mut p) }
            else if self.eat_kw("entity") {
                let ei = p.entities.len();
                self.parse_entity(&mut p).map(|_| self.mark(&mut p, ScopeKind::Entity { ei }, false))
            }
            else if self.eat_kw("particles") && matches!(self.peek(), Tok::Atom(_)) { self.parse_particles(&mut p) }
            else if self.eat_kw("mixin") {
                let mi = p.mixins.len();
                self.parse_mixin(&mut p).map(|_| self.mark(&mut p, ScopeKind::Mixin { mi }, false))
            }
            else if self.eat_kw("pool") {
                let pi = p.pools.len();
                self.parse_pool(&mut p).map(|_| self.mark(&mut p, ScopeKind::Pool { pi }, false))
            }
            else if self.eat_kw("dict") {
                let di = p.dicts.len();
                self.parse_dict(&mut p).map(|_| self.mark(&mut p, ScopeKind::Dict { di }, false))
            }
            else if self.eat_kw("queue") { self.parse_queue_stack(&mut p, true) }
            else if self.eat_kw("stack") { self.parse_queue_stack(&mut p, false) }
            else if self.eat_kw("collide") { self.parse_collide(&mut p) }
            else if self.eat_kw("level") && matches!(self.peek(), Tok::Atom(_)) { self.parse_level(&mut p) }
            else if self.eat_kw("signal") && matches!(self.peek(), Tok::Atom(_)) { self.parse_signal(&mut p) }
            else if self.eat_kw("global") { self.parse_global(&mut p) }
            else if self.eat_kw("table") { self.parse_table(&mut p) }
            else if self.eat_kw("fsm") && matches!(self.peek(), Tok::Atom(_)) { self.parse_fsm().map(|f| p.fsms.push(f)) }
            else if self.eat_kw("sdf") && matches!(self.peek(), Tok::Atom(_)) { self.parse_sdf().map(|d| p.sdfs.push(d)) }
            // v77 OPT_RENDER: the dev-time declaration blocks (docs/OPT_RENDER.md
            // sections 3-4). Same posture as `sdf`: parsed here, consumed by
            // `lilac render`, ZERO .libyte bytes.
            else if self.eat_kw("style") && matches!(self.peek(), Tok::Atom(_)) { self.parse_style().map(|d| p.styles.push(d)) }
            else if self.eat_kw("render") && matches!(self.peek(), Tok::Atom(_)) { self.parse_render().map(|d| p.renders.push(d)) }
            // v83 OPT_RENDER v2 — the World & Visual Semantics blocks
            // (docs/OPT_RENDER.md section 14): `world` opts the cart into
            // the v2 synthesis; `entities`/`lighting` refine it. Dev-time
            // only, zero .libyte bytes (the render/style posture).
            else if self.eat_kw("world") && matches!(self.peek(), Tok::LBrace) { self.parse_world(&mut p) }
            else if self.eat_kw("entities") && matches!(self.peek(), Tok::LBrace) { self.parse_entities_v2(&mut p) }
            else if self.eat_kw("lighting") && matches!(self.peek(), Tok::LBrace) { self.parse_lighting(&mut p) }
            else if self.eat_kw("fsm") || self.eat_kw("sdf") {
                Err(self.err("fsm/sdf need a #name"))
            }
            else if self.eat_kw("style") || self.eat_kw("render") {
                Err(self.err("style/render need a #name"))
            }
            else if self.eat_kw("fn") {
                let fi = p.fns.len();
                self.parse_fn(false).map(|f| { self.mark(&mut p, ScopeKind::Fn { fi }, false); p.fns.push(f) })
            }
            // v86 CUSTOM MATH: `math fn name(p: fixed) { return expr; }` —
            // the pure inlined fn (see compiler/src/mathfn.rs for the laws)
            else if self.is_kw("math") && self.peek_kw_is("fn") {
                self.pos += 2; // math + fn
                let fi = p.fns.len();
                self.parse_fn(true).map(|f| { self.mark(&mut p, ScopeKind::Fn { fi }, false); p.fns.push(f) })
            }
            // v23.2 STRUCTS: user records — flattened away by synth before
            // the checker sees anything.
            else if self.eat_kw("struct") {
                let si = p.structs.len();
                self.parse_struct(&mut p).map(|_| self.mark(&mut p, ScopeKind::Struct { si }, false))
            }
            // v23.2 MESH IMPORT: `mesh cube from "pyramid.obj" scale 1.0;`
            else if self.eat_kw("mesh") { self.parse_mesh(&mut p) }
            // v53 NAMESPACES: `namespace N { ... }` — library scope blocks.
            // Everything inside resolves through the scope layer and the
            // block is GONE by the time synth runs (compile-away: the
            // .libyte of a namespaced cart is byte-identical to the same
            // declarations spelled flat at the root).
            else if self.eat_kw("namespace") { self.parse_namespace(&mut p) }
            // v53 VISIBILITY: `private fn f` / `private entity E` / ... —
            // only meaningful INSIDE a namespace (at the root, everything
            // is already visible to everything; a marker that protects
                       // nothing is a mistake worth naming).
            else if self.is_kw("private") && matches!(self.peek_at(1), Tok::Ident(_)) {
                Err("'private' only means something inside a namespace — at the root every declaration is already visible everywhere (wrap it in a `namespace N { ... }` block)".to_string())
            }
            else { Err(self.err("expected a top-level declaration")) };
            if let Err(e) = res {
                self.errors.push(e);
                if !self.sync_top_level() { break; }
            }
        }
        Ok(p)
    }

    /// v53 NAMESPACES: `namespace N { ... }` — a library scope block. The
    /// members parse into the SHARED Program vectors in source order (the
    /// declaration order is what the wire's indices follow — a namespaced
    /// cart and its flat spelling produce byte-identical .libyte), each
    /// carrying a ScopeMark with the enclosing path. Nesting is allowed:
    /// `namespace a { namespace b { ... } }` gives the path `a::b`.
    fn parse_namespace(&mut self, p: &mut Program) -> Result<(), String> {
        let name = self.expect_ident()?;
        self.expect(Tok::LBrace)?;
        self.ns_path.push(name);
        let r = self.parse_ns_members(p);
        self.ns_path.pop();
        r?;
        self.expect(Tok::RBrace)?;
        Ok(())
    }

    /// The member loop inside one namespace block. Namespaces hold LIBRARY
    /// declarations — the kinds whose collisions are the 100k-line friction
    /// (entities, globals, fns, arrays, pools, dicts, structs, mixins).
    /// Host-level blocks (game/sprite/music/scene/table/collide/...) are
    /// ROOT-ONLY: they are the engine's global contract, and firing here —
    /// by name, at the offending line — beats letting them silently land
    /// outside the scope the author intended.
    fn parse_ns_members(&mut self, p: &mut Program) -> Result<(), String> {
        while !matches!(self.peek(), Tok::RBrace | Tok::Eof) {
            self.parse_ns_member(p, false)?;
        }
        Ok(())
    }

    fn parse_ns_member(&mut self, p: &mut Program, private: bool) -> Result<(), String> {
        let private = private || {
            let m = self.is_kw("private") && matches!(self.peek_at(1), Tok::Ident(_));
            if m { self.pos += 1; }
            m
        };
        if self.eat_kw("namespace") {
            if private {
                return Err("a namespace block is a scope, not a member — it cannot be `private` (mark the declarations inside it instead)".into());
            }
            return self.parse_namespace(p);
        }
        if self.eat_kw("entity") {
            let ei = p.entities.len();
            return self.parse_entity(p).map(|_| self.mark(p, ScopeKind::Entity { ei }, private));
        }
        if self.eat_kw("fn") {
            let fi = p.fns.len();
            return self.parse_fn(false).map(|f| { self.mark(p, ScopeKind::Fn { fi }, private); p.fns.push(f) });
        }
        // v86 CUSTOM MATH (namespaced math fns register under their simple
        // name — the expression namespace is flat)
        if self.is_kw("math") && self.peek_kw_is("fn") {
            self.pos += 2;
            let fi = p.fns.len();
            return self.parse_fn(true).map(|f| { self.mark(p, ScopeKind::Fn { fi }, private); p.fns.push(f) });
        }
        if self.eat_kw("global") {
            // the block-level marker rides a parser flag (parse_global owns
            // the field/array loop and ORs it into every mark it records)
            self.pending_global_private = private;
            let r = self.parse_global(p);
            self.pending_global_private = false;
            return r;
        }
        if self.eat_kw("struct") {
            let si = p.structs.len();
            return self.parse_struct(p).map(|_| self.mark(p, ScopeKind::Struct { si }, private));
        }
        if self.eat_kw("mixin") {
            let mi = p.mixins.len();
            return self.parse_mixin(p).map(|_| self.mark(p, ScopeKind::Mixin { mi }, private));
        }
        if self.eat_kw("pool") {
            let pi = p.pools.len();
            return self.parse_pool(p).map(|_| self.mark(p, ScopeKind::Pool { pi }, private));
        }
        if self.eat_kw("dict") {
            let di = p.dicts.len();
            return self.parse_dict(p).map(|_| self.mark(p, ScopeKind::Dict { di }, private));
        }
        if self.eat_kw("queue") { return self.parse_queue_stack(p, true); }
        if self.eat_kw("stack") { return self.parse_queue_stack(p, false); }
        // root-only blocks: name the offender, quote the law
        for kw in ["game", "sound", "key", "text", "scene", "sprite", "music",
                   "sfx", "anim", "particles", "table", "collide", "level",
                   "signal", "fsm", "sdf", "mesh"] {
            if self.is_kw(kw) {
                return Err(format!(
                    "'{}' blocks are host-level declarations — they live at the root namespace, outside any `namespace N {{ ... }}` block",
                    kw));
            }
        }
        Err(self.err("expected a namespace member declaration (entity / fn / global / struct / mixin / pool / dict / queue / stack / namespace)"))
    }

    fn parse_game(&mut self, p: &mut Program) -> Result<(), String> {
        let mut g = GameDecl { title: String::new(), width: 512, height: 512, wrap: true,
                               world_w: None, world_h: None, capacity: None, optimize: false,
                               mem_mb: None, reflection: false, spatial: true };
        self.expect(Tok::LBrace)?;
        while !matches!(self.peek(), Tok::RBrace) {
            let k = self.expect_ident()?;
            if k == "capacity" && matches!(self.peek(), Tok::LBrace) {
                // capacity { entities: N } — how many live entities per
                // type this game is built for (drives the engine build
                // profile; default 512). Brace form: no colon.
                self.next(); // consume LBrace
                while !matches!(self.peek(), Tok::RBrace) {
                    let ck = self.expect_ident()?;
                    self.expect(Tok::Colon)?;
                    match ck.as_str() {
                        "entities" => {
                            let v = self.parse_int_pt()? as u32;
                            g.capacity = Some(v);
                        }
                        // v20 SCALE: the memory tier (flat image size, MB).
                        // 0 = the engine default. The loader checks it against
                        // the build profile — loud, never silent.
                        "mem" => {
                            let v = self.parse_int_pt()? as u32;
                            g.mem_mb = Some(v);
                        }
                        other => return Err(format!("line {}:{}: unknown capacity field '{}'", self.line(), self.col(), other)),
                    }
                    self.accept_semi_or_comma();
                }
                self.expect(Tok::RBrace)?;
                self.accept_semi_or_comma();
                continue;
            }
            self.expect(Tok::Colon)?;
            match k.as_str() {
                "title" => {
                    g.title = match self.next() {
                        Tok::Str(s) => s,
                        other => return Err(format!("line {}:{}: title needs a string, found {:?}", self.line(), self.col(), other)),
                    };
                }
                "width" => g.width = self.parse_int_pt()? as u32,
                "height" => g.height = self.parse_int_pt()? as u32,
                "wrap" => g.wrap = self.expect_bool()?,
                // v8 OPTIMIZER: opt into the full compile-time pipeline
                // (bit-width synthesis + cache-line SoA repacking). Default
                // false: legacy games keep byte-identical .libyte output.
                "optimize" => g.optimize = self.expect_bool()?,
                // v20 REFLECTION: ship the names trailer (host-side labels)
                "reflection" => g.reflection = self.expect_bool()?,
                // v24 SPATIAL COLLIDE: false = legacy nested-loop lowering (the
                // differential A/B knob for the spatial-hash service)
                "spatial" => g.spatial = self.expect_bool()?,
                // v7: simulation bounds — a world larger than the screen is a
                // scrolling world driven by camera(x, y). Defaults: world == screen.
                "world_w" => {
                    let v = self.parse_int_pt()? as u32;
                    g.world_w = Some(v);
                }
                "world_h" => {
                    let v = self.parse_int_pt()? as u32;
                    g.world_h = Some(v);
                }
                other => return Err(format!("line {}:{}: unknown game field '{}'", self.line(), self.col(), other)),
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        p.game = Some(g);
        Ok(())
    }

    fn parse_sound(&mut self, p: &mut Program) -> Result<(), String> {
        self.expect(Tok::LBrace)?;
        while !matches!(self.peek(), Tok::RBrace) {
            p.sound_atoms.push(self.expect_atom()?);
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        Ok(())
    }

    fn parse_key(&mut self, p: &mut Program) -> Result<(), String> {
        self.expect(Tok::LBrace)?;
        while !matches!(self.peek(), Tok::RBrace) {
            p.key_atoms.push(self.expect_atom()?);
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        Ok(())
    }

    fn parse_text(&mut self, p: &mut Program) -> Result<(), String> {
        self.expect(Tok::LBrace)?;
        while !matches!(self.peek(), Tok::RBrace) {
            let a = self.expect_atom()?;
            // v56 LOCALE VARIANTS: `#a@N: "..."` — the SAME text handle,
            // a per-locale override. Locale 0 is the un-suffixed default
            // AND the fallback law; the @0 form is a tautology the parser
            // rejects (spell the default without the tag).
            let loc: u8 = if matches!(self.peek(), Tok::At) {
                self.pos += 1;
                let n = match self.next() {
                    Tok::Int(n) => n,
                    other => return Err(format!("line {}:{}: text locale tag needs a number (1..=63), found {:?}", self.line(), self.col(), other)),
                };
                if n == 0 {
                    return Err(format!("line {}:{}: text locale @0 is the default — declare it un-suffixed (`#atom: ...`)", self.line(), self.col()));
                }
                if n > 63 {
                    return Err(format!("line {}:{}: text locale @{} out of range 1..=63 (a build's MAX_LOCALES carries 16/32/64 — the loader enforces the build's cap)", self.line(), self.col(), n));
                }
                n as u8
            } else {
                0
            };
            self.expect(Tok::Colon)?;
            let s = match self.next() {
                Tok::Str(s) => s,
                other => return Err(format!("line {}:{}: text atom needs a string, found {:?}", self.line(), self.col(), other)),
            };
            if loc == 0 {
                p.text_atoms.push((a, s));
            } else {
                p.text_variants.push((a, loc, s));
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        Ok(())
    }

    fn parse_scene(&mut self, p: &mut Program) -> Result<(), String> {
        self.expect(Tok::LBrace)?;
        while !matches!(self.peek(), Tok::RBrace) {
            let a = self.expect_atom()?;
            self.expect(Tok::Colon)?;
            // v53: scene fns are HOST entry points — they live at the root
            // namespace (init/start/update/draw are checked in parse_fn).
            // Parse the whole (possibly qualified) name so the fire cites
            // exactly what the author wrote.
            let f = self.parse_qual_ident()?;
            if f.contains("::") {
                return Err(format!("line {}:{}: scene fn '{}' is a host entry point — entry fns live at the root namespace, outside any `namespace N {{ ... }}` block", self.line(), self.col(), f));
            }
            p.scene_atoms.push((a, f));
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        Ok(())
    }

    fn parse_int_pt(&mut self) -> Result<i32, String> {
        let mut sign = 1i64;
        if matches!(self.peek(), Tok::Minus) { self.pos += 1; sign = -1; }
        match self.next() {
            Tok::Int(v) => Ok((sign * v as i64) as i32),
            other => Err(format!("line {}:{}: expected integer coordinate, found {:?}", self.line(), self.col(), other)),
        }
    }

    fn parse_sprite(&mut self, p: &mut Program) -> Result<(), String> {
        let atom = self.expect_atom()?;
        self.expect(Tok::LParen)?;
        // hit radius: syntactic (documented grammar `sprite #x (12)`) but
        // unused by the engine — collision radii are data fields now.
        // Consumed and validated, never stored.
        let _radius = match self.next() {
            Tok::Int(v) => v,
            other => return Err(format!("line {}:{}: sprite hit radius expected, found {:?}", self.line(), self.col(), other)),
        };
        self.expect(Tok::RParen)?;
        self.expect(Tok::LBrace)?;
        let mut polys = Vec::new();
        while !matches!(self.peek(), Tok::RBrace) {
            if !self.eat_kw("poly") { return Err(self.err("expected 'poly' in sprite body")); }
            self.expect(Tok::LBracket)?;
            let mut pts = Vec::new();
            while !matches!(self.peek(), Tok::RBracket) {
                let x = self.parse_int_pt()?;
                self.expect(Tok::Comma)?;
                let y = self.parse_int_pt()?;
                pts.push((x, y));
                if matches!(self.peek(), Tok::Comma) { self.pos += 1; }
            }
            self.expect(Tok::RBracket)?;
            if pts.len() < 3 { return Err(self.err("poly needs at least 3 points")); }
            let mut poly = PolyDecl { pts, fill: 0xFFFFFFFF, grad: None, add: false, pat: Pat::Flat };
            loop {
                if self.eat_kw("fill") {
                    self.expect(Tok::Colon)?;
                    poly.fill = self.expect_hex()?;
                } else if self.eat_kw("grad") {
                    self.expect(Tok::Colon)?;
                    poly.grad = Some(self.expect_hex()?);
                } else if self.eat_kw("add") {
                    self.expect(Tok::Colon)?;
                    poly.add = self.expect_bool()?;
                } else if self.eat_kw("pat") {
                    self.expect(Tok::Colon)?;
                    let w = self.expect_ident()?;
                    poly.pat = match w.as_str() {
                        "flat" => Pat::Flat,
                        "noise" => Pat::Noise,
                        other => return Err(format!("unknown pattern '{}'", other)),
                    };
                } else { break; }
            }
            polys.push(poly);
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        p.sprites.push(SpriteDecl { atom, polys });
        Ok(())
    }

    fn expect_hex(&mut self) -> Result<u32, String> {
        match self.next() {
            Tok::Int(v) => Ok(v),
            other => Err(format!("line {}:{}: expected hex color literal, found {:?}", self.line(), self.col(), other)),
        }
    }

    fn expect_bool(&mut self) -> Result<bool, String> {
        match self.next() {
            Tok::Ident(s) if s == "true" => Ok(true),
            Tok::Ident(s) if s == "false" => Ok(false),
            other => Err(format!("line {}:{}: expected true/false, found {:?}", self.line(), self.col(), other)),
        }
    }

    fn parse_note_step(&mut self) -> Result<Step, String> {
        match self.next() {
            Tok::Dot => Ok(Step::Silence),
            Tok::Minus => Ok(Step::Hold),
            Tok::Ident(s) if s == "x" => Ok(Step::Hit),
            Tok::Ident(s) => {
                // note like C4, E2, B8
                let bytes = s.as_bytes();
                if bytes.len() < 2 || bytes.len() > 2 {
                    return Err(format!("line {}:{}: bad note '{}' (use e.g. C4)", self.line(), self.col(), s));
                }
                let semi = match bytes[0] {
                    b'C' => 0, b'D' => 2, b'E' => 4, b'F' => 5,
                    b'G' => 7, b'A' => 9, b'B' => 11,
                    _ => return Err(format!("line {}:{}: bad note letter in '{}'", self.line(), self.col(), s)),
                };
                let oct = (bytes[1] as char).to_digit(10).unwrap_or(0);
                if !(1..=8).contains(&oct) {
                    return Err(format!("line {}:{}: bad octave in '{}' (1..8)", self.line(), self.col(), s));
                }
                Ok(Step::Note((((oct - 1) * 12) + semi) as u8))
            }
            other => Err(format!("line {}:{}: bad music step, found {:?}", self.line(), self.col(), other)),
        }
    }

    fn parse_music(&mut self, p: &mut Program) -> Result<(), String> {
        let atom = self.expect_atom()?;
        let mut bpm = 120u32;
        let mut voices = Vec::new();
        self.expect(Tok::LBrace)?;
        while !matches!(self.peek(), Tok::RBrace) {
            let kw = self.expect_ident()?;
            self.expect(Tok::Colon)?;
            match kw.as_str() {
                "bpm" => {
                    bpm = match self.next() {
                        Tok::Int(v) => v,
                        other => return Err(format!("line {}:{}: bpm needs int, found {:?}", self.line(), self.col(), other)),
                    };
                }
                "square" | "tri" | "noise" | "saw" => {
                    let wave = match kw.as_str() {
                        "square" => Wave::Square, "tri" => Wave::Tri,
                        "noise" => Wave::Noise, _ => Wave::Saw,
                    };
                    let mut vol = 12u8;
                    self.expect(Tok::LBracket)?;
                    let mut steps = Vec::new();
                    while !matches!(self.peek(), Tok::RBracket) {
                        steps.push(self.parse_note_step()?);
                    }
                    // format contract: the runtime stores 16 steps per voice
                    // (40B voice slot) — reject loudly at parse time
                    if steps.len() > 16 {
                        return Err(format!("line {}:{}: music voice '{}' has {} steps (max 16 per voice)",
                            self.line(), self.col(), kw, steps.len()));
                    }
                    self.expect(Tok::RBracket)?;
                    // optional trailing vol: N before separator
                    if self.eat_kw("vol") {
                        self.expect(Tok::Colon)?;
                        vol = match self.next() {
                            Tok::Int(v) if v <= 15 => v as u8,
                            _ => return Err(format!("line {}:{}: vol must be 0..15", self.line(), self.col())),
                        };
                    }
                    voices.push(VoiceDecl { wave, steps, vol });
                }
                other => return Err(format!("line {}:{}: unknown music field '{}'", self.line(), self.col(), other)),
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        p.music.push(MusicDecl { atom, bpm, voices });
        Ok(())
    }

    fn parse_sfx(&mut self, p: &mut Program) -> Result<(), String> {
        let atom = self.expect_atom()?;
        let mut d = SfxDecl { atom, wave: Wave::Square, freq: 440, sweep: 0, decay: 20, vol: 10, from: None };
        self.expect(Tok::LBrace)?;
        while !matches!(self.peek(), Tok::RBrace) {
            let k = self.expect_ident()?;
            self.expect(Tok::Colon)?;
            match k.as_str() {
                "wave" => {
                    let w = self.expect_ident()?;
                    d.wave = match w.as_str() {
                        "square" => Wave::Square, "tri" => Wave::Tri,
                        "noise" => Wave::Noise, "saw" => Wave::Saw,
                        other => return Err(format!("line {}:{}: unknown wave '{}'", self.line(), self.col(), other)),
                    };
                }
                "freq" => d.freq = self.parse_int_pt()?,
                "sweep" => d.sweep = self.parse_int_pt()?,
                "decay" => d.decay = self.parse_int_pt()?,
                "vol" => {
                    let v = self.parse_int_pt()?;
                    if !(0..=15).contains(&v) { return Err(format!("line {}:{}: sfx vol must be 0..15", self.line(), self.col())); }
                    d.vol = v as u32;
                }
                // v8 OPTIMIZER subsystem 4: build-time WAV synthesis source.
                // The path is read ONCE at compile time; the .libyte carries
                // only the fitted parameters (no strings, no samples).
                "from" => {
                    let s = match self.next() {
                        Tok::Str(s) => s,
                        other => return Err(format!("line {}:{}: sfx from: needs a path string, found {:?}", self.line(), self.col(), other)),
                    };
                    d.from = Some(s);
                }
                other => return Err(format!("line {}:{}: unknown sfx field '{}'", self.line(), self.col(), other)),
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        p.sfx.push(d);
        Ok(())
    }

    fn parse_anim(&mut self, p: &mut Program) -> Result<(), String> {
        let atom = self.expect_atom()?;
        self.expect(Tok::LBrace)?;
        if !self.eat_kw("keys") { return Err(self.err("anim needs 'keys:'")); }
        self.expect(Tok::Colon)?;
        self.expect(Tok::LBracket)?;
        let mut keys = Vec::new();
        while !matches!(self.peek(), Tok::RBracket) {
            self.expect(Tok::LParen)?;
            let t = match self.next() {
                Tok::Int(v) => v,
                other => return Err(format!("line {}:{}: anim key time expected, found {:?}", self.line(), self.col(), other)),
            };
            self.expect(Tok::Comma)?;
            let mut sign = 1i64;
            if matches!(self.peek(), Tok::Minus) { self.pos += 1; sign = -1; }
            let val = match self.next() {
                Tok::Int(v) => sign * v as i64,
                Tok::Fix(f) => f as i64,
                other => return Err(format!("line {}:{}: anim key value expected, found {:?}", self.line(), self.col(), other)),
            };
            self.expect(Tok::RParen)?;
            keys.push((t, val as i32));
            if matches!(self.peek(), Tok::Comma) { self.pos += 1; }
        }
        self.expect(Tok::RBracket)?;
        self.expect(Tok::RBrace)?;
        if keys.is_empty() { return Err(self.err("anim needs at least one key")); }
        // monotone t check
        for w in keys.windows(2) {
            if w[1].0 <= w[0].0 { return Err(self.err("anim key times must be strictly increasing")); }
        }
        p.anims.push(AnimDecl { atom, keys });
        Ok(())
    }

    fn parse_field_type(&mut self) -> Result<Ty, String> {
        // v53: type names may be qualified (`p: a::Vec2`, `e: b::Bullet`) —
        // the joined spelling flows to the scope layer, which resolves it
        // (and flips Entity<->Struct variants when the member says so).
        let name = self.parse_qual_ident()?;
        match name.as_str() {
            "fixed" => Ok(Ty::Fixed),
            "f32" => Ok(Ty::F32),
            // spec [[ir_type]] sector_f32: the front's position spelling,
            // stored as the same native binary32 lane
            "sector_f32" => Ok(Ty::F32),
            "f64" => Ok(Ty::F64), // v23 TIER-1: marks the fn/type as Tier-1
            "dd" => Ok(Ty::DD),   // F6: double-double params/returns
            // v54 (P26.4 rung 2): the 64-bit integer scalars. WIDE types —
            // two stack cells, 64-bit field windows, strict arithmetic.
            // The explicit literal arms sit BEFORE the u<N>/s<N> width
            // parser so `u64`/`i64` can never fall into the 1..16 sub-word
            // family (a different storage class entirely).
            "i64" => Ok(Ty::I64),
            "u64" => Ok(Ty::U64),
            "vec4fixed" => Ok(Ty::Vec4Fixed), // v23 STEP 5: SIMD type, Tier-0
            "vec4u8" => Ok(Ty::Vec4U8),       // v23 STEP 5: SIMD type, Tier-0
            "thread" => {
                // v23.1 HONEST GATE: thread<T> was scaffolding — the type
                // parsed and laid out, but NO spawn/join/await statement
                // ever existed, so a thread<T> handle could never be
                // produced. A loud rejection beats a dead type (re-enable
                // when the VM gains a real job API).
                Err("the thread<T> type is reserved for a future version (no spawn/join exists yet) — the engine's parallel systems run automatically on proven-disjoint update groups".to_string())
            }
            "bool" => Ok(Ty::Bool),
            "ang" => Ok(Ty::Ang),
            "u" => Ok(Ty::UInt(0)),  // 0 = infer marker
            "s" => Ok(Ty::SInt(0)),
            other => {
                if let Some(digits) = other.strip_prefix('u') {
                    let w: u8 = digits.parse().map_err(|_| format!("bad width in '{}'", other))?;
                    if !(1..=16).contains(&w) { return Err(format!("u{} width out of range 1..16", w)); }
                    return Ok(Ty::UInt(w));
                }
                if let Some(digits) = other.strip_prefix('s') {
                    let w: u8 = digits.parse().map_err(|_| format!("bad width in '{}'", other))?;
                    if !(1..=16).contains(&w) { return Err(format!("s{} width out of range 1..16", w)); }
                    return Ok(Ty::SInt(w));
                }
                // v23.2 STRUCTS: a declared struct name wins over the entity
                // fallback (a name may not be both — synth rejects dupes).
                if self.struct_names.contains(&name) {
                    return Ok(Ty::Struct(name));
                }
                Ok(Ty::Entity(name)) // entity-typed helper param — checker validates
            }
        }
    }

    fn parse_field(&mut self) -> Result<FieldDecl, String> {
        // v53 NAMESPACES: `private hp: u8` — the visibility marker. A field
        // literally NAMED "private" still parses (`private: u8`) — the colon
        // that always follows a field name disambiguates, the same trick
        // `fsm:` and `use:` already use.
        let private = self.is_kw("private") && !matches!(self.peek_at(1), Tok::Colon);
        if private { self.pos += 1; }
        let cold = self.eat_kw("cold");
        let name = self.expect_ident()?;
        self.expect(Tok::Colon)?;
        let ty = self.parse_field_type()?;
        let mut f = FieldDecl { name, ty, default_int: None, default_fix: None, default_bool: None, cold, private };
        if matches!(self.peek(), Tok::Eq) {
            self.pos += 1;
            match self.next() {
                Tok::Int(v) => f.default_int = Some(v as i64),
                Tok::Fix(v) => f.default_fix = Some(v),
                Tok::F32(bits) => f.default_int = Some(bits as i64), // raw IEEE bits
                // v23 TIER-1: f64 default. Stored as raw IEEE bits.
                // The low 32 bits ride default_int (the existing field);
                // the high 32 bits would need a new field — for now, only
                // the low bits are stored (sufficient for the tier purity
                // machinery to fire; full f64 codegen is the next step).
                Tok::F64(bits) => f.default_int = Some(bits as i64),
                // v54: 64-bit integer defaults fire LOUDLY — the tf record's
                // default field is ONE 32-bit cell wide by design (the same
                // law f64/vec4fixed pool fields already fire). A silent
                // truncation would default an i64 field to its low cell
                // only — the exact corruption class this gate exists for.
                Tok::I64(_) | Tok::U64(_) => {
                    return Err(format!("line {}:{}: i64/u64 fields default to 0 (explicit defaults are one 32-bit cell wide by design — assign in init() instead)", self.line(), self.col()));
                }
                Tok::Ident(s) if s == "true" => f.default_bool = Some(true),
                Tok::Ident(s) if s == "false" => f.default_bool = Some(false),
                Tok::Minus => match self.next() {
                    Tok::Int(v) => f.default_int = Some(-(v as i64)),
                    Tok::Fix(v) => f.default_fix = Some(-v),
                    other => return Err(format!("line {}:{}: bad default value, found {:?}", self.line(), self.col(), other)),
                },
                other => return Err(format!("line {}:{}: bad default value, found {:?}", self.line(), self.col(), other)),
            }
        }
        self.accept_semi_or_comma();
        Ok(f)
    }

    fn parse_entity(&mut self, p: &mut Program) -> Result<(), String> {
        let name = self.expect_ident()?;
        // v10 PREFABS: `entity FastDrone from Drone { ... }` — the parent is
        // resolved (and the fields merged) by synth::expand after the whole
        // file is parsed, so declaration order is free like everything else.
        let from = if self.is_kw("from") {
            self.pos += 1;
            Some(self.parse_qual_ident()?)
        } else {
            None
        };
        self.expect(Tok::LBrace)?;
        let mut fields = Vec::new();
        let mut arrs = Vec::new();
        let mut fsm: Option<String> = None;
        let mut parent: Option<String> = None;
        let mut uses: Vec<String> = Vec::new();
        let mut body_decl: Option<BodyDecl> = None;
        while !matches!(self.peek(), Tok::RBrace) {
            // v92 PHASE 6.1: `parent: Node` — the scene parent (a sibling
            // declaration of the same field schema). Local offsets stay local.
            if self.is_kw("parent") && matches!(self.peek_at(1), Tok::Colon) {
                self.pos += 2;
                parent = Some(self.parse_qual_ident()?);
                self.accept_semi_or_comma();
                continue;
            }
            // v8 OPTIMIZER: `fsm: #name` binds a state machine to this entity.
            // Disambiguated from a field literally named `fsm` by the #atom.
            if self.is_kw("fsm") && matches!(self.peek_at(1), Tok::Colon) && matches!(self.peek_at(2), Tok::Atom(_)) {
                self.pos += 2;
                let a = self.expect_atom()?;
                fsm = Some(self.atom_names.get(a as usize).cloned()
                    .ok_or_else(|| format!("line {}:{}: bad fsm atom", self.line(), self.col()))?);
                self.accept_semi_or_comma();
                continue;
            }
            // v20 MIXINS: `use movable` — splice a field group. A field
            // literally named `use` still works (`use: fixed` — the colon
            // disambiguates, same trick as `fsm:`).
            if self.is_kw("use") && matches!(self.peek_at(1), Tok::Ident(_)) {
                self.pos += 1;
                uses.push(self.parse_qual_ident()?);
                self.accept_semi_or_comma();
                continue;
            }
            // v11 ARRAYS: `arr fixed[16] trail;` inside an entity block = a
            // per-instance array (its own plane, not a bit-packed field).
            if self.is_kw("arr") {
                arrs.push(self.parse_arr()?.0);
                continue;
            }
            // v21 BODY: `body { gravity: 0.25 bounce: 0.5 drag: 0.02 }` — the
            // Rigidbody2D-lite dynamics block (fields with colons, so a field
            // literally named `body` still parses fine).
            if self.is_kw("body") && matches!(self.peek_at(1), Tok::LBrace) {
                self.pos += 1; // consume 'body'
                let (bl, bc) = (self.line(), self.col());
                self.expect(Tok::LBrace)?;
                let mut bd = BodyDecl { line: self.line(), ..Default::default() };
                while !matches!(self.peek(), Tok::RBrace) {
                    let k = self.expect_ident()?;
                    self.expect(Tok::Colon)?;
                    let neg = if matches!(self.peek(), Tok::Minus) { self.pos += 1; true } else { false };
                    let v = match self.next() {
                        Tok::Fix(v) => v,
                        Tok::Int(v) => (v as i32) << 8, // whole-number literals are fine too
                        other => return Err(format!("line {}:{}: body '{}' needs a fixed literal, found {:?}", bl, bc, k, other)),
                    };
                    let v = if neg { -v } else { v };
                    match k.as_str() {
                        "gravity" => bd.gravity = Some(v),
                        "bounce" => {
                            if !(0..=256).contains(&v) { return Err(format!("line {}:{}: body bounce is 0.0..1.0", bl, bc)); }
                            bd.bounce = Some(v);
                        }
                        "drag" => {
                            if !(0..=256).contains(&v) { return Err(format!("line {}:{}: body drag is 0.0..1.0", bl, bc)); }
                            bd.drag = Some(v);
                        }
                        other => return Err(format!("line {}:{}: unknown body field '{}' (gravity / bounce / drag)", bl, bc, other)),
                    }
                    self.accept_semi_or_comma();
                }
                self.expect(Tok::RBrace)?;
                self.accept_semi_or_comma();
                body_decl = Some(bd);
                continue;
            }
            fields.push(self.parse_field()?);
        }
        self.expect(Tok::RBrace)?;
        let q = self.qualified(&name);
        self.seen_type_decls.push((q, "entity"));
        p.entities.push(EntityDecl { name, parent, fields, fsm, from, max_live_override: None, arrs, uses, body: body_decl });
        Ok(())
    }

    /// v11 ARRAYS: `arr <ty>[<cap>] <name>;` — element type, compile-time
    /// capacity, no default (zero-initialized). Used in global + entity blocks.
    /// v12: array arguments accept a plain global name or an `e.name`
    /// dotted form; the CHECKER rejects anything that isn't a global array
    /// with a precise message (rig storage is shared, not per-instance).
    fn parse_arr_ref(&mut self) -> Result<String, String> {
        let base = self.parse_qual_ident()?;
        if matches!(self.peek(), Tok::Dot) {
            self.pos += 1;
            let arr = self.expect_ident()?;
            return Ok(format!("{}.{}", base, arr));
        }
        Ok(base)
    }

    fn parse_arr(&mut self) -> Result<(ArrDecl, Option<Vec<i32>>), String> {
        let (line, col) = (self.line(), self.col());
        self.pos += 1; // consume 'arr'
        // v22: `u32` / `s32` are legal ONLY as array element types (raw
        // 32-bit cells — the queue substrate and general int buffers).
        // SoA fields keep the 1..=16 width contract; arrays are raw cells
        // anyway so width 32 costs nothing and packs nothing.
        let elem = if self.is_kw("u32") { self.pos += 1; Ty::UInt(32) }
            else if self.is_kw("s32") { self.pos += 1; Ty::SInt(32) }
            else { self.parse_field_type()? };
        self.expect(Tok::LBracket)?;
        let cap = match self.next() {
            Tok::Int(v) if (1..=16384).contains(&v) => v,
            other => return Err(format!("line {}:{}: array capacity must be an integer literal 1..=16384, found {:?}", line, col, other)),
        };
        self.expect(Tok::RBracket)?;
        // v17 TWO-DIMENSIONAL ARRAYS: an optional second extent makes this a
        // row-major grid (`arr fixed[8][8] grid;`). The stored capacity is
        // the PRODUCT — the wire format and runtime plane are unchanged.
        let mut dims: Vec<u32> = Vec::new();
        if matches!(self.peek(), Tok::LBracket) {
            self.pos += 1;
            let d2 = match self.next() {
                Tok::Int(v) if (1..=16384).contains(&v) => v,
                other => return Err(format!("line {}:{}: second array extent must be an integer literal 1..=16384, found {:?}", line, col, other)),
            };
            self.expect(Tok::RBracket)?;
            dims.push(cap);
            dims.push(d2);
            if (dims[0] as u64) * (dims[1] as u64) > 16384 {
                return Err(format!("line {}:{}: total array size {}x{} exceeds 16384 cells", line, col, cap, d2));
            }
        }
        let name = self.expect_ident()?;
        let mut init: Option<Vec<i32>> = None;
        if matches!(self.peek(), Tok::Eq) {
            self.pos += 1;
            self.expect(Tok::LBracket)?;
            let mut cells: Vec<i32> = Vec::new();
            while !matches!(self.peek(), Tok::RBracket) {
                let neg = matches!(self.peek(), Tok::Minus);
                if neg { self.pos += 1; }
                let v = match self.next() {
                    Tok::Int(v) => v as i64,
                    other => return Err(format!("line {}:{}: baked array cell must be an integer, found {:?}", line, col, other)),
                };
                cells.push((if neg { -v } else { v }) as i32);
                if matches!(self.peek(), Tok::Comma) { self.pos += 1; }
            }
            self.expect(Tok::RBracket)?;
            init = Some(cells);
        }
        self.accept_semi_or_comma();
        let total = if dims.is_empty() { cap } else { dims[0] * dims[1] };
        Ok((ArrDecl { name, elem, cap: total, dims, line }, init))
    }

    /// v10 PARTICLES: `particles #boomfx (192) { sprite: #p  life: 22
    /// speed: 1.8  drag: 0.92 ... }` — parsed into a ParticleDecl and lowered
    /// to an entity + emit/update/draw fns by synth::expand.
    fn parse_particles(&mut self, p: &mut Program) -> Result<(), String> {
        let atom = self.expect_atom()?;
        self.expect(Tok::LParen)?;
        let cap = self.parse_int_pt()? as u32;
        self.expect(Tok::RParen)?;
        self.expect(Tok::LBrace)?;
        let mut sprite: Option<u16> = None;
        let (mut life, mut speed_fix, mut jitter_q8) = (24u32, 384i32, 128u32);
        let (mut drag_q8, mut grav_fix, mut burst) = (256u32, 0i32, 8u32);
        let (mut color, mut fade) = (0xFFFFFFu32, true);
        while !matches!(self.peek(), Tok::RBrace) {
            let k = self.expect_ident()?;
            self.expect(Tok::Colon)?;
            match k.as_str() {
                "sprite" => sprite = Some(self.expect_atom()?),
                "life" => life = self.parse_int_pt()? as u32,
                "speed" => match self.next() {
                    Tok::Fix(v) => speed_fix = v,
                    Tok::Int(v) => speed_fix = (v as i32) * 256,
                    other => return Err(format!("line {}:{}: bad speed, found {:?}", self.line(), self.col(), other)),
                },
                "jitter" => match self.next() {
                    // Tok::Fix carries raw Q8 (0.6 -> 154): clamp to 0..256
                    Tok::Fix(v) => jitter_q8 = v.clamp(0, 256) as u32,
                    other => return Err(format!("line {}:{}: bad jitter, found {:?}", self.line(), self.col(), other)),
                },
                "drag" => match self.next() {
                    // Tok::Fix carries raw Q8 (0.93 -> 238): clamp to 0..256
                    Tok::Fix(v) => drag_q8 = v.clamp(0, 256) as u32,
                    other => return Err(format!("line {}:{}: bad drag, found {:?}", self.line(), self.col(), other)),
                },
                "grav" => match self.next() {
                    Tok::Fix(v) => grav_fix = v,
                    Tok::Int(v) => grav_fix = (v as i32) * 256,
                    Tok::Minus => match self.next() {
                        Tok::Fix(v) => grav_fix = -v,
                        Tok::Int(v) => grav_fix = -(v as i32) * 256,
                        other => return Err(format!("line {}:{}: bad grav, found {:?}", self.line(), self.col(), other)),
                    },
                    other => return Err(format!("line {}:{}: bad grav, found {:?}", self.line(), self.col(), other)),
                },
                "burst" => burst = self.parse_int_pt()? as u32,
                "color" => match self.next() {
                    Tok::Int(v) => color = v & 0xFFFFFF,
                    other => return Err(format!("line {}:{}: bad color, found {:?}", self.line(), self.col(), other)),
                },
                "fade" => match self.next() {
                    Tok::Ident(s) if s == "true" => fade = true,
                    Tok::Ident(s) if s == "false" => fade = false,
                    other => return Err(format!("line {}:{}: bad fade, found {:?}", self.line(), self.col(), other)),
                },
                other => return Err(format!("line {}:{}: unknown particles field '{}' (sprite life speed jitter drag grav burst color fade)", self.line(), self.col(), other)),
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        let sprite = sprite.ok_or_else(|| {
            format!("line {}:{}: particles #{} needs a `sprite: #name`", self.line(), self.col(),
                self.atom_names.get(atom as usize).map(|s| s.as_str()).unwrap_or("?"))
        })?;
        if !(16..=65535).contains(&cap) {
            return Err(format!("line {}:{}: particles capacity {} out of range 16..=65535", self.line(), self.col(), cap));
        }
        if life == 0 || life > 255 { return Err(format!("line {}:{}: particles life {} out of range 1..=255", self.line(), self.col(), life)); }
        if burst == 0 || burst > 64 { return Err(format!("line {}:{}: particles burst {} out of range 1..=64", self.line(), self.col(), burst)); }
        p.particles.push(crate::ast::ParticleDecl {
            atom, cap, sprite, life, speed_fix, jitter_q8, drag_q8, grav_fix, burst, color, fade,
        });
        Ok(())
    }

    /// v20 MIXINS: `mixin movable { x: fixed  y: fixed ... }` — a named
    /// field group. Entities pull it in with `use movable`. Mixins may
    /// compose other mixins (`use` inside the block). Everything is spliced
    /// away by synth::expand before the checker runs: zero runtime bytes.
    fn parse_mixin(&mut self, p: &mut Program) -> Result<(), String> {
        let line = self.line();
        let name = self.expect_ident()?;
        self.expect(Tok::LBrace)?;
        let mut fields = Vec::new();
        let mut uses = Vec::new();
        while !matches!(self.peek(), Tok::RBrace) {
            if self.is_kw("use") && matches!(self.peek_at(1), Tok::Ident(_)) {
                self.pos += 1;
                uses.push(self.parse_qual_ident()?);
                self.accept_semi_or_comma();
                continue;
            }
            fields.push(self.parse_field()?);
        }
        self.expect(Tok::RBrace)?;
        let q = self.qualified(&name);
        self.seen_type_decls.push((q, "mixin"));
        p.mixins.push(MixinDecl { name, fields, uses, line });
        Ok(())
    }

    /// v23.2 STRUCTS: `struct Vec3 { x: fixed, y: fixed, z: fixed }` — a
    /// user-declared record. Fields are the same field-decl grammar as
    /// entities/mixins (scalar types + defaults). Lowered away entirely by
    /// synth::lower_structs; the parser only records the name so
    /// `parse_field_type` can resolve `Vec3` to Ty::Struct and so a
    /// struct/entity name clash errors here (clean message, no downstream
    /// confusion).
    fn parse_struct(&mut self, p: &mut Program) -> Result<(), String> {
        let line = self.line();
        let name = self.expect_ident()?;
        // v53: type-name clashes are SCOPE-AWARE — two namespaces may each
        // have their own `Vec2`; one namespace may not have two. The
        // qualified spelling is the comparison key.
        let qname = self.qualified(&name);
        let shown = if qname != name { qname.clone() } else { name.clone() };
        if self.struct_names.contains(&qname) {
            return Err(format!("line {}: duplicate struct '{}'", line, shown));
        }
        if self.seen_type_decls.iter().any(|(q, k)| *q == qname && (k == &"entity" || k == &"mixin")) {
            return Err(format!("line {}: '{}' is already an entity/mixin — struct and entity names must not collide", line, shown));
        }
        self.expect(Tok::LBrace)?;
        let mut fields = Vec::new();
        while !matches!(self.peek(), Tok::RBrace) {
            let f = self.parse_field()?;
            if matches!(f.ty, Ty::Struct(_)) {
                return Err(format!("line {}: struct field '{}': nested structs are not supported (flat records only)", line, f.name));
            }
            if let Ty::Entity(e) = &f.ty {
                return Err(format!("line {}: struct field '{}': entity references inside structs are not supported ('{}')", line, f.name, e));
            }
            fields.push(f);
        }
        self.expect(Tok::RBrace)?;
        if fields.is_empty() {
            return Err(format!("line {}: struct '{}' has no fields", line, name));
        }
        // v53: inside a namespace the PARSE-TIME registry gets the qualified
        // spelling so `p: a::Vec2` resolves to Ty::Struct directly; a bare
        // `Vec2` inside the namespace parses as Ty::Entity and the scope
        // layer flips it when resolution says struct. Root structs register
        // their bare name exactly as before.
        self.struct_names.insert(qname.clone());
        self.seen_type_decls.push((qname, "struct"));
        p.structs.push(StructDecl { name, fields, line });
        Ok(())
    }

    /// v23.2 MESH IMPORT (v46: the second door): `mesh <name> from
    /// "<path>" [scale <n>];` — the path takes .obj (Wavefront text), .gltf
    /// or .glb (glTF 2.0 core profile — v46, the P26 content-pipeline
    /// door). Either way it is parsed and quantized at COMPILE time by
    /// synth::lower_meshes (relative to the entry source's directory). The
    /// array capacity is derived from the mesh (triangles * 18 fixed
    /// cells); a name clash with another global/array errors here.
    fn parse_mesh(&mut self, p: &mut Program) -> Result<(), String> {
        let line = self.line();
        let name = self.expect_ident()?;
        if !self.is_kw("from") {
            return Err(format!("line {}: mesh '{}' needs `from \"file.obj|file.gltf|file.glb\"`", line, name));
        }
        self.pos += 1; // consume 'from'
        let path = match self.next() {
            Tok::Str(s) => s,
            other => return Err(format!("line {}: mesh '{}' path must be a quoted string, found {:?}", line, name, other)),
        };
        let mut scale: Option<i32> = None;
        if self.is_kw("scale") {
            self.pos += 1;
            scale = Some(match self.next() {
                Tok::Fix(v) => v,
                Tok::Int(v) => (v as i32) * 256,
                Tok::Minus => match self.next() {
                    Tok::Fix(v) => -v,
                    Tok::Int(v) => -(v as i32) * 256,
                    other => return Err(format!("line {}: mesh '{}' scale must be a number, found {:?}", line, name, other)),
                },
                other => return Err(format!("line {}: mesh '{}' scale must be a number, found {:?}", line, name, other)),
            });
        }
        self.accept_semi_or_comma();
        p.meshes.push(MeshDecl { name, path, scale, line });
        Ok(())
    }

    fn parse_global(&mut self, p: &mut Program) -> Result<(), String> {
        self.expect(Tok::LBrace)?;
        while !matches!(self.peek(), Tok::RBrace) {
            // v11 ARRAYS: `arr fixed[64] stars;` — game-wide arrays (meshes,
            // paths, grids) living in their own flat-memory region.
            // v53: `private arr ...` marks the array namespace-private (a
            // field literally named `private` is always followed by ':', so
            // the marker can never alias it).
            let arr_private = self.pending_global_private
                || (self.is_kw("private")
                    && matches!(self.peek_at(1), Tok::Ident(ref s) if s == "arr"));
            if self.is_kw("private") && matches!(self.peek_at(1), Tok::Ident(ref s) if s == "arr") {
                self.pos += 1;
            }
            if self.is_kw("arr") {
                let gi = p.garrs.len();
                let (a, init) = self.parse_arr()?;
                if let Some(cells) = init {
                    let name = a.name.clone();
                    p.baked.push((name, cells));
                }
                p.garrs.push(a);
                self.mark(p, ScopeKind::Garr { gi }, arr_private);
                continue;
            }
            let gi = p.globals.len();
            let f = self.parse_field()?;
            let f_private = f.private || self.pending_global_private;
            p.globals.push(f);
            // v53: global fields carry their namespace + privacy in a mark —
            // the scope layer resolves their identifiers, so it needs both.
            self.mark(p, ScopeKind::Global { gi }, f_private);
        }
        self.expect(Tok::RBrace)?;
        Ok(())
    }

    /// v20 POOLS: `pool Trail (256) { x: fixed  life: u8 = 30 }` — dynamic
    /// append-only side table (C# List<T> / C++ std::vector, LILA style).
    /// The (cap) is the row capacity the engine build must provide (like
    /// entity capacity: checked at load, loud on mismatch). Fields are
    /// full 32-bit cells (fixed/uN/sN/bool/ang) with defaults applied on
    /// push for unlisted inits.
    fn parse_pool(&mut self, p: &mut Program) -> Result<(), String> {
        let line = self.line();
        let name = self.expect_ident()?;
        self.expect(Tok::LParen)?;
        let cap = self.parse_int_pt()? as u32;
        self.expect(Tok::RParen)?;
        self.expect(Tok::LBrace)?;
        let mut fields = Vec::new();
        while !matches!(self.peek(), Tok::RBrace) {
            fields.push(self.parse_field()?);
        }
        self.expect(Tok::RBrace)?;
        p.pools.push(PoolDecl { name, cap, fields, line });
        Ok(())
    }

    /// v21 DICTS: `dict Kills (256)` — deterministic u32->u32 table.
    /// Capacity is the slot count (power of two, checker-enforced; runtime
    /// rejects overflow of the image tail with ERR_LIMIT_DICTS).
    fn parse_dict(&mut self, p: &mut Program) -> Result<(), String> {
        let line = self.line();
        let name = self.expect_ident()?;
        self.expect(Tok::LParen)?;
        let cap = self.parse_int_pt()? as u32;
        self.expect(Tok::RParen)?;
        self.accept_semi_or_comma();
        p.dicts.push(DictDecl { name, cap, line });
        Ok(())
    }

    /// v21 COLLIDE: `collide Bullet vs Rock (14) { hit_bullet_rock };` — the
    /// radius is a whole-pixel literal (combined hit circle).
    /// v22 CONTACT EDGES: an optional `enter` / `exit` keyword after the
    /// radius selects OnCollisionEnter2D / OnCollisionExit2D semantics
    /// (the bare form keeps v21's fire-every-touching-frame Stay).
    fn parse_collide(&mut self, p: &mut Program) -> Result<(), String> {
        let line = self.line();
        let a = self.parse_qual_ident()?;
        if !self.eat_kw("vs") {
            return Err(format!("line {}:{}: collide needs 'vs' — `collide Bullet vs Rock (12) {{ handler }}'", self.line(), self.col()));
        }
        let b = self.parse_qual_ident()?;
        self.expect(Tok::LParen)?;
        let radius = self.parse_int_pt()? as u32;
        self.expect(Tok::RParen)?;
        let mode = if self.eat_kw("enter") {
            crate::ast::CollMode::Enter
        } else if self.eat_kw("exit") {
            crate::ast::CollMode::Exit
        } else {
            crate::ast::CollMode::Stay
        };
        self.expect(Tok::LBrace)?;
        let handler = self.parse_qual_ident()?;
        self.expect(Tok::RBrace)?;
        self.accept_semi_or_comma();
        p.collides.push(CollideDecl { a, b, radius, handler, mode, line });
        Ok(())
    }

    /// v22 QUEUES + STACKS (C# Queue<T>/Stack<T>, C++ std::queue/std::stack,
    /// the LILA way): `queue Q (64);` / `stack S (64);` — PURE SUGAR. The
    /// decl lowers immediately to a plain global array `arr u32[cap+2]`:
    /// cell 0 = head counter, cell 1 = tail counter, data = cells 2.. in a
    /// modulo ring. Zero-init means head == tail == 0 = empty, so there is
    /// NO init code, NO new schema, NO runtime bytes — the queue/stack ops
    /// are the only writers. Counters are raw u32 (wrap-safe ring math:
    /// len = tail -% head stays correct across the 2^32 wrap, the same
    /// 2.2-years-at-60Hz contract as the frame counter).
    fn parse_queue_stack(&mut self, p: &mut Program, is_queue: bool) -> Result<(), String> {
        let (line, kind) = (self.line(), if is_queue { "queue" } else { "stack" });
        let name = self.expect_ident()?;
        self.expect(Tok::LParen)?;
        let data_cap = self.parse_int_pt()? as u32;
        self.expect(Tok::RParen)?;
        self.accept_semi_or_comma();
        if !(1..=16382).contains(&data_cap) {
            return Err(format!("line {}: {} '{}' capacity must be 1..=16382 (got {})", line, kind, name, data_cap));
        }
        // raw u32 cells: the widest legal element type (queues carry any
        // scalar raw — ints natively, fixed values as their Q24.8 bits)
        let gi = p.garrs.len();
        p.garrs.push(ArrDecl {
            name, elem: Ty::UInt(32), cap: data_cap + 2, dims: Vec::new(), line,
        });
        // v53: a queue/stack IS a game-wide array after lowering — it gets
        // the namespace mark like any other garr.
        self.mark(p, ScopeKind::Garr { gi }, false);
        Ok(())
    }

    /// v21 LEVELS: `level #arena { grid [ "..XX..", "......" ] legend
    /// { X: place_rock, O: place_orb } }` — rows are strings of single
    /// characters; '.' (and space) = empty, any other char must be in the
    /// legend.
    fn parse_level(&mut self, p: &mut Program) -> Result<(), String> {
        let line = self.line();
        let atom = self.expect_atom()?;
        self.expect(Tok::LBrace)?;
        let mut grid: Vec<String> = Vec::new();
        let mut legend: Vec<(char, String)> = Vec::new();
        while !matches!(self.peek(), Tok::RBrace) {
            let k = self.expect_ident()?;
            match k.as_str() {
                "grid" => {
                    self.expect(Tok::LBracket)?;
                    while !matches!(self.peek(), Tok::RBracket) {
                        match self.next() {
                            Tok::Str(s) => grid.push(s),
                            other => return Err(format!("line {}:{}: grid rows must be strings, found {:?}", self.line(), self.col(), other)),
                        }
                        self.accept_semi_or_comma();
                    }
                    self.expect(Tok::RBracket)?;
                }
                "legend" => {
                    self.expect(Tok::LBrace)?;
                    while !matches!(self.peek(), Tok::RBrace) {
                        // keys: a single-character identifier (the DSL's
                        // natural form, like table keys) or a 1-char string
                        let ch = match self.next() {
                            Tok::Ident(s) if s.chars().count() == 1 => s.chars().next().unwrap(),
                            Tok::Str(s) if s.chars().count() == 1 => s.chars().next().unwrap(),
                            other => return Err(format!("line {}:{}: legend keys are single characters, found {:?}",
                                self.line(), self.col(), other)),
                        };
                        self.expect(Tok::Colon)?;
                        let f = self.parse_qual_ident()?;
                        legend.push((ch, f));
                        self.accept_semi_or_comma();
                    }
                    self.expect(Tok::RBrace)?;
                }
                other => return Err(format!("line {}:{}: unknown level field '{}' (grid / legend)", self.line(), self.col(), other)),
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        self.accept_semi_or_comma();
        p.levels.push(LevelDecl { atom, grid, legend, line });
        Ok(())
    }

    /// v20 SIGNALS: `signal #death { boom_flash, drop_loot }` — bind an
    /// atom to a list of handler fn names (fired in this order by emit).
    fn parse_signal(&mut self, p: &mut Program) -> Result<(), String> {
        let line = self.line();
        let atom = self.expect_atom()?;
        self.expect(Tok::LBrace)?;
        let mut handlers = Vec::new();
        while !matches!(self.peek(), Tok::RBrace) {
            // v53: signal handlers are engine-invoked library hooks (like
            // collide handlers and every-timers) — they may live inside a
            // namespace, referenced by qualified name.
            handlers.push(self.parse_qual_ident()?);
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        p.signals.push(SignalDecl { atom, handlers, line });
        Ok(())
    }

    fn parse_table(&mut self, p: &mut Program) -> Result<(), String> {
        let name = self.expect_ident()?;
        self.expect(Tok::LBrace)?;
        let mut entries: Vec<(u16, String)> = Vec::new();
        while !matches!(self.peek(), Tok::RBrace) {
            // v55: keys are u16 (0..65535). The legacy era capped at 255
            // (the u8 key byte + the u8 count byte on the wire); a key
            // above 255 forces wire v15 + the wide dispatch trailer, and
            // a table with more than 255 entries rides the same trailer
            // (the legacy section's count byte cannot even express 256 —
            // it would wrap to 0 and the loader would read an EMPTY
            // table, silently: the exact hazard class this rung closes).
            let key = match self.next() {
                Tok::Int(v) if (0..=65535).contains(&v) => v as u16,
                other => return Err(format!("line {}:{}: table key must be 0..65535, found {:?}", self.line(), self.col(), other)),
            };
            self.expect(Tok::Colon)?;
            // v53: table members are host-dispatched entry points — root-only.
            let f = self.parse_qual_ident()?;
            if f.contains("::") {
                return Err(format!("line {}:{}: table fn '{}' is a host-dispatched entry point — entry fns live at the root namespace, outside any `namespace N {{ ... }}` block", self.line(), self.col(), f));
            }
            entries.push((key, f));
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        p.tables.push(TableDecl { name, entries });
        Ok(())
    }

    fn parse_fn(&mut self, math: bool) -> Result<FnDecl, String> {
        let line = self.line(); // v17: the fn KEYWORD line (was captured after
        // the body — semantic errors pointed at the closing brace)
        let name = self.expect_ident()?;
        // v53 NAMESPACES: init/start/update/draw are HOST entry points — the
        // engine calls them by name every frame/scene-change. They live at
        // the root namespace; a namespaced one would silently never run.
        if !self.ns_path.is_empty() && matches!(name.as_str(), "init" | "start" | "update" | "draw") {
            return Err(format!(
                "line {}: fn '{}' is a host entry point (init/start/update/draw) — entry fns live at the root namespace, outside any `namespace N {{ ... }}` block",
                line, name));
        }
        self.expect(Tok::LParen)?;
        let mut params = Vec::new();
        while !matches!(self.peek(), Tok::RParen) {
            let pn = self.expect_ident()?;
            self.expect(Tok::Colon)?;
            let ty = self.parse_field_type()?;
            params.push((pn, ty));
            if matches!(self.peek(), Tok::Comma) { self.pos += 1; }
        }
        self.expect(Tok::RParen)?;
        // v86: math fns are pure values — no timers, no entry points
        if math && matches!(name.as_str(), "init" | "start" | "update" | "draw") {
            return Err(format!(
                "line {}: math fn '{}' — math fns are pure values, not entry points (rename it)",
                line, name));
        }
        // v21 TIMERS: `fn tick() every 32 { ... }` — InvokeRepeating, LILA
        // style. gameplay::expand prepends the modulo-guard call into update.
        let mut every: Option<u32> = None;
        if self.is_kw("every") {
            self.pos += 1;
            let (fl, fc) = (self.line(), self.col());
            let v = match self.next() {
                Tok::Int(v) if (1..=65535).contains(&v) => v,
                other => return Err(format!("line {}:{}: every needs an integer literal 1..=65535 frames, found {:?}", fl, fc, other)),
            };
            every = Some(v);
        }
        let body = self.parse_block()?;
        if math && every.is_some() {
            return Err(format!(
                "line {}: math fn '{}' — timers fire statements; math fns are pure values",
                line, name));
        }
        Ok(FnDecl { name, params, body, line, every, math })
    }

    // ---------------- v8 OPTIMIZER declarations ----------------

    /// fsm #name {
    ///     STATE { guard -> TARGET, guard -> TARGET }
    ///     ...
    /// }
    /// Guards are expressions over the owning entity's fields (implicit self),
    /// globals, and key() — the checker validates them in entity context.
    fn parse_fsm(&mut self) -> Result<FsmDecl, String> {
        let atom = self.expect_atom()?;
        // the fsm NAME is the #atom name (same convention as sdf blocks —
        // `fsm #guard { ... }`); no separate identifier is required.
        let name = self.atom_names.get(atom as usize).cloned()
            .ok_or_else(|| format!("line {}:{}: unknown fsm atom", self.line(), self.col()))?;
        self.expect(Tok::LBrace)?;
        let mut states: Vec<(String, Vec<(Expr, String)>)> = Vec::new();
        while !matches!(self.peek(), Tok::RBrace) {
            let sname = self.expect_ident()?;
            self.expect(Tok::LBrace)?;
            let mut guards = Vec::new();
            while !matches!(self.peek(), Tok::RBrace) {
                let pred = self.parse_expr()?;
                self.expect(Tok::Arrow)?;
                let target = self.expect_ident()?;
                guards.push((pred, target));
                self.accept_semi_or_comma();
            }
            self.expect(Tok::RBrace)?;
            states.push((sname, guards));
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        let line = self.line();
        Ok(FsmDecl { atom, name, states, line })
    }

    /// sdf #name { ... } — shape programs (see opt/sdf.rs for the pass docs).
    fn parse_sdf(&mut self) -> Result<crate::opt::sdf::SdfDecl, String> {
        use crate::opt::sdf::{SdfDecl, Shape, V3};
        let atom = self.expect_atom()?;
        let (line, col) = (self.line(), self.col());
        let name = self.atom_names.get(atom as usize).cloned()
            .ok_or_else(|| format!("line {}:{}: unknown sdf atom", line, col))?;
        self.expect(Tok::LBrace)?;
        let mut kids: Vec<Shape> = Vec::new(); // top-level implicit union
        let mut color = 0x33AAFFu32;
        let mut glow = 0.5f32;
        let mut eye = V3::new(0.0, 1.2, -3.4);
        let mut look = V3::zero();
        let mut hud = false;
        while !matches!(self.peek(), Tok::RBrace) {
            let kw = self.expect_ident()?;
            match kw.as_str() {
                "sphere" => {
                    self.expect(Tok::LBrace)?;
                    let (mut r, mut c) = (1.0f32, V3::zero());
                    self.sdf_params(|s, key| match key {
                        "r" => { r = s.sdf_f32()?; Ok(()) }
                        "at" => { c = s.sdf_v3()?; Ok(()) }
                        other => Err(format!("unknown sphere field '{}'", other)),
                    })?;
                    kids.push(Shape::Sphere { c, r });
                }
                "box" => {
                    self.expect(Tok::LBrace)?;
                    let (mut half, mut c, mut round) = (V3::new(0.5, 0.5, 0.5), V3::zero(), 0.0f32);
                    self.sdf_params(|s, key| match key {
                        "r" => { half = s.sdf_v3()?; Ok(()) }
                        "at" => { c = s.sdf_v3()?; Ok(()) }
                        "round" => { round = s.sdf_f32()?; Ok(()) }
                        other => Err(format!("unknown box field '{}'", other)),
                    })?;
                    kids.push(Shape::Box { c, half, round });
                }
                "torus" => {
                    self.expect(Tok::LBrace)?;
                    let (mut major, mut minor, mut c) = (0.7f32, 0.12f32, V3::zero());
                    self.sdf_params(|s, key| match key {
                        "r" => { major = s.sdf_f32()?; Ok(()) }
                        "t" => { minor = s.sdf_f32()?; Ok(()) }
                        "at" => { c = s.sdf_v3()?; Ok(()) }
                        other => Err(format!("unknown torus field '{}'", other)),
                    })?;
                    kids.push(Shape::Torus { c, major, minor });
                }
                "capsule" => {
                    self.expect(Tok::LBrace)?;
                    let (mut a, mut b, mut r) = (V3::zero(), V3::new(0.0, 1.0, 0.0), 0.25f32);
                    self.sdf_params(|s, key| match key {
                        "a" => { a = s.sdf_v3()?; Ok(()) }
                        "b" => { b = s.sdf_v3()?; Ok(()) }
                        "r" => { r = s.sdf_f32()?; Ok(()) }
                        other => Err(format!("unknown capsule field '{}'", other)),
                    })?;
                    kids.push(Shape::Capsule { a, b, r });
                }
                "plane" => {
                    self.expect(Tok::LBrace)?;
                    let mut y = -1.0f32;
                    self.sdf_params(|s, key| match key {
                        "y" => { y = s.sdf_f32()?; Ok(()) }
                        other => Err(format!("unknown plane field '{}'", other)),
                    })?;
                    kids.push(Shape::Plane { y });
                }
                "union" | "smooth_union" | "sub" | "isect" | "smooth_sub" | "twist" | "repeat" => {
                    let inner = self.parse_sdf_op(&kw)?;
                    kids.push(inner);
                }
                "color" => { self.expect(Tok::Colon)?; color = self.expect_hex()?; }
                "glow" => { self.expect(Tok::Colon)?; glow = self.sdf_f32()?; }
                "hud" => { self.expect(Tok::Colon)?; hud = self.expect_bool()?; }
                "eye" => { self.expect(Tok::Colon)?; eye = self.sdf_v3()?; }
                "look" => { self.expect(Tok::Colon)?; look = self.sdf_v3()?; }
                "smooth" => {
                    // top-level smoothness: rewrites the implicit union into a
                    // smooth union with the declared k
                    self.expect(Tok::Colon)?;
                    let k = self.sdf_f32()?;
                    let merged = std::mem::take(&mut kids);
                    kids.push(Shape::SmoothUnion { k, kids: merged });
                }
                other => return Err(format!("line {}:{}: unknown sdf field '{}'", self.line(), self.col(), other)),
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        let root: Shape = match kids.len() {
            0 => return Err(format!("line {}:{}: sdf {}: no shapes", line, col, name)),
            1 => kids.pop().unwrap(),
            _ => Shape::Union(kids),
        };
        Ok(SdfDecl { name, root, color, glow, eye, look, hud })
    }

    /// Parse an operator block: union { ... } / smooth_union { k: .. ... } /
    /// twist { k: .. <shape> } / repeat { x: .. <shape> } etc.
    fn parse_sdf_op(&mut self, kw: &str) -> Result<crate::opt::sdf::Shape, String> {
        use crate::opt::sdf::{Shape, V3};
        self.expect(Tok::LBrace)?;
        let mut kids: Vec<Shape> = Vec::new();
        let mut k = 0.3f32;
        let mut cell = V3::zero();
        while !matches!(self.peek(), Tok::RBrace) {
            if self.is_kw("k") && matches!(self.peek_at(1), Tok::Colon) {
                self.pos += 2;
                k = self.sdf_f32()?;
                self.accept_semi_or_comma();
                continue;
            }
            if self.is_kw("x") && matches!(self.peek_at(1), Tok::Colon)
                || self.is_kw("y") && matches!(self.peek_at(1), Tok::Colon)
                || self.is_kw("z") && matches!(self.peek_at(1), Tok::Colon) {
                let axis = match self.next() {
                    Tok::Ident(a) => a,
                    _ => unreachable!(),
                };
                self.expect(Tok::Colon)?;
                let v = self.sdf_f32()?;
                match axis.as_str() {
                    "x" => cell.x = v,
                    "y" => cell.y = v,
                    _ => cell.z = v,
                }
                self.accept_semi_or_comma();
                continue;
            }
            let inner_kw = self.expect_ident()?;
            let shape = match inner_kw.as_str() {
                "sphere" => {
                    self.expect(Tok::LBrace)?;
                    let (mut r, mut c) = (1.0f32, V3::zero());
                    self.sdf_params(|s, key| match key {
                        "r" => { r = s.sdf_f32()?; Ok(()) }
                        "at" => { c = s.sdf_v3()?; Ok(()) }
                        other => Err(format!("unknown sphere field '{}'", other)),
                    })?;
                    Shape::Sphere { c, r }
                }
                "box" => {
                    self.expect(Tok::LBrace)?;
                    let (mut half, mut c, mut round) = (V3::new(0.5, 0.5, 0.5), V3::zero(), 0.0f32);
                    self.sdf_params(|s, key| match key {
                        "r" => { half = s.sdf_v3()?; Ok(()) }
                        "at" => { c = s.sdf_v3()?; Ok(()) }
                        "round" => { round = s.sdf_f32()?; Ok(()) }
                        other => Err(format!("unknown box field '{}'", other)),
                    })?;
                    Shape::Box { c, half, round }
                }
                "torus" => {
                    self.expect(Tok::LBrace)?;
                    let (mut major, mut minor, mut c) = (0.7f32, 0.12f32, V3::zero());
                    self.sdf_params(|s, key| match key {
                        "r" => { major = s.sdf_f32()?; Ok(()) }
                        "t" => { minor = s.sdf_f32()?; Ok(()) }
                        "at" => { c = s.sdf_v3()?; Ok(()) }
                        other => Err(format!("unknown torus field '{}'", other)),
                    })?;
                    Shape::Torus { c, major, minor }
                }
                "capsule" => {
                    self.expect(Tok::LBrace)?;
                    let (mut a, mut b, mut r) = (V3::zero(), V3::new(0.0, 1.0, 0.0), 0.25f32);
                    self.sdf_params(|s, key| match key {
                        "a" => { a = s.sdf_v3()?; Ok(()) }
                        "b" => { b = s.sdf_v3()?; Ok(()) }
                        "r" => { r = s.sdf_f32()?; Ok(()) }
                        other => Err(format!("unknown capsule field '{}'", other)),
                    })?;
                    Shape::Capsule { a, b, r }
                }
                "plane" => {
                    self.expect(Tok::LBrace)?;
                    let mut y = -1.0f32;
                    self.sdf_params(|s, key| match key {
                        "y" => { y = s.sdf_f32()?; Ok(()) }
                        other => Err(format!("unknown plane field '{}'", other)),
                    })?;
                    Shape::Plane { y }
                }
                "union" | "smooth_union" | "sub" | "isect" | "smooth_sub" | "twist" | "repeat" => {
                    self.parse_sdf_op(&inner_kw)?
                }
                other => return Err(format!("line {}:{}: unknown sdf shape '{}'", self.line(), self.col(), other)),
            };
            kids.push(shape);
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        let shape = match kw {
            "union" => Shape::Union(kids),
            "smooth_union" => Shape::SmoothUnion { k, kids },
            "sub" => if kids.len() == 2 {
                let b = kids.pop().unwrap();
                let a = kids.pop().unwrap();
                Shape::Sub(Box::new(a), Box::new(b))
            } else { return Err(format!("line {}:{}: sub needs exactly 2 shapes", self.line(), self.col())) },
            "isect" => if kids.len() == 2 {
                let b = kids.pop().unwrap();
                let a = kids.pop().unwrap();
                Shape::Isect(Box::new(a), Box::new(b))
            } else { return Err(format!("line {}:{}: isect needs exactly 2 shapes", self.line(), self.col())) },
            "smooth_sub" => if kids.len() == 2 {
                let b = kids.pop().unwrap();
                let a = kids.pop().unwrap();
                Shape::SmoothSub { k, a: Box::new(a), b: Box::new(b) }
            } else { return Err(format!("line {}:{}: smooth_sub needs exactly 2 shapes", self.line(), self.col())) },
            "twist" => if kids.len() == 1 {
                Shape::Twist { k, kid: Box::new(kids.pop().unwrap()) }
            } else { return Err(format!("line {}:{}: twist needs exactly 1 shape", self.line(), self.col())) },
            "repeat" => if kids.len() == 1 {
                Shape::Repeat { cell, kid: Box::new(kids.pop().unwrap()) }
            } else { return Err(format!("line {}:{}: repeat needs exactly 1 shape", self.line(), self.col())) },
            other => return Err(format!("line {}:{}: unknown sdf op '{}'", self.line(), self.col(), other)),
        };
        Ok(shape)
    }

    /// key: value / key: (a, b, c) pairs inside a shape block.
    fn sdf_params(&mut self, mut f: impl FnMut(&mut Self, &str) -> Result<(), String>) -> Result<(), String> {
        while !matches!(self.peek(), Tok::RBrace) {
            let key = self.expect_ident()?;
            self.expect(Tok::Colon)?;
            f(self, &key)?;
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        Ok(())
    }

    /// Float literal in sdf context (Int or Fix tokens, optional minus).
    fn sdf_f32(&mut self) -> Result<f32, String> {
        let mut sign = 1.0f32;
        if matches!(self.peek(), Tok::Minus) {
            self.pos += 1;
            sign = -1.0;
        }
        match self.next() {
            Tok::Int(v) => Ok(sign * v as f32),
            Tok::Fix(v) => Ok(sign * (v as f32 / 256.0)),
            other => Err(format!("line {}:{}: expected number, found {:?}", self.line(), self.col(), other)),
        }
    }

    /// (x, y, z) tuple of numbers.
    fn sdf_v3(&mut self) -> Result<crate::opt::sdf::V3, String> {
        self.expect(Tok::LParen)?;
        let x = self.sdf_f32()?;
        self.expect(Tok::Comma)?;
        let y = self.sdf_f32()?;
        self.expect(Tok::Comma)?;
        let z = self.sdf_f32()?;
        self.expect(Tok::RParen)?;
        Ok(crate::opt::sdf::V3::new(x, y, z))
    }

    // ---------------- v77 OPT_RENDER: the style / render blocks ----------------

    /// Signed number -> f64 (Int exact; Fix = Q24.8, the /256 scale is a
    /// power of two — exact in f64; one rounding, deterministic).
    fn signed_num_f64(&mut self) -> Result<f64, String> {
        let mut sign = 1.0f64;
        if matches!(self.peek(), Tok::Minus) {
            self.pos += 1;
            sign = -1.0;
        }
        match self.next() {
            Tok::Int(v) => Ok(sign * v as f64),
            Tok::Fix(v) => Ok(sign * (v as f64 / 256.0)),
            other => Err(format!("line {}:{}: expected number, found {:?}", self.line(), self.col(), other)),
        }
    }

    /// Non-negative integer literal -> u32 (capacities, max_prims, tile).
    /// Tok::Int is already a u32 (the lexer owns the range check).
    fn expect_uint(&mut self, what: &str) -> Result<u32, String> {
        match self.next() {
            Tok::Int(v) => Ok(v),
            other => Err(format!("line {}:{}: expected {} (integer >= 0), found {:?}", self.line(), self.col(), what, other)),
        }
    }

    /// `style #name { light: cel <t> [<t> ...]; | light: flat; sun: x y z;
    /// ramp: curve { x: 0xRRGGBB ... }; fog: 0xRRGGBB <start> <end>;
    /// quantize: <levels>; }` — the Style IR declaration
    /// (docs/OPT_RENDER.md section 3). Dev-time only; the .libyte never
    // ---------------- v83 OPT_RENDER v2 — the World & Visual Semantics ----------------

    /// `world { space: 2.5D_isometric; camera: fixed_angle(35); bounds: 128 96 24; }`
    /// The declared values are validated loudly (the set is closed — a
    /// typo is a compile error, never a silent fallback): space picks the
    /// traversal family D1 derives from; camera the DOF class D3 reasons
    /// about; bounds the tight envelope the plan's index widths pin.
    fn parse_world(&mut self, p: &mut Program) -> Result<(), String> {
        use crate::ast::{CameraDof, SpaceKind, WorldDecl};
        if p.world.is_some() {
            return Err(self.err("a second `world` block (one is the contract)"));
        }
        let line = self.line();
        self.expect(Tok::LBrace)?;
        let mut space: Option<SpaceKind> = None;
        let mut camera: Option<CameraDof> = None;
        let mut bounds: Option<(u32, u32, u32)> = None;
        while !matches!(self.peek(), Tok::RBrace) {
            let k = self.expect_ident()?;
            self.expect(Tok::Colon)?;
            match k.as_str() {
                "space" => {
                    // the vocabulary is the design's (2D_plane | 2.5D_iso-
                    // metric | heightmap | voxel_grid | free_3D); the
                    // spellings are the LEXER's — a leading digit splits
                    // the token, so the two numeric-prefixed kinds spell
                    // plane_2d / iso_2_5d (one identifier each)
                    let v = self.expect_ident()?;
                    space = Some(match v.as_str() {
                        "plane_2d" => SpaceKind::Plane2d,
                        "iso_2_5d" => SpaceKind::Iso25d,
                        "heightmap" => SpaceKind::Heightmap,
                        "voxel_grid" => SpaceKind::VoxelGrid,
                        "free_3D" => SpaceKind::Free3d,
                        other => return Err(format!(
                            "line {}:{}: unknown space '{}' (the set: plane_2d | iso_2_5d | heightmap | voxel_grid | free_3D)",
                            self.line(), self.col(), other)),
                    });
                }
                "camera" => {
                    let v = self.expect_ident()?;
                    camera = Some(match v.as_str() {
                        "locked" => CameraDof::Locked,
                        "translate_only" => CameraDof::TranslateOnly,
                        "fixed_angle" => {
                            // fixed_angle(<deg>) — one declared tilt/yaw
                            self.expect(Tok::LParen)?;
                            let deg = self.sdf_f32()? as f64;
                            self.expect(Tok::RParen)?;
                            CameraDof::FixedAngle(deg)
                        }
                        "free_6dof" => CameraDof::Free6dof,
                        other => return Err(format!(
                            "line {}:{}: unknown camera '{}' (the set: locked | translate_only | fixed_angle(deg) | free_6dof)",
                            self.line(), self.col(), other)),
                    });
                }
                "bounds" => {
                    // the tight envelope: w h d (cells)
                    let w = self.parse_int_pt()? as u32;
                    let h = self.parse_int_pt()? as u32;
                    let d = self.parse_int_pt()? as u32;
                    bounds = Some((w, h, d));
                }
                other => return Err(format!(
                    "line {}:{}: unknown world field '{}' (the set: space | camera | bounds)",
                    self.line(), self.col(), other)),
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        self.accept_semi_or_comma();
        let space = space.ok_or_else(|| self.err("world { } needs `space:` (the topology drives every D1 rule)"))?;
        let camera = camera.ok_or_else(|| self.err("world { } needs `camera:` (the DOF drives every D3 rule)"))?;
        p.world = Some(WorldDecl { space, camera, bounds, line });
        Ok(())
    }

    /// `entities { terrain: static_grid(2048); actors: dynamic_meshes(64); vfx: analytic_fields(32); }`
    /// The mutability partition + EXACT cardinality bounds (D2's bake rule
    /// and the plan's index widths hang on these; a bound is a contract —
    /// the plan refuses to size against a lie).
    fn parse_entities_v2(&mut self, p: &mut Program) -> Result<(), String> {
        use crate::ast::{EntityLayerDecl, LayerClass};
        let line = self.line();
        self.expect(Tok::LBrace)?;
        while !matches!(self.peek(), Tok::RBrace) {
            let name = self.expect_ident()?;
            self.expect(Tok::Colon)?;
            let class_kw = self.expect_ident()?;
            let class = match class_kw.as_str() {
                "static_grid" => LayerClass::StaticGrid,
                "dynamic_meshes" => LayerClass::DynamicMeshes,
                "analytic_fields" => LayerClass::AnalyticFields,
                "dynamic_sprites" => LayerClass::DynamicSprites,
                other => return Err(format!(
                    "line {}:{}: unknown layer class '{}' (the set: static_grid | dynamic_meshes | analytic_fields | dynamic_sprites)",
                    self.line(), self.col(), other)),
            };
            self.expect(Tok::LParen)?;
            let max_n = self.parse_int_pt()? as u32;
            self.expect(Tok::RParen)?;
            if max_n == 0 {
                return Err(format!("line {}:{}: layer '{}' bounds to 0 (a lie — declare a real ceiling or drop the layer)", self.line(), self.col(), name));
            }
            if p.entity_layers.iter().any(|l| l.name == name) {
                return Err(format!("line {}:{}: duplicate layer '{}'", self.line(), self.col(), name));
            }
            p.entity_layers.push(EntityLayerDecl { name, class, max_n, line });
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        self.accept_semi_or_comma();
        Ok(())
    }

    /// `lighting { sun: directional(-4, -8, -3, soft_penumbra); lamps: dynamic_point(4); }`
    /// The exact algebra D4 unrolls: one optional sun (integer dir like the
    /// style `sun` node — f64-normalized at synthesis; soft/hard penumbra),
    /// an exact bound of dynamic point lights (0..=8; unrolled into
    /// registers, zero light loops).
    fn parse_lighting(&mut self, p: &mut Program) -> Result<(), String> {
        use crate::ast::LightingDecl;
        if p.lighting.is_some() {
            return Err(self.err("a second `lighting` block (one is the contract)"));
        }
        let line = self.line();
        self.expect(Tok::LBrace)?;
        let mut sun: Option<([f64; 3], bool)> = None;
        let mut point_lights: u32 = 0;
        while !matches!(self.peek(), Tok::RBrace) {
            let k = self.expect_ident()?;
            self.expect(Tok::Colon)?;
            match k.as_str() {
                "sun" => {
                    let kw = self.expect_ident()?;
                    if kw != "directional" {
                        return Err(format!(
                            "line {}:{}: sun needs directional(ax, ay, az, soft_penumbra|hard) (found '{}')",
                            self.line(), self.col(), kw));
                    }
                    self.expect(Tok::LParen)?;
                    let ax = self.signed_num_f64()?;
                    self.expect(Tok::Comma)?;
                    let ay = self.signed_num_f64()?;
                    self.expect(Tok::Comma)?;
                    let az = self.signed_num_f64()?;
                    self.expect(Tok::Comma)?;
                    if ax == 0.0 && ay == 0.0 && az == 0.0 {
                        return Err(format!("line {}:{}: sun is the zero vector — there is no lit band to ramp", self.line(), self.col()));
                    }
                    let soft_kw = self.expect_ident()?;
                    let soft = match soft_kw.as_str() {
                        "soft_penumbra" => true,
                        "hard" => false,
                        other => return Err(format!(
                            "line {}:{}: unknown penumbra '{}' (the set: soft_penumbra | hard)",
                            self.line(), self.col(), other)),
                    };
                    self.expect(Tok::RParen)?;
                    sun = Some(([ax, ay, az], soft));
                }
                "lamps" => {
                    let kw = self.expect_ident()?;
                    if kw != "dynamic_point" {
                        return Err(format!(
                            "line {}:{}: lamps needs dynamic_point(N) (found '{}')",
                            self.line(), self.col(), kw));
                    }
                    self.expect(Tok::LParen)?;
                    point_lights = self.parse_int_pt()? as u32;
                    self.expect(Tok::RParen)?;
                    if point_lights > 8 {
                        return Err(format!("line {}:{}: {} point lights exceeds the unroll ceiling 8 (more lights is a loop, not an algebra)", self.line(), self.col(), point_lights));
                    }
                }
                other => return Err(format!(
                    "line {}:{}: unknown lighting field '{}' (the set: sun | lamps)",
                    self.line(), self.col(), other)),
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        self.accept_semi_or_comma();
        p.lighting = Some(LightingDecl { sun, point_lights, line });
        Ok(())
    }

    /// carries it. v79 wave 3: multi-band cel (1..=8 ascending thresholds),
    /// the fog depth blend, and the quantize posterize joined the set.
    fn parse_style(&mut self) -> Result<crate::opt::render::StyleDecl, String> {
        use crate::opt::render::{LightKind, RampCurve, StyleDecl, MAX_CEL_BANDS, VIGNETTE_MAX_COEFFS};
        let atom = self.expect_atom()?;
        let (line, col) = (self.line(), self.col());
        let name = self.atom_names.get(atom as usize).cloned()
            .ok_or_else(|| format!("line {}:{}: unknown style atom", line, col))?;
        self.expect(Tok::LBrace)?;
        let mut light = LightKind::Flat; // omitted light = flat (no style kernel)
        let mut sun: Option<(f64, f64, f64)> = None; // omitted sun = from above (documented default)
        let mut ramp: Option<RampCurve> = None;
        let mut fog: Option<crate::opt::render::FogDecl> = None;
        let mut quantize: Option<u32> = None;
        // v86 wave 4 — the material turn + the custom equation
        let mut hemi: Option<crate::opt::render::HemiDecl> = None;
        let mut gloss: Option<f64> = None;
        let mut metallic: Option<f32> = None;
        let mut rim: Option<crate::opt::render::RimDecl> = None;
        let mut vignette: Option<Vec<f32>> = None;
        // v88 T3 — the frequency-decimation nodes
        let mut ao_rate: Option<crate::opt::render::Rate> = None;
        let mut scatter_rate: Option<crate::opt::render::Rate> = None;
        while !matches!(self.peek(), Tok::RBrace) {
            let kw = self.expect_ident()?;
            match kw.as_str() {
                "light" => {
                    self.expect(Tok::Colon)?;
                    let kind = self.expect_ident()?;
                    match kind.as_str() {
                        "flat" => light = LightKind::Flat,
                        "cel" => {
                            // v79 wave 3: MULTI-BAND — 1..=MAX_CEL_BANDS
                            // thresholds, strictly ascending (the first is
                            // the legacy 2-band tau)
                            let mut ts: Vec<f32> = Vec::new();
                            let t0 = self.sdf_f32()?;
                            if t0 <= 0.0 || t0 >= 1.0 {
                                return Err(format!(
                                    "line {}:{}: cel threshold must be in (0, 1), got {}",
                                    self.line(), self.col(), t0
                                ));
                            }
                            ts.push(t0);
                            while matches!(self.peek(), Tok::Int(_)) || matches!(self.peek(), Tok::Fix(_)) {
                                let t = self.sdf_f32()?;
                                if t <= 0.0 || t >= 1.0 {
                                    return Err(format!(
                                        "line {}:{}: cel threshold must be in (0, 1), got {}",
                                        self.line(), self.col(), t
                                    ));
                                }
                                if t <= *ts.last().unwrap() {
                                    return Err(format!(
                                        "line {}:{}: cel thresholds must be strictly ascending ({} after {})",
                                        self.line(), self.col(), t, ts.last().unwrap()
                                    ));
                                }
                                ts.push(t);
                            }
                            if ts.len() > MAX_CEL_BANDS {
                                return Err(format!(
                                    "line {}:{}: {} cel thresholds (max {} — more bands is noise, not shading)",
                                    self.line(), self.col(), ts.len(), MAX_CEL_BANDS
                                ));
                            }
                            light = LightKind::Cel(ts);
                        }
                        other => return Err(format!(
                            "line {}:{}: unknown light kind '{}' (the set: flat | cel <tau> [<tau> ...])",
                            self.line(), self.col(), other
                        )),
                    }
                }
                "sun" => {
                    self.expect(Tok::Colon)?;
                    let sx = self.signed_num_f64()?;
                    let sy = self.signed_num_f64()?;
                    let sz = self.signed_num_f64()?;
                    if sx == 0.0 && sy == 0.0 && sz == 0.0 {
                        return Err(format!(
                            "line {}:{}: sun is the zero vector — there is no lit band to ramp",
                            self.line(), self.col()
                        ));
                    }
                    sun = Some((sx, sy, sz));
                }
                "fog" => {
                    // v79 wave 3: `fog: 0xRRGGBB <start> <end>;` — the
                    // surface depth blend. start >= 0, end > start (both
                    // Q24.8-parsed, the tau scale)
                    self.expect(Tok::Colon)?;
                    let color = self.expect_hex()?;
                    if color > 0xFFFFFF {
                        return Err(format!(
                            "line {}:{}: fog color 0x{:X} is not 0xRRGGBB (24-bit)",
                            self.line(), self.col(), color
                        ));
                    }
                    let start = self.sdf_f32()?;
                    let end = self.sdf_f32()?;
                    if start < 0.0 {
                        return Err(format!(
                            "line {}:{}: fog start must be >= 0 (got {})",
                            self.line(), self.col(), start
                        ));
                    }
                    if end <= start {
                        return Err(format!(
                            "line {}:{}: fog end must be > start ({} <= {})",
                            self.line(), self.col(), end, start
                        ));
                    }
                    fog = Some(crate::opt::render::FogDecl { color, start, end });
                }
                "quantize" => {
                    // v79 wave 3: `quantize: <levels>;` — the output
                    // posterize (gr..gb only; alpha is coverage, never
                    // quantized). v80: the range flows from the Feature
                    // Manifest (spec/render_spec.toml's quantize node —
                    // one place to move the limit, the gates re-probe)
                    self.expect(Tok::Colon)?;
                    let q = self.expect_uint("quantize level count (2..=256)")?;
                    if !(crate::gen_spec_registry::QUANT_MIN_LEVELS
                        ..=crate::gen_spec_registry::QUANT_MAX_LEVELS)
                        .contains(&q)
                    {
                        return Err(format!(
                            "line {}:{}: quantize levels must be {}..={} (got {})",
                            self.line(),
                            self.col(),
                            crate::gen_spec_registry::QUANT_MIN_LEVELS,
                            crate::gen_spec_registry::QUANT_MAX_LEVELS,
                            q
                        ));
                    }
                    quantize = Some(q);
                }
                "hemi" => {
                    // v86 wave 4: `hemi: 0xGROUND 0xSKY;` — the analytic
                    // hemisphere bounce. The kernel lerps ground->sky by
                    // ny*0.5+0.5 and multiplies the albedo: the one-lerp
                    // global illumination that kills black shadows.
                    self.expect(Tok::Colon)?;
                    let ground = self.expect_hex()?;
                    if ground > 0xFFFFFF {
                        return Err(format!(
                            "line {}:{}: hemi ground color 0x{:X} is not 0xRRGGBB (24-bit)",
                            self.line(), self.col(), ground
                        ));
                    }
                    let sky = self.expect_hex()?;
                    if sky > 0xFFFFFF {
                        return Err(format!(
                            "line {}:{}: hemi sky color 0x{:X} is not 0xRRGGBB (24-bit)",
                            self.line(), self.col(), sky
                        ));
                    }
                    hemi = Some(crate::opt::render::HemiDecl { ground, sky });
                }
                "gloss" => {
                    // v86 wave 4: `gloss: <roughness>;` — the closed-form
                    // GGX specular. roughness in (0, 1]; folded at collect
                    // to ALPHA_SQ = r^4 and INV_PI_ALPHA_SQ (f64, one
                    // round each). r < 1 bounds ALPHA_SQ away from zero,
                    // so the rational's peak stays finite.
                    self.expect(Tok::Colon)?;
                    let r = self.sdf_f32()?;
                    if !(r > 0.0 && r <= 1.0) {
                        return Err(format!(
                            "line {}:{}: gloss roughness must be in (0, 1] (got {})",
                            self.line(), self.col(), r
                        ));
                    }
                    gloss = Some(r as f64);
                }
                "metallic" => {
                    // v86 wave 4: `metallic: <m>;` — the spec tint factor
                    // [0, 1]: 0 = white dielectric highlights, 1 = the
                    // albedo's own color (chrome, gold, painted metal).
                    self.expect(Tok::Colon)?;
                    let m = self.sdf_f32()?;
                    if !(m >= 0.0 && m <= 1.0) {
                        return Err(format!(
                            "line {}:{}: metallic must be in [0, 1] (got {})",
                            self.line(), self.col(), m
                        ));
                    }
                    metallic = Some(m);
                }
                "rim" => {
                    // v86 wave 4: `rim: <strength> [0xTINT];` — the
                    // Schlick^5 fresnel rim ((1-N.V)^5 via three
                    // multiplies). The tint is OPTIONAL: omitted, it
                    // resolves to the hemi SKY color (the "sits inside
                    // the sky dome" idiom), or white without hemi.
                    self.expect(Tok::Colon)?;
                    let s = self.sdf_f32()?;
                    if !(s >= 0.0 && s <= 8.0) {
                        return Err(format!(
                            "line {}:{}: rim strength must be in [0, 8] (got {})",
                            self.line(), self.col(), s
                        ));
                    }
                    // hex literals lex as Tok::Int — the optional tint is
                    // simply the next token (nothing else can follow the
                    // strength before the ; / , separator)
                    let tint = if matches!(self.peek(), Tok::Int(_)) {
                        let c = self.expect_hex()?;
                        if c > 0xFFFFFF {
                            return Err(format!(
                                "line {}:{}: rim tint 0x{:X} is not 0xRRGGBB (24-bit)",
                                self.line(), self.col(), c
                            ));
                        }
                        Some(c)
                    } else {
                        None
                    };
                    rim = Some(crate::opt::render::RimDecl { strength: s, tint });
                }
                "vignette" => {
                    // v86 wave 4 — THE CUSTOM EQUATION: `vignette: poly
                    // c0 c1 ... cN;` — the user's own polynomial over the
                    // normalized screen radius squared, emitted in
                    // Horner form (zero pow() calls). 1..=7 coefficients
                    // (more is noise, not falloff).
                    self.expect(Tok::Colon)?;
                    let poly_kw = self.expect_ident()?;
                    if poly_kw != "poly" {
                        return Err(format!(
                            "line {}:{}: expected 'vignette: poly <c0> <c1> ...;', found '{}'",
                            self.line(), self.col(), poly_kw
                        ));
                    }
                    let mut cs: Vec<f32> = Vec::new();
                    while matches!(self.peek(), Tok::Int(_)) || matches!(self.peek(), Tok::Fix(_)) || matches!(self.peek(), Tok::Minus) {
                        let c = self.sdf_f32()?;
                        if !c.is_finite() {
                            return Err(format!(
                                "line {}:{}: vignette coefficient is not finite",
                                self.line(), self.col()
                            ));
                        }
                        cs.push(c);
                    }
                    if cs.is_empty() {
                        return Err(format!(
                            "line {}:{}: a vignette polynomial needs at least 1 coefficient",
                            self.line(), self.col()
                        ));
                    }
                    if cs.len() > VIGNETTE_MAX_COEFFS {
                        return Err(format!(
                            "line {}:{}: {} vignette coefficients (max {} — more is noise, not falloff)",
                            self.line(), self.col(), cs.len(), VIGNETTE_MAX_COEFFS
                        ));
                    }
                    vignette = Some(cs);
                }
                "ao" | "scatter" => {
                    // v88 T3 — `ao: half_rate;` / `scatter: quarter_rate;`:
                    // the low-frequency lighting terms evaluate once per
                    // 2x2 (half) / 4x4 (quarter) pixel block. The set:
                    // full | half | quarter.
                    self.expect(Tok::Colon)?;
                    let rate_kw = self.expect_ident()?;
                    let rate = match rate_kw.as_str() {
                        "full_rate" => crate::opt::render::Rate::Full,
                        "half_rate" => crate::opt::render::Rate::Half,
                        "quarter_rate" => crate::opt::render::Rate::Quarter,
                        other => {
                            return Err(format!(
                                "line {}:{}: unknown rate '{}' (the set: full_rate | half_rate | quarter_rate)",
                                self.line(), self.col(), other
                            ))
                        }
                    };
                    match kw.as_str() {
                        "ao" => {
                            if ao_rate.is_some() {
                                return Err(format!(
                                    "line {}:{}: `ao` rate declared twice in one style",
                                    self.line(), self.col()
                                ));
                            }
                            ao_rate = Some(rate);
                        }
                        _ => {
                            if scatter_rate.is_some() {
                                return Err(format!(
                                    "line {}:{}: `scatter` rate declared twice in one style",
                                    self.line(), self.col()
                                ));
                            }
                            scatter_rate = Some(rate);
                        }
                    }
                }
                "ramp" => {
                    self.expect(Tok::Colon)?;
                    let curve_kw = self.expect_ident()?;
                    if curve_kw != "curve" {
                        return Err(format!(
                            "line {}:{}: expected 'ramp: curve {{ ... }}', found '{}'",
                            self.line(), self.col(), curve_kw
                        ));
                    }
                    self.expect(Tok::LBrace)?;
                    let mut stops: Vec<(f32, u32)> = Vec::new();
                    while !matches!(self.peek(), Tok::RBrace) {
                        let x = self.sdf_f32()?;
                        if x < 0.0 || x > 1.0 {
                            return Err(format!(
                                "line {}:{}: ramp stop {} outside [0,1]",
                                self.line(), self.col(), x
                            ));
                        }
                        self.expect(Tok::Colon)?;
                        let c = self.expect_hex()?;
                        if c > 0xFFFFFF {
                            return Err(format!(
                                "line {}:{}: ramp color 0x{:X} is not 0xRRGGBB (24-bit)",
                                self.line(), self.col(), c
                            ));
                        }
                        if let Some(&(px, _)) = stops.last() {
                            if x <= px {
                                return Err(format!(
                                    "line {}:{}: ramp stops must be strictly ascending ({} after {})",
                                    self.line(), self.col(), x, px
                                ));
                            }
                        }
                        stops.push((x, c));
                        self.accept_semi_or_comma();
                    }
                    self.expect(Tok::RBrace)?;
                    if stops.len() < 2 {
                        return Err(format!(
                            "line {}:{}: a ramp curve needs at least 2 stops (got {})",
                            self.line(), self.col(), stops.len()
                        ));
                    }
                    ramp = Some(RampCurve { stops });
                }
                other => return Err(format!(
                    "line {}:{}: unknown style field '{}' (the wave-1/2/3 set: light | sun | ramp | fog | quantize; the v86 material set: hemi | gloss | metallic | rim | vignette; the v88 frequency set: ao | scatter)",
                    self.line(), self.col(), other
                )),
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        // the documented default: an omitted sun is (0, -1, 0) — from above
        let sun = sun.unwrap_or((0.0, -1.0, 0.0));
        Ok(StyleDecl {
            name,
            light,
            sun,
            ramp,
            fog,
            quantize,
            hemi,
            gloss,
            metallic,
            rim,
            vignette,
            ao_rate: ao_rate.unwrap_or(crate::opt::render::Rate::Full),
            scatter_rate: scatter_rate.unwrap_or(crate::opt::render::Rate::Full),
            line,
        })
    }

    /// `render #name { prim sphere bullets (256); ... style: #toon;
    /// max_prims: 320; tile: 32; }` — the render manifest declaration
    /// (docs/OPT_RENDER.md section 4). One per cart (collect() enforces).
    fn parse_render(&mut self) -> Result<crate::opt::render::RenderDecl, String> {
        use crate::opt::render::{PrimKind, PrimSlot, RenderDecl};
        let atom = self.expect_atom()?;
        let (line, col) = (self.line(), self.col());
        let name = self.atom_names.get(atom as usize).cloned()
            .ok_or_else(|| format!("line {}:{}: unknown render atom", line, col))?;
        self.expect(Tok::LBrace)?;
        let mut prims: Vec<PrimSlot> = Vec::new();
        let mut style: Option<String> = None;
        let mut max_prims: Option<u32> = None;
        let mut tile: Option<u32> = None;
        while !matches!(self.peek(), Tok::RBrace) {
            let kw = self.expect_ident()?;
            match kw.as_str() {
                "prim" => {
                    // v87 SPATIAL: the optional `static` modifier (level
                    // geometry — baked once, never re-planned) and the
                    // `packed` modifier (u16/f16/RGB565 storage — the
                    // mobile/WASM bandwidth cut). `prim static sphere
                    // walls (128);` / `prim packed sphere splats (2048);`
                    let mut is_static = false;
                    let mut is_packed = false;
                    // the modifier loop eats `static`/`packed` ONLY when a
                    // kind keyword follows (a slot NAMED "static" stays a
                    // name — `prim sphere static (64);` is legal)
                    while self.is_kw("static") || self.is_kw("packed") {
                        let next_is_kind = matches!(
                            self.peek_at(1),
                            Tok::Ident(n) if matches!(n.as_str(), "sphere" | "glow" | "capsule" | "box")
                        );
                        if !next_is_kind {
                            return Err(format!(
                                "line {}:{}: `static`/`packed` must precede the kind (prim static sphere walls (N);)",
                                self.line(), self.col()
                            ));
                        }
                        if self.is_kw("static") {
                            if is_static {
                                return Err(format!(
                                    "line {}:{}: `static` twice on one slot",
                                    self.line(), self.col()
                                ));
                            }
                            _ = self.next();
                            is_static = true;
                        } else {
                            if is_packed {
                                return Err(format!(
                                    "line {}:{}: `packed` twice on one slot",
                                    self.line(), self.col()
                                ));
                            }
                            _ = self.next();
                            is_packed = true;
                        }
                    }
                    let kind_name = self.expect_ident()?;
                    // v95: the vocabulary is the SPEC's [[primitive]] table
                    // (gen_spec_registry's generated from_name + prims), not a
                    // second hand-kept list here — a new primitive is ONE spec
                    // block and `cargo build`, exactly as the manifest says.
                    let kind = match PrimKind::from_name(&kind_name) {
                        Some(k) => k,
                        None => {
                            let vocab = PrimKind::ALL
                                .iter()
                                .map(|k| k.name())
                                .collect::<Vec<_>>()
                                .join(" | ");
                            return Err(format!(
                                "line {}:{}: unknown prim kind '{}' (the vocabulary: {})",
                                self.line(), self.col(), kind_name, vocab
                            ));
                        }
                    };
                    let pname = self.expect_ident()?;
                    self.expect(Tok::LParen)?;
                    let cap = self.expect_uint("a slot capacity")?;
                    self.expect(Tok::RParen)?;
                    if cap == 0 || cap > 2048 {
                        return Err(format!(
                            "line {}:{}: slot capacity {} outside 1..=2048 (the ABI ceiling)",
                            self.line(), self.col(), cap
                        ));
                    }
                    // v88 T4 — THE ZERO-COPY ALIAS: `prim sphere bullets (128)
                    // from Bullet;` binds the slot DIRECTLY to an entity
                    // type: the renderer reads the DENSE SoA plane
                    // (Q24.8 x/y/z on the fly) and the META existence
                    // bitmap as the active list — the drawq submission
                    // loop for the slot is GONE (the leaf no-ops, the ring
                    // row never exists, zero copies).
                    let mut soa_bind: Option<String> = None;
                    if self.is_kw("from") {
                        _ = self.next();
                        let ent_name = self.expect_ident()?;
                        if soa_bind.is_some() {
                            return Err(format!(
                                "line {}:{}: `from` twice on one slot",
                                self.line(), self.col()
                            ));
                        }
                        soa_bind = Some(ent_name);
                    }
                    if prims.iter().any(|p: &PrimSlot| p.kind == kind) {
                        return Err(format!(
                            "line {}:{}: prim kind '{}' declared twice — one slot per kind (the arm is the contract)",
                            self.line(), self.col(), kind.name()
                        ));
                    }
                    if prims.iter().any(|p: &PrimSlot| p.name == pname) {
                        return Err(format!(
                            "line {}:{}: duplicate slot name '{}' (drawq(#{}) would be ambiguous)",
                            self.line(), self.col(), pname, pname
                        ));
                    }
                    prims.push(PrimSlot { kind, name: pname, capacity: cap, is_static, is_packed, soa_bind, drawq_const: None });
                }
                "style" => {
                    if style.is_some() {
                        return Err(format!(
                            "line {}:{}: style declared twice in one render block",
                            self.line(), self.col()
                        ));
                    }
                    self.expect(Tok::Colon)?;
                    let satom = self.expect_atom()?;
                    let sname = self.atom_names.get(satom as usize).cloned()
                        .ok_or_else(|| format!("line {}:{}: unknown style atom", self.line(), self.col()))?;
                    style = Some(sname);
                }
                "max_prims" => {
                    self.expect(Tok::Colon)?;
                    let v = self.expect_uint("max_prims")?;
                    if v == 0 || v > 2048 {
                        return Err(format!(
                            "line {}:{}: max_prims {} outside 1..=2048 (the ABI ceiling)",
                            self.line(), self.col(), v
                        ));
                    }
                    max_prims = Some(v);
                }
                "tile" => {
                    self.expect(Tok::Colon)?;
                    let v = self.expect_uint("tile")?;
                    if !v.is_power_of_two() || v < 8 || v > 128 {
                        return Err(format!(
                            "line {}:{}: tile {} must be a power of two in 8..=128",
                            self.line(), self.col(), v
                        ));
                    }
                    tile = Some(v);
                }
                other => return Err(format!(
                    "line {}:{}: unknown render field '{}' (the set: prim | style | max_prims | tile)",
                    self.line(), self.col(), other
                )),
            }
            self.accept_semi_or_comma();
        }
        self.expect(Tok::RBrace)?;
        if prims.is_empty() {
            return Err(format!(
                "line {}:{}: render #{} declares no prim kinds",
                line, col, name
            ));
        }
        Ok(RenderDecl { name, prims, style, max_prims, tile, line, inferred: false })
    }

    // ---------------- statements ----------------

    fn parse_block(&mut self) -> Result<Vec<Stmt>, String> {
        self.expect(Tok::LBrace)?;
        let mut out = Vec::new();
        while !matches!(self.peek(), Tok::RBrace) {
            // v23.2 ERROR RECOVERY: a broken statement is recorded, the
            // parser skips to the next Semi / the enclosing RBrace, and the
            // block keeps parsing — every syntax error in the fn reports in
            // one round.
            match self.parse_stmt() {
                Ok(s) => out.push(s),
                Err(e) => {
                    self.errors.push(e);
                    if !self.sync_stmt() { break; }
                }
            }
        }
        self.expect(Tok::RBrace)?;
        Ok(out)
    }

    /// v23.2 SPANS: every parsed statement is wrapped in `Stmt::At` carrying
    /// the (line, col) of its first token, so checker/codegen errors point
    /// at the statement instead of the enclosing fn. The single call site
    /// (parse_block) keeps the wrapper impossible to forget.
    fn parse_stmt(&mut self) -> Result<Stmt, String> {
        let line = self.line();
        let col = self.col();
        let inner = self.parse_stmt_inner()?;
        Ok(Stmt::At { line, col, inner: Box::new(inner) })
    }

    fn parse_stmt_inner(&mut self) -> Result<Stmt, String> {
        // v23.1: try/catch/throw — REAL exception lowering (a VM handler
        // stack; see codegen + vm OP_TRY/OP_TRY_END/OP_THROW). Previously
        // the AST variants existed but were UNPARSEABLE and the codegen
        // was an admitted stub.
        if self.eat_kw("try") {
            let body = self.parse_block()?;
            if !self.eat_kw("catch") {
                return Err("`try` must be followed by `catch (err) { ... }`".to_string());
            }
            self.expect(Tok::LParen)?;
            let catch_var = self.expect_ident()?;
            self.expect(Tok::RParen)?;
            let catch_body = self.parse_block()?;
            return Ok(Stmt::TryCatch { body, catch_var, catch_body });
        }
        if self.eat_kw("throw") {
            let e = self.parse_expr()?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Throw(e));
        }
        if self.eat_kw("let") {
            let name = self.expect_ident()?;
            self.expect(Tok::Eq)?;
            let e = self.parse_expr()?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Let(name, e));
        }
        // F3: `print(expr);` — diagnostic statement for double-double values
        // (31 significant decimal digits). Implemented as CallStmt("print").
        if self.is_kw("print") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let mut args = Vec::new();
            while !matches!(self.peek(), Tok::RParen) {
                args.push(self.parse_expr()?);
                if matches!(self.peek(), Tok::Comma) { self.pos += 1; }
            }
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::CallStmt("print".to_string(), args));
        }
        if self.eat_kw("if") { return self.parse_if(); }
        if self.eat_kw("while") {
            let cond = self.parse_expr()?;
            let body = self.parse_block()?;
            return Ok(Stmt::While(cond, body));
        }
        if self.eat_kw("for") {
            self.expect(Tok::LParen)?;
            let var = self.expect_ident()?;
            self.expect(Tok::Colon)?;
            // v17 disambiguation: `for (i: Rock)` iterates entities;
            // `for (i: 0..n)` counts integers. A literal start (or a unary
            // minus, or an identifier followed by `..`) selects the numeric
            // form; everything else is the entity iteration.
            let numeric = matches!(self.peek(), Tok::Int(_) | Tok::Fix(_) | Tok::Minus)
                || (matches!(self.peek(), Tok::Ident(_))
                    && matches!(self.peek_at(1), Tok::Range));
            if numeric {
                let from = self.parse_expr()?;
                self.expect(Tok::Range)?;
                let to = self.parse_expr()?;
                self.expect(Tok::RParen)?;
                // v20: optional `where (cond)` filter — LINQ Where. It is a
                // pure guard: the body is wrapped in a plain if so every
                // downstream pass (checker, optimizer, codegen) is unchanged.
                if self.is_kw("where") && matches!(self.peek_at(1), Tok::LParen) {
                    self.pos += 1;
                    self.expect(Tok::LParen)?;
                    let cond = self.parse_expr()?;
                    self.expect(Tok::RParen)?;
                    let body = self.parse_block()?;
                    return Ok(Stmt::ForNum(var, from, to, vec![Stmt::If(cond, body, vec![])]));
                }
                let body = self.parse_block()?;
                return Ok(Stmt::ForNum(var, from, to, body));
            }
            let ent = self.parse_qual_ident()?;
            self.expect(Tok::RParen)?;
            // v20: optional `where (cond)` filter over the loop variable —
            // `for (e: Enemy) where (e.hp < 3) { ... }`. Sugar for wrapping
            // the body in an if; iteration ORDER (slot order) is untouched.
            if self.is_kw("where") && matches!(self.peek_at(1), Tok::LParen) {
                self.pos += 1;
                self.expect(Tok::LParen)?;
                let cond = self.parse_expr()?;
                self.expect(Tok::RParen)?;
                let body = self.parse_block()?;
                return Ok(Stmt::For(var, ent, vec![Stmt::If(cond, body, vec![])]));
            }
            let body = self.parse_block()?;
            return Ok(Stmt::For(var, ent, body));
        }
        // v17 LOOP CONTROL: break;/continue; — target the innermost enclosing
        // loop (checker rejects them outside loops).
        if self.is_kw("break") && matches!(self.peek_at(1), Tok::Semi) {
            self.pos += 2;
            return Ok(Stmt::Break);
        }
        if self.is_kw("continue") && matches!(self.peek_at(1), Tok::Semi) {
            self.pos += 2;
            return Ok(Stmt::Continue);
        }
        // v17: `switch (x) { 0: {...} 1|2: {...} default: {...} }` — lowered
        // to an if/else chain at codegen (scrutinee evaluated once).
        if self.is_kw("switch") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let scrutinee = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::LBrace)?;
            let mut arms: Vec<(Vec<(i64, bool)>, Vec<Stmt>)> = Vec::new();
            let mut default: Option<Vec<Stmt>> = None;
            while !matches!(self.peek(), Tok::RBrace) {
                if self.is_kw("default") && matches!(self.peek_at(1), Tok::Colon) {
                    self.pos += 2;
                    default = Some(self.parse_block()?);
                    continue;
                }
                let mut labels: Vec<(i64, bool)> = Vec::new();
                loop {
                    let neg = if matches!(self.peek(), Tok::Minus) { self.pos += 1; true } else { false };
                    let lv = match self.next() {
                        Tok::Int(v) => (v as i64, false),
                        Tok::Fix(v) => (v as i64, true), // raw Q24.8 bits
                        other => return Err(format!("line {}:{}: switch arm needs literal labels (int or fixed), found {:?}",
                            self.line(), self.col(), other)),
                    };
                    labels.push(if neg { (-lv.0, lv.1) } else { lv });
                    if matches!(self.peek(), Tok::Pipe) { self.pos += 1; } else { break; }
                }
                self.expect(Tok::Colon)?;
                let body = self.parse_block()?;
                arms.push((labels, body));
            }
            self.expect(Tok::RBrace)?;
            return Ok(Stmt::Switch(scrutinee, arms, default));
        }
        if self.eat_kw("spawn") {
            let ent = self.parse_qual_ident()?;
            let mut inits = Vec::new();
            if matches!(self.peek(), Tok::LBrace) {
                self.pos += 1;
                while !matches!(self.peek(), Tok::RBrace) {
                    let f = self.expect_ident()?;
                    self.expect(Tok::Colon)?;
                    let e = self.parse_expr()?;
                    if f == "size" {
                        self.expect(Tok::Comma)?;
                        let e2 = self.parse_expr()?;
                        inits.push(("size_w".to_string(), e));
                        inits.push(("size_h".to_string(), e2));
                    } else if f == "area" {
                        self.expect(Tok::Comma)?;
                        let e2 = self.parse_expr()?;
                        inits.push(("area_w".to_string(), e));
                        inits.push(("area_h".to_string(), e2));
                    } else if f == "ray" {
                        inits.push(("ray0".to_string(), e));
                        let mut ri = 1;
                        while ri < 5 {
                            self.expect(Tok::Comma)?;
                            let e2 = self.parse_expr()?;
                            inits.push((format!("ray{}", ri), e2));
                            ri += 1;
                        }
                    } else if f == "label_str" {
                        inits.push(("label_str".to_string(), e));
                    } else {
                        inits.push((f, e));
                    }
                    if matches!(self.peek(), Tok::Comma) { self.pos += 1; }
                }
                self.expect(Tok::RBrace)?;
            }
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Spawn(ent, inits));
        }
        if self.eat_kw("kill") {
            let e = self.parse_expr()?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Kill(e));
        }
        // v20 POOLS: `push Trail { x: 1.0, life: 30 };` — append a row.
        // Mirrors spawn's init-list form (fields in written order, defaults
        // for the rest). `push Trail;` (no inits) is valid too.
        if self.eat_kw("push") {
            let pool = self.parse_qual_ident()?;
            let mut inits = Vec::new();
            if matches!(self.peek(), Tok::LBrace) {
                self.pos += 1;
                while !matches!(self.peek(), Tok::RBrace) {
                    let f = self.expect_ident()?;
                    self.expect(Tok::Colon)?;
                    let e = self.parse_expr()?;
                    if f == "size" {
                        self.expect(Tok::Comma)?;
                        let e2 = self.parse_expr()?;
                        inits.push(("size_w".to_string(), e));
                        inits.push(("size_h".to_string(), e2));
                    } else if f == "area" {
                        self.expect(Tok::Comma)?;
                        let e2 = self.parse_expr()?;
                        inits.push(("area_w".to_string(), e));
                        inits.push(("area_h".to_string(), e2));
                    } else if f == "ray" {
                        inits.push(("ray0".to_string(), e));
                        let mut ri = 1;
                        while ri < 5 {
                            self.expect(Tok::Comma)?;
                            let e2 = self.parse_expr()?;
                            inits.push((format!("ray{}", ri), e2));
                            ri += 1;
                        }
                    } else if f == "label_str" {
                        inits.push(("label_str".to_string(), e));
                    } else {
                        inits.push((f, e));
                    }
                    if matches!(self.peek(), Tok::Comma) { self.pos += 1; }
                }
                self.expect(Tok::RBrace)?;
            }
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PoolPush(pool, inits));
        }
        // v20 POOLS: `remove(t);` — gen-checked swap-remove by handle.
        if self.eat_kw("remove") {
            let e = self.parse_expr()?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PoolRemove(e));
        }
        // v21 DICTS: `mput(D, key, val);` — insert or overwrite.
        if self.is_kw("mput") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let d = self.parse_qual_ident()?;
            self.expect(Tok::Comma)?;
            let k = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let v = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::MapPut(d, k, v));
        }
        // v21 DICTS: `mdel(D, key);` — remove (missing key: no-op).
        if self.is_kw("mdel") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let d = self.parse_qual_ident()?;
            self.expect(Tok::Comma)?;
            let k = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::MapDel(d, k));
        }
        // v21 SORT: `psort(Pool, field);` / `psort(Pool, field, 1);` —
        // stable engine-side radix sort by the field key (3rd arg: 0 asc,
        // 1 desc; default 0).
        if self.is_kw("psort") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let pool = self.parse_qual_ident()?;
            self.expect(Tok::Comma)?;
            let field = self.expect_ident()?;
            let mut dir: u8 = 0;
            if matches!(self.peek(), Tok::Comma) {
                self.pos += 1;
                dir = match self.next() {
                    Tok::Int(v) if v <= 1 => v as u8,
                    other => return Err(format!("line {}:{}: psort direction is 0 (ascending) or 1 (descending), found {:?}", self.line(), self.col(), other)),
                };
            }
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PSort(pool, field, dir));
        }
        // v22 QUEUES: `qpush(Q, val);` — FIFO ring append.
        if self.is_kw("qpush") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let q = self.parse_qual_ident()?;
            self.expect(Tok::Comma)?;
            let v = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::QPush(q, v));
        }
        // v22 STACKS: `spush(S, val);` — LIFO append.
        if self.is_kw("spush") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let s = self.parse_qual_ident()?;
            self.expect(Tok::Comma)?;
            let v = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::SPush(s, v));
        }
        // v22 ARRAYS: `afill(A, val);` — fill the whole array (memset).
        if self.is_kw("afill") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let a = self.parse_qual_ident()?;
            self.expect(Tok::Comma)?;
            let v = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::AFill(a, v));
        }
        // v22 ARRAYS: `acopy(dst, src, n);` — copy the first n cells.
        if self.is_kw("acopy") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let d = self.parse_qual_ident()?;
            self.expect(Tok::Comma)?;
            let s = self.parse_qual_ident()?;
            self.expect(Tok::Comma)?;
            let n = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::ACopy(d, s, n));
        }
        // v22 ARRAYS: `ashuffle(A, n);` — deterministic Fisher-Yates.
        if self.is_kw("ashuffle") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let a = self.parse_qual_ident()?;
            self.expect(Tok::Comma)?;
            let n = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::AShuf(a, n));
        }
        // v21 ARCADE: draw_numz(v, digits, x, y, rgba); — zero-padded draw.
        if self.is_kw("draw_numz") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let v = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let (dl, dc) = (self.line(), self.col());
            let digits = match self.next() {
                Tok::Int(v) if (1..=9).contains(&v) => v,
                other => return Err(format!("line {}:{}: draw_numz digits must be a literal 1..=9, found {:?}", dl, dc, other)),
            };
            self.expect(Tok::Comma)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let rgba = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::DrawNumZ(v, digits, x, y, rgba));
        }
        // v20 COROUTINES: `state hunt { ... }` — only meaningful inside
        // update(e: T); states::expand validates placement + lowers.
        if self.is_kw("state") && matches!(self.peek_at(1), Tok::Ident(_)) {
            self.pos += 1;
            let name = self.expect_ident()?;
            let body = self.parse_block()?;
            return Ok(Stmt::State(name, body));
        }
        // v20 COROUTINES: `wait(n);` — suspend the state body n frames.
        if self.is_kw("wait") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let e = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Wait(e));
        }
        // v20 COROUTINES: `-> hunt;` — state transition (the v8 guard arrow
        // token, statement-position).
        if matches!(self.peek(), Tok::Arrow) {
            self.pos += 1;
            let name = self.expect_ident()?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::GotoState(name));
        }
        // v20 SIGNALS: `emit #death;` — fire the handlers in order.
        // v23.13 FIX: the PARTICLES form `emit(#name, x, y);` (parsed below,
        // v10) used to be UNREACHABLE — this bare-`emit` branch sat earlier
        // in the chain and ate the keyword unconditionally, so any game
        // using the documented particle-trigger syntax died with "expected
        // #atom, found LParen". Disambiguate on the token after `emit`:
        // `(` = particle burst, `#atom` = signal. (Found by VOIDRUNNER's
        // first compile — the v23.13 game round flushing out a 4-version-old
        // statement-form regression.)
        if self.is_kw("emit") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let a = self.expect_atom()?;
            let mut args = Vec::new();
            while matches!(self.peek(), Tok::Comma) {
                self.pos += 1;
                args.push(self.parse_expr()?);
            }
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            let name = self.atom_names.get(a as usize).cloned()
                .ok_or_else(|| format!("line {}:{}: bad emit atom", self.line(), self.col()))?;
            return Ok(Stmt::CallStmt(format!("emit_{}", name), args));
        }
        if self.eat_kw("emit") {
            let a = self.expect_atom()?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Emit(a));
        }
        if self.eat_kw("return") {
            // v17 RETURN VALUES: `return;` or `return expr;`
            if matches!(self.peek(), Tok::Semi) {
                self.pos += 1;
                return Ok(Stmt::Return(None));
            }
            let e = self.parse_expr()?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Return(Some(e)));
        }
        // v8 OPTIMIZER subsystem 5: fsm_step(#name); — the whole AI tick in
        // one statement; expanded branchlessly by opt::fsm before codegen.
        if self.is_kw("fsm_step") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let a = self.expect_atom()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::FsmStep(a));
        }
        // (v10 PARTICLES emit(#name, x, y) is parsed up with the signals
        //  disambiguation — see the v23.13 fix comment there.)
        if self.eat_kw("call") {
            let name = self.parse_qual_ident()?;
            if matches!(self.peek(), Tok::LBracket) {
                // call table[key](ent);
                self.pos += 1;
                let key = self.parse_expr()?;
                self.expect(Tok::RBracket)?;
                self.expect(Tok::LParen)?;
                let ent = self.expect_ident()?;
                self.expect(Tok::RParen)?;
                self.expect(Tok::Semi)?;
                return Ok(Stmt::CallTable(name, Box::new(key), ent));
            }
            self.expect(Tok::LParen)?;
            let mut args = Vec::new();
            while !matches!(self.peek(), Tok::RParen) {
                args.push(self.parse_expr()?);
                if matches!(self.peek(), Tok::Comma) { self.pos += 1; }
            }
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::CallStmt(name, args));
        }
        // atom-keyword statements
        if self.is_kw("sfx") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let a = self.expect_atom()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Sfx(a));
        }
        if self.is_kw("music") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let a = self.expect_atom()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Music(a));
        }
        if self.is_kw("stop_music") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::StopMusic);
        }
        if self.is_kw("shake") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let (line, col) = (self.line(), self.col());
            let amp = match self.next() {
                Tok::Int(v) => v,
                other => return Err(format!("line {}:{}: shake amplitude must be an integer literal 0..255, found {:?}", line, col, other)),
            };
            if amp > 255 {
                return Err(format!("line {}:{}: shake amplitude out of range 0..255: {}", line, col, amp));
            }
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Shake(amp as u32));
        }
        if self.is_kw("cam3") && matches!(self.peek_at(1), Tok::LParen) {
            // v11 3D: cam3(x, y, z, yaw, pitch) — position the 3D camera.
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let z = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let yaw = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let pitch = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Cam3(x, y, z, yaw, pitch));
        }
        if self.is_kw("draw3d") && matches!(self.peek_at(1), Tok::LParen) {
            // v11 3D: draw3d(mesh, n, x, y, z, yaw, rgba) — the engine-side
            // mesh pipeline over a global vertex array (see ast::Stmt::Draw3d).
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let arr = self.parse_qual_ident()?;
            self.expect(Tok::Comma)?;
            let n = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let z = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let yaw = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let rgba = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Draw3d { arr, n, x, y, z, yaw, rgba });
        }
        if self.is_kw("drawq") && matches!(self.peek_at(1), Tok::LParen) {
            // v78 OPT_RENDER STAGED-B / v79 WAVE 3: drawq(#arch, x, y, z, r,
            // tok, rgba); — ONE packed 24 B row appended to the archetype's
            // ring on the analytic draw plane (docs/OPT_RENDER.md section 8).
            // x/y/z/r/tok are fixed-point (the VM converts by the exact /256
            // scale); rgba is a u32 passthrough. tok is the row's u16
            // PAYLOAD — clamped to [0, 65535] on append, per-kind meaning
            // by the manifest's contract (capsule: the Q8.8 half-length;
            // sphere/glow/box: ignored). The #arch atom is resolved by the
            // checker against the render block's slot table.
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let arch = self.expect_atom()?;
            self.expect(Tok::Comma)?;
            // Slice 13c: the emitter source form `drawq(#slot, emitter, ...)`.
            // `emitter` is a source keyword, not a spec drawq kind (it adds
            // no draw row; it registers an OutArena emitter for the tick).
            let is_emitter = matches!(self.peek(), Tok::Ident(n) if n == "emitter")
                && matches!(self.peek_at(1), Tok::Comma);
            let kind: Option<u8> = if is_emitter {
                self.pos += 1;
                self.expect(Tok::Comma)?;
                None
            } else {
                // the OPTIONAL kind argument: a spec kind name followed by a
                // comma (drawq(#a, sphere, x, ...)). The legacy form starts
                // with an expression, so the two never collide.
                match self.peek() {
                    Tok::Ident(n) => match crate::gen_spec_registry::drawq_kind_id(n) {
                        Some(id) if matches!(self.peek_at(1), Tok::Comma) => {
                            self.pos += 1;
                            self.expect(Tok::Comma)?;
                            Some(id)
                        }
                        _ => None,
                    },
                    _ => None,
                }
            };
            let mut vals: Vec<Expr> = Vec::new();
            vals.push(self.parse_expr()?);
            while matches!(self.peek(), Tok::Comma) {
                self.pos += 1;
                vals.push(self.parse_expr()?);
            }
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            // Slice 13c: emitter form. Values: x, y, dir, spread, speed,
            // rate, life, size0, size1, col0, col1, grav, max.
            if is_emitter {
                if vals.len() != 13 {
                    return Err(format!("line {}:{}: error[E_PARTICLE_BAD_ARGS]: drawq emitter expects 13 args (x, y, dir, spread, speed, rate, life, size0, size1, col0, col1, grav, max), got {}", self.line(), self.col(), vals.len()));
                }
                let mut it = vals.into_iter();
                let x = it.next().unwrap();
                let y = it.next().unwrap();
                let dir = it.next().unwrap();
                let spread = it.next().unwrap();
                let speed = it.next().unwrap();
                let rate = it.next().unwrap();
                let life = it.next().unwrap();
                let size0 = it.next().unwrap();
                let size1 = it.next().unwrap();
                let col0 = it.next().unwrap();
                let col1 = it.next().unwrap();
                let grav = it.next().unwrap();
                let max = it.next().unwrap();
                if let Expr::IntLit(v) = &max {
                    if *v < 1 || *v > 512 {
                        return Err(format!("line {}:{}: error[E_PARTICLE_BAD_MAX]: emitter max count {} must be 1..512", self.line(), self.col(), v));
                    }
                }
                if let Expr::IntLit(v) = &life {
                    if *v <= 0 {
                        return Err(format!("line {}:{}: error[E_PARTICLE_BAD_LIFE]: emitter lifetime must be > 0 ticks", self.line(), self.col()));
                    }
                }
                self.particle_emitters += 1;
                if self.particle_emitters > 8 {
                    return Err(format!("line {}:{}: error[E_PARTICLE_OVER_CAP]: more than 8 particle emitters", self.line(), self.col()));
                }
                return Ok(Stmt::DrawQ {
                    kind, arch,
                    x: Expr::IntLit(0), y: Expr::IntLit(0), z: Expr::IntLit(0),
                    r: Expr::IntLit(0), tok: Expr::IntLit(0), rgba: Expr::IntLit(0),
                    obox: None,
                    emitter: Some(crate::ast::Emitter { x, y, dir, spread, speed, rate, life, size0, size1, col0, col1, grav, max }),
                });
            }
            // Slice 3b: the explicit box kind has a 10-arg oriented form
            // (x,y,z,hx,hy,hz,rx,ry,rz,rgba); the legacy form is 6 args.
            let light_kind0 = crate::gen_spec_registry::drawq_kind_id("light");
            if vals.len() == 7 && kind.is_some() && kind == light_kind0 {
                let mut it = vals.into_iter();
                let lk = it.next().unwrap();
                let x = it.next().unwrap();
                let y = it.next().unwrap();
                let z = it.next().unwrap();
                let falloff = it.next().unwrap();
                let intensity = it.next().unwrap();
                let rgba = it.next().unwrap();
                if let crate::ast::Expr::IntLit(v) = &lk { if *v != 0 { return Err(format!("line {}:{}: error[E_LIGHT_BAD_KIND]: light kind must be 0 (point); spot lights are not implemented yet", self.line(), self.col())); } }
                if let crate::ast::Expr::IntLit(v) = &falloff { if *v == 0 { return Err(format!("line {}:{}: error[E_LIGHT_BAD_FALLOFF]: light falloff exponent must be > 0 (Q24.8)", self.line(), self.col())); } }
                if let crate::ast::Expr::FixLit(v) = &falloff { if *v <= 0 { return Err(format!("line {}:{}: error[E_LIGHT_BAD_FALLOFF]: light falloff exponent must be > 0 (Q24.8)", self.line(), self.col())); } }
                self.light_points += 1;
                if self.light_points > 16 { return Err(format!("line {}:{}: error[E_LIGHT_OVER_CAP]: more than 16 point lights", self.line(), self.col())); }
                return Ok(Stmt::DrawQ { kind, arch, x, y, z, r: intensity, tok: falloff, rgba,
                    obox: Some(crate::ast::OBox { hx: lk, hy: Expr::IntLit(0), hz: Expr::IntLit(0), rx: Expr::IntLit(12345), ry: Expr::IntLit(0), rz: Expr::IntLit(0) }), emitter: None,
                });
            }
            if vals.len() == 6 && kind.is_some() && kind == light_kind0 {
                let mut it = vals.into_iter();
                let lk = it.next().unwrap();
                let ax = it.next().unwrap(); let ay = it.next().unwrap(); let az = it.next().unwrap();
                let intensity = it.next().unwrap(); let rgba = it.next().unwrap();
                if let crate::ast::Expr::IntLit(v) = &lk {
                    if *v == 3 {
                        // Slice 13a: 2D light flag on DRAWQ_LIGHT (kind 3). Fields: x, y, radius, intensity, rgba.
                        if let crate::ast::Expr::IntLit(rv) = &az { if *rv <= 0 { return Err(format!("line {}:{}: error[E_LIGHT_BAD_FALLOFF]: 2D light radius must be > 0 (Q24.8)", self.line(), self.col())); } }
                        if let crate::ast::Expr::FixLit(rv) = &az { if *rv <= 0 { return Err(format!("line {}:{}: error[E_LIGHT_BAD_FALLOFF]: 2D light radius must be > 0 (Q24.8)", self.line(), self.col())); } }
                        self.light_2d += 1;
                        if self.light_2d > 16 { return Err(format!("line {}:{}: error[E_LIGHT_OVER_CAP]: more than 16 2D lights", self.line(), self.col())); }
                        return Ok(Stmt::DrawQ { kind, arch, x: ax, y: ay, z: az, r: intensity, tok: Expr::IntLit(0), rgba,
                            obox: Some(crate::ast::OBox { hx: lk, hy: Expr::IntLit(0), hz: Expr::IntLit(0), rx: Expr::IntLit(12346), ry: Expr::IntLit(0), rz: Expr::IntLit(0) }), emitter: None });
                    }
                    if *v != 2 { return Err(format!("line {}:{}: error[E_LIGHT_BAD_KIND]: sun light kind must be 2", self.line(), self.col())); }
                }
                let lit = |e: &Expr| -> Option<i64> { match e { crate::ast::Expr::IntLit(v) => Some((*v as i64) * 256), crate::ast::Expr::FixLit(v) => Some(*v as i64), _ => None } };
                if let (Some(a), Some(b), Some(c)) = (lit(&ax), lit(&ay), lit(&az)) { if a == 0 && b == 0 && c == 0 { return Err(format!("line {}:{}: error[E_LIGHT_BAD_CONE]: sun aim must be non-zero", self.line(), self.col())); } }
                self.light_suns += 1;
                if self.light_suns > 1 { return Err(format!("line {}:{}: error[E_LIGHT_OVER_CAP]: more than 1 sun light", self.line(), self.col())); }
                return Ok(Stmt::DrawQ { kind, arch, x: ax, y: ay, z: az, r: intensity, tok: Expr::IntLit(0), rgba, obox: None, emitter: None });
            }
            if vals.len() == 13 && kind.is_some() && kind == light_kind0 {
                let mut it = vals.into_iter();
                let lk = it.next().unwrap(); let x = it.next().unwrap(); let y = it.next().unwrap(); let z = it.next().unwrap();
                let ax = it.next().unwrap(); let ay = it.next().unwrap(); let az = it.next().unwrap();
                let range = it.next().unwrap(); let inner = it.next().unwrap(); let outer = it.next().unwrap();
                let falloff = it.next().unwrap(); let intensity = it.next().unwrap(); let rgba = it.next().unwrap();
                if let crate::ast::Expr::IntLit(v) = &lk { if *v != 1 { return Err(format!("line {}:{}: error[E_LIGHT_BAD_KIND]: spot light kind must be 1", self.line(), self.col())); } }
                if let crate::ast::Expr::IntLit(v) = &falloff { if *v == 0 { return Err(format!("line {}:{}: error[E_LIGHT_BAD_FALLOFF]: light falloff exponent must be > 0 (Q24.8)", self.line(), self.col())); } }
                if let crate::ast::Expr::FixLit(v) = &falloff { if *v <= 0 { return Err(format!("line {}:{}: error[E_LIGHT_BAD_FALLOFF]: light falloff exponent must be > 0 (Q24.8)", self.line(), self.col())); } }
                let lit = |e: &Expr| -> Option<i64> { match e { crate::ast::Expr::IntLit(v) => Some((*v as i64) * 256), crate::ast::Expr::FixLit(v) => Some(*v as i64), _ => None } };
                let mut aim_zero = false; let mut cone_bad = false; let mut iv = 0i64; let mut ov = 0i64;
                if let (Some(a), Some(b), Some(c)) = (lit(&ax), lit(&ay), lit(&az)) { if a == 0 && b == 0 && c == 0 { aim_zero = true; } }
                if let (Some(a), Some(b)) = (lit(&inner), lit(&outer)) { iv = a; ov = b; if a <= b { cone_bad = true; } }
                for e in [&inner, &outer] { if let Some(v) = lit(e) { if v < -256 || v > 256 { cone_bad = true; } } }
                let _ = (iv, ov);
                if aim_zero || cone_bad { return Err(format!("line {}:{}: error[E_LIGHT_BAD_CONE]: spot aim must be non-zero and cosines in [-1,1] with inner > outer", self.line(), self.col())); }
                self.light_spots += 1;
                if self.light_spots > 8 { return Err(format!("line {}:{}: error[E_LIGHT_OVER_CAP]: more than 8 spot lights", self.line(), self.col())); }
                let wrap = |e: Expr| Expr::Call("ang".to_string(), vec![e]);
                return Ok(Stmt::DrawQ { kind, arch, x, y, z, r: falloff, tok: intensity, rgba,
                    obox: Some(crate::ast::OBox { hx: ax, hy: ay, hz: az, rx: wrap(range), ry: wrap(inner), rz: wrap(outer) }), emitter: None,
                });
            }
            let box_kind = crate::gen_spec_registry::drawq_kind_id("box");
            let mesh_kind = crate::gen_spec_registry::drawq_kind_id("mesh");
            let terrain_kind = crate::gen_spec_registry::drawq_kind_id("terrain");
            if vals.len() == 9 && kind.is_some() && kind == terrain_kind {
                let mut it = vals.into_iter();
                let _unused = it.next().unwrap();
                let x = it.next().unwrap();
                let y = it.next().unwrap();
                let z = it.next().unwrap();
                let rx = it.next().unwrap();
                let ry = it.next().unwrap();
                let rz = it.next().unwrap();
                let mat = it.next().unwrap();
                let rgba = it.next().unwrap();
                return Ok(Stmt::DrawQ { kind, arch, x, y, z,
                    r: Expr::IntLit(0), tok: mat, rgba,
                    obox: Some(crate::ast::OBox { hx: Expr::IntLit(0), hy: Expr::IntLit(0), hz: Expr::IntLit(0), rx, ry, rz }), emitter: None,
                });
            }
            if vals.len() == 9 && kind.is_some() && kind == mesh_kind {
                let mut it = vals.into_iter();
                let mesh_slot = it.next().unwrap();
                let x = it.next().unwrap();
                let y = it.next().unwrap();
                let z = it.next().unwrap();
                let rx = it.next().unwrap();
                let ry = it.next().unwrap();
                let rz = it.next().unwrap();
                let mat = it.next().unwrap();
                let rgba = it.next().unwrap();
                return Ok(Stmt::DrawQ { kind, arch, x, y, z,
                    r: mesh_slot, tok: mat, rgba,
                    obox: Some(crate::ast::OBox { hx: Expr::IntLit(0), hy: Expr::IntLit(0), hz: Expr::IntLit(0), rx, ry, rz }), emitter: None,
                });
            }
            if vals.len() == 10 && kind.is_some() && kind == box_kind {
                let mut it = vals.into_iter();
                let x = it.next().unwrap();
                let y = it.next().unwrap();
                let z = it.next().unwrap();
                let hx = it.next().unwrap();
                let hy = it.next().unwrap();
                let hz = it.next().unwrap();
                let rx = it.next().unwrap();
                let ry = it.next().unwrap();
                let rz = it.next().unwrap();
                let rgba = it.next().unwrap();
                return Ok(Stmt::DrawQ {
                    kind, arch, x, y, z,
                    r: Expr::IntLit(0), tok: Expr::IntLit(0), rgba,
                    obox: Some(crate::ast::OBox { hx, hy, hz, rx, ry, rz }), emitter: None,
                });
            }
            if vals.len() != 6 {
                return Err(self.err("drawq expects 6 args (x, y, z, r, tok, rgba), with box kind 10 args, or with mesh kind 9 args (mesh, x, y, z, rx, ry, rz, mat, rgba)"));
            }
            let mut it = vals.into_iter();
            let x = it.next().unwrap();
            let y = it.next().unwrap();
            let z = it.next().unwrap();
            let r = it.next().unwrap();
            let tok = it.next().unwrap();
            let rgba = it.next().unwrap();
            return Ok(Stmt::DrawQ { kind, arch, x, y, z, r, tok, rgba, obox: None, emitter: None });
        }
        if self.is_kw("draw3di") && matches!(self.peek_at(1), Tok::LParen) {
            // v12: draw3di(verts, nv, idx, ni, x, y, z, yaw, rgba) — the
            // INDEXED mesh pass over a shared vertex buffer + index buffer.
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let verts = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let nv = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let idx = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let ni = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let z = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let yaw = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let rgba = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Draw3DI { verts, nv, idx, ni, x, y, z, yaw, rgba });
        }
        if self.is_kw("draw3dit") && matches!(self.peek_at(1), Tok::LParen) {
            // v32: draw3dit(verts, uvs, nv, idx, ni, x, y, z, yaw, tex, rgba)
            // — the TEXTURED indexed mesh pass: draw3di's pipeline plus a
            // per-vertex UV plane (2 int cells per vertex, 0..65535
            // sprite-local normalized — the v29 atlas convention) and a
            // texture id (the sprite-domain atlas rect). The UVs ride the
            // stream's u,v slots; the CPU raster stays flat-shaded.
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let verts = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let uvs = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let nv = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let idx = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let ni = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let z = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let yaw = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let tex = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let rgba = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Draw3DIT { verts, uvs, nv, idx, ni, x, y, z, yaw, tex, rgba });
        }
        // v12 ARTICULATION: quat_aa / qmul / m4qt / m4mul / skinv — mat4 &
        // quat builtins over global arrays (see ast::Stmt for the layouts).
        // All array arguments are plain names resolved by the checker; every
        // other argument is a full expression.
        if self.is_kw("quat_aa") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let q = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let off = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ax = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ay = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let az = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ang = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::QuatAA { q, off, ax, ay, az, ang });
        }
        if self.is_kw("qmul") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let d = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let doff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let a = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let aoff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let b = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let boff = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::QMul { d, doff, a, aoff, b, boff });
        }
        if self.is_kw("rotor_mul") && matches!(self.peek_at(1), Tok::LParen) {
            // rotor_mul(d, doff, a, aoff, b, boff) — d = normalize(a*b)
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let d = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let doff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let a = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let aoff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let b = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let boff = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::RotorMul { d, doff, a, aoff, b, boff });
        }
        if (self.is_kw("rotor_pt") || self.is_kw("rotor_nrm"))
            && matches!(self.peek_at(1), Tok::LParen)
        {
            // rotor_pt / rotor_nrm (d, doff, q, qoff, x, y, z)
            let is_pt = self.is_kw("rotor_pt");
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let d = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let doff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let q = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let qoff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let z = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(if is_pt {
                Stmt::RotorPt { d, doff, q, qoff, x, y, z }
            } else {
                Stmt::RotorNrm { d, doff, q, qoff, x, y, z }
            });
        }
        // B1 texture atlas statements
        if self.is_kw("tex_set") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let tile = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let src = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let off = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let w = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let h = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::TexSet { tile, src, off, w, h });
        }
        if self.is_kw("mesh_tile") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let verts = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let tile = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let repeat = self.parse_expr()?;
            let filter = if matches!(self.peek(), Tok::Comma) {
                self.expect(Tok::Comma)?;
                Some(self.parse_expr()?)
            } else {
                None
            };
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::MeshTile { verts, tile, repeat, filter });
        }
        // A2: the 3D collision world statements
        if self.is_kw("phys_reset") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysReset);
        }
        if self.is_kw("phys_add_box") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let cx = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let cy = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let cz = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let hx = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let hy = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let hz = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let q = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let qoff = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysAddBox { cx, cy, cz, hx, hy, hz, q, qoff });
        }
        if self.is_kw("phys_add_sphere") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let cx = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let cy = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let cz = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let r = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysAddSphere { cx, cy, cz, r });
        }
        if self.is_kw("phys_add_capsule") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let ax = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ay = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let az = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let bx = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let by = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let bz = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let r = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysAddCapsule { ax, ay, az, bx, by, bz, r });
        }
        if self.is_kw("phys_hit") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let out = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let off = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let index = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysHit { out, off, index });
        }
        if self.is_kw("phys_ray_hit") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let out = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let off = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysRayHit { out, off });
        }
        if self.is_kw("phys_gravity") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let z = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysGravity { x, y, z });
        }
        if self.is_kw("phys_set_body_vel") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let vx = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let vy = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let vz = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysSetBodyVel { id, vx, vy, vz });
        }
        if self.is_kw("phys_get_body_pos") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let out = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let off = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysGetBodyPos { id, out, off });
        }
        if self.is_kw("phys_get_body_vel") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let out = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let off = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysGetBodyVel { id, out, off });
        }
        if (self.is_kw("phys_set_body_ang_vel") || self.is_kw("phys_set_ang_vel") || self.is_kw("set_ang_vel")) && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let wx = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let wy = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let wz = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysSetBodyAngVel { id, wx, wy, wz });
        }
        if (self.is_kw("phys_get_body_ang_vel") || self.is_kw("phys_get_ang_vel") || self.is_kw("get_ang_vel")) && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let out = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let off = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysGetBodyAngVel { id, out, off });
        }
        if (self.is_kw("phys_get_rot") || self.is_kw("get_rot")) && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let out = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let off = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysGetBodyRot { id, out, off });
        }
        if (self.is_kw("phys_apply_impulse") || self.is_kw("apply_impulse")) && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ix = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let iy = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let iz = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let px = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let py = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let pz = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysApplyImpulse { id, ix, iy, iz, px, py, pz });
        }
        if (self.is_kw("phys_apply_torque_impulse") || self.is_kw("apply_torque_impulse")) && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let tx = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ty = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let tz = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysApplyTorqueImpulse { id, tx, ty, tz });
        }
        if (self.is_kw("phys_set_solver") || self.is_kw("set_solver")) && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let iterations = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let slop = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let threshold = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::PhysSetSolver { iterations, slop, threshold });
        }
        if self.is_kw("m4qt") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let m = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let moff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let q = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let qoff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let tx = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ty = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let tz = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::M4QT { m, moff, q, qoff, tx, ty, tz });
        }
        if self.is_kw("m4mul") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let d = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let doff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let a = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let aoff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let b = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let boff = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::M4Mul { d, doff, a, aoff, b, boff });
        }
        if self.is_kw("skinv") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let v = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let voff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let m = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let moff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let z = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::SkinV { v, voff, m, moff, x, y, z });
        }
        // v17 3D: m4look(m, off, ex, ey, ez, tx, ty, tz); — aim a matrix at
        // a target point (engine handedness, +Z up). One native opcode.
        if self.is_kw("m4look") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let m = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let moff = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ex = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ey = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ez = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let tx = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let ty = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let tz = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::M4Look { m, moff, ex, ey, ez, tx, ty, tz });
        }
        if self.is_kw("camera") && matches!(self.peek_at(1), Tok::LParen) {
            // v7: camera(x, y) — aim the viewport center at a world point.
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Camera(x, y));
        }
        if self.is_kw("music_vol") && matches!(self.peek_at(1), Tok::LParen) {
            // v7: music_vol(n) — master music volume 0..16 (16 = full).
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let (line, col) = (self.line(), self.col());
            let vol = match self.next() {
                Tok::Int(v) => v,
                other => return Err(format!("line {}:{}: music_vol must be an integer literal 0..16, found {:?}", line, col, other)),
            };
            if vol > 16 {
                return Err(format!("line {}:{}: music_vol out of range 0..16: {}", line, col, vol));
            }
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::MusicVol(vol as u32));
        }
        if self.is_kw("save") && matches!(self.peek_at(1), Tok::LParen) {
            // v7: save(ix, value) — persist a raw 32-bit value to SRAM slot ix.
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let ix = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let v = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Save(ix, v));
        }
        if self.is_kw("goto") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let a = self.expect_atom()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Goto(a));
        }
        if self.is_kw("draw") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let spr = self.expect_atom()?;
            self.expect(Tok::Comma)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let rot = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let scale = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let rgba = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::Draw(spr, x, y, rot, scale, rgba));
        }
        if self.is_kw("audio_reset") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::AudioReset);
        }
        if self.is_kw("light_radius") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let v = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::LightRadius(v));
        }
        if self.is_kw("shadow_pcss") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let v = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::ShadowPcss(v));
        }
        if self.is_kw("shadow_casters") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let v = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::ShadowCasters(v));
        }
        if self.is_kw("audio_listener") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let mut args = Vec::new();
            for k in 0..9 {
                if k > 0 { self.expect(Tok::Comma)?; }
                args.push(self.parse_expr()?);
            }
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::AudioListener(args));
        }
        if self.is_kw("audio_load") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let src = self.parse_arr_ref()?;
            self.expect(Tok::Comma)?;
            let off = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let len = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let rate = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::AudioLoad { id, src, off, len, rate });
        }
        if self.is_kw("audio_stop") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let v = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::AudioStop(v));
        }
        if self.is_kw("audio_gain") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let v = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let g = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::AudioGain(v, g));
        }
        if self.is_kw("audio_mix") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let n = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::AudioMix(n));
        }
        if self.is_kw("str_set") || self.is_kw("str_append") {
            if matches!(self.peek_at(1), Tok::LParen) {
                let is_set = self.is_kw("str_set");
                self.pos += 1;
                self.expect(Tok::LParen)?;
                let id = self.parse_expr()?;
                self.expect(Tok::Comma)?;
                let src = if matches!(self.peek(), Tok::Atom(_)) {
                    StrSource::Text(self.expect_atom()?)
                } else {
                    let arr = self.parse_qual_ident()?;
                    self.expect(Tok::Comma)?;
                    let off = self.parse_expr()?;
                    self.expect(Tok::Comma)?;
                    let len = self.parse_expr()?;
                    StrSource::Arr(arr, off, len)
                };
                self.expect(Tok::RParen)?;
                self.expect(Tok::Semi)?;
                return Ok(if is_set { Stmt::StrSet(id, src) } else { Stmt::StrAppend(id, src) });
            }
        }
        if self.is_kw("str_clear") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::StrClear(id));
        }
        if self.is_kw("str_int") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let id = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let v = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let slot = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let width = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::StrInt(id, v, slot, width));
        }
        if self.is_kw("draw_text") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let a = self.expect_atom()?;
            self.expect(Tok::Comma)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let rgba = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::DrawText(a, x, y, rgba));
        }
        if self.is_kw("draw_num") && matches!(self.peek_at(1), Tok::LParen) {
            self.pos += 1;
            self.expect(Tok::LParen)?;
            let v = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let x = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let y = self.parse_expr()?;
            self.expect(Tok::Comma)?;
            let rgba = self.parse_expr()?;
            self.expect(Tok::RParen)?;
            self.expect(Tok::Semi)?;
            return Ok(Stmt::DrawNum(v, x, y, rgba));
        }
        // assignment: lvalue (=|+=|-=|*=|/=|%=|&=||=|^=|<<=|>>=) expr ;
        let target = self.parse_lvalue()?;
        let op = match self.next() {
            Tok::Eq => AssignOp::Set,
            Tok::PlusEq => AssignOp::Add,
            Tok::MinusEq => AssignOp::Sub,
            Tok::StarEq => AssignOp::Mul,
            Tok::SlashEq => AssignOp::Div,
            Tok::PercentEq => AssignOp::Mod,
            Tok::AmpEq => AssignOp::And,
            Tok::PipeEq => AssignOp::Or,
            Tok::CaretEq => AssignOp::Xor,
            Tok::ShlEq => AssignOp::Shl,
            Tok::UShrEq => AssignOp::UShr,
            Tok::ShrEq => AssignOp::Shr,
            other => return Err(format!("line {}:{}: expected assignment operator, found {:?} (bare expressions are not statements)", self.line(), self.col(), other)),
        };
        let val = self.parse_expr()?;
        self.expect(Tok::Semi)?;
        Ok(Stmt::Assign(target, op, val))
    }

    fn parse_lvalue(&mut self) -> Result<Expr, String> {
        // v53: a lvalue base may be qualified (`a::count = 3;`)
        let name = self.parse_qual_ident()?;
        let mut e = Expr::Ident(name);
        self.parse_postfix(&mut e)?;
        Ok(e)
    }

    /// Shared postfix chain: `.field` and v11 `[index]` (array element).
    /// Used by both lvalues (`a[i] = v`, `e.trail[i] += v`) and expressions.
    fn parse_postfix(&mut self, e: &mut Expr) -> Result<(), String> {
        loop {
            if matches!(self.peek(), Tok::Dot) {
                self.pos += 1;
                let f = self.expect_ident()?;
                *e = Expr::Field(Box::new(e.clone()), f);
            } else if matches!(self.peek(), Tok::LBracket) {
                self.pos += 1;
                let ix = self.parse_expr()?;
                self.expect(Tok::RBracket)?;
                *e = Expr::Index(Box::new(e.clone()), Box::new(ix));
            } else {
                return Ok(());
            }
        }
    }

    fn parse_if(&mut self) -> Result<Stmt, String> {
        let cond = self.parse_expr()?;
        let then_b = self.parse_block()?;
        let mut else_b = Vec::new();
        if self.eat_kw("else") {
            if self.is_kw("if") {
                self.pos += 1;
                else_b.push(self.parse_if()?);
            } else {
                else_b = self.parse_block()?;
            }
        }
        Ok(Stmt::If(cond, then_b, else_b))
    }

    // ---------------- expressions (Pratt) ----------------

    fn parse_expr(&mut self) -> Result<Expr, String> {
        // v17 TERNARY: lowest precedence, right-associative. Only the taken
        // arm evaluates (lowered to JZ/JMP exactly like if/else).
        let cond = self.parse_bin(1)?;
        if matches!(self.peek(), Tok::Question) {
            self.pos += 1;
            let then_e = self.parse_bin(1)?; // middle arm: parenthesize to nest
            self.expect(Tok::Colon)?;
            let else_e = self.parse_expr()?; // right-associative
            return Ok(Expr::Ternary(Box::new(cond), Box::new(then_e), Box::new(else_e)));
        }
        Ok(cond)
    }

    fn tok_prec(&self) -> Option<(u8, BinOp)> {
        let op = match self.peek() {
            Tok::OrOr => BinOp::LOr,
            Tok::AndAnd => BinOp::LAnd,
            Tok::EqEq => BinOp::Eq, Tok::NotEq => BinOp::Ne,
            Tok::Lt => BinOp::Lt, Tok::Gt => BinOp::Gt,
            Tok::Le => BinOp::Le, Tok::Ge => BinOp::Ge,
            Tok::Amp => BinOp::And, Tok::Pipe => BinOp::Or, Tok::Caret => BinOp::Xor,
            Tok::Shl => BinOp::Shl, Tok::Shr => BinOp::Shr, Tok::UShr => BinOp::UShr,
            Tok::Plus => BinOp::Add, Tok::Minus => BinOp::Sub,
            Tok::Star => BinOp::Mul, Tok::Slash => BinOp::Div, Tok::Percent => BinOp::Mod,
            _ => return None,
        };
        let prec = match op {
            BinOp::LOr => 1,
            BinOp::LAnd => 2,
            BinOp::Eq | BinOp::Ne | BinOp::Lt | BinOp::Gt | BinOp::Le | BinOp::Ge => 3,
            BinOp::And | BinOp::Or | BinOp::Xor => 4,
            BinOp::Shl | BinOp::Shr | BinOp::UShr => 5,
            BinOp::Add | BinOp::Sub => 6,
            BinOp::Mul | BinOp::Div | BinOp::Mod => 7,
        };
        Some((prec, op))
    }

    fn parse_bin(&mut self, min_prec: u8) -> Result<Expr, String> {
        let mut lhs = self.parse_unary()?;
        loop {
            if let Some((prec, op)) = self.tok_prec() {
                if prec >= min_prec {
                    self.pos += 1;
                    let rhs = self.parse_bin(prec + 1)?;
                    lhs = Expr::Binary(op, Box::new(lhs), Box::new(rhs));
                    continue;
                }
            }
            break;
        }
        Ok(lhs)
    }

    fn parse_unary(&mut self) -> Result<Expr, String> {
        if matches!(self.peek(), Tok::Minus) {
            self.pos += 1;
            let e = self.parse_unary()?;
            // constant-fold negative literals
            return Ok(match e {
                Expr::IntLit(v) => Expr::IntLit((-(v as i64)) as u32),
                Expr::FixLit(v) => Expr::FixLit(-v),
                // v20: negate = flip the sign bit (exact, IEEE)
                Expr::F32Lit(bits) => Expr::F32Lit(bits ^ 0x8000_0000),
                other => Expr::Unary(UnOp::Neg, Box::new(other)),
            });
        }
        if matches!(self.peek(), Tok::Not) {
            self.pos += 1;
            let e = self.parse_unary()?;
            return Ok(match e {
                Expr::BoolLit(b) => Expr::BoolLit(!b),
                other => Expr::Unary(UnOp::Not, Box::new(other)),
            });
        }
        self.parse_primary()
    }

    fn parse_primary(&mut self) -> Result<Expr, String> {
        // v92 6.2: `spawn Kid { ... }` in expression position yields the
        // handle. The statement form keeps its own path in parse_stmt.
        if self.is_kw("spawn") {
            self.pos += 1;
            let ent = self.parse_qual_ident()?;
            let mut inits = Vec::new();
            if matches!(self.peek(), Tok::LBrace) {
                self.pos += 1;
                while !matches!(self.peek(), Tok::RBrace) {
                    let f = self.expect_ident()?;
                    self.expect(Tok::Colon)?;
                    let e = self.parse_expr()?;
                    if f == "size" {
                        self.expect(Tok::Comma)?;
                        let e2 = self.parse_expr()?;
                        inits.push(("size_w".to_string(), e));
                        inits.push(("size_h".to_string(), e2));
                    } else if f == "area" {
                        self.expect(Tok::Comma)?;
                        let e2 = self.parse_expr()?;
                        inits.push(("area_w".to_string(), e));
                        inits.push(("area_h".to_string(), e2));
                    } else if f == "ray" {
                        inits.push(("ray0".to_string(), e));
                        let mut ri = 1;
                        while ri < 5 {
                            self.expect(Tok::Comma)?;
                            let e2 = self.parse_expr()?;
                            inits.push((format!("ray{}", ri), e2));
                            ri += 1;
                        }
                    } else if f == "label_str" {
                        inits.push(("label_str".to_string(), e));
                    } else {
                        inits.push((f, e));
                    }
                    if matches!(self.peek(), Tok::Comma) { self.pos += 1; }
                }
                self.expect(Tok::RBrace)?;
            }
            return Ok(Expr::Spawn(ent, inits));
        }

        // v23.2: capture the token's OWN position before consuming — the old
        // code consumed via next() then errored with the FOLLOWING token's
        // position, so "unexpected token" errors pointed one token late.
        let (line0, col0) = (self.line(), self.col());
        let mut e = match self.next() {
            Tok::Int(v) => Expr::IntLit(v),
            Tok::Fix(v) => Expr::FixLit(v),
            Tok::F32(bits) => Expr::F32Lit(bits),
            Tok::F64(bits) => Expr::F64Lit(bits), // v23 TIER-1: f64 literal
            // F3: dd literal -> builtin call dd_lit(hi_bits_f64, lo_bits_f64);
            // the checker/codegen recognize it and push the two f64 cells
            // without floating-point conversion (raw bits preserved).
            Tok::DD(hi, lo) => Expr::Call("dd_lit".to_string(), vec![Expr::F64Lit(hi), Expr::F64Lit(lo)]),
            Tok::I64(bits) => Expr::I64Lit(bits), // v54: i64 literal (raw bits)
            Tok::U64(bits) => Expr::U64Lit(bits), // v54: u64 literal (raw bits)
            Tok::Atom(a) => Expr::Atom(a),
            Tok::LParen => {
                let inner = self.parse_expr()?;
                self.expect(Tok::RParen)?;
                inner
            }
            Tok::Ident(name) => {
                // v53 NAMESPACES: fold a qualified reference (`a::b`) into ONE
                // identifier carrying the "::" spelling — the scope layer
                // resolves it against the namespace tree. The lexer's ident
                // charset excludes ':', so this can never alias a real name.
                let name = if matches!(self.peek(), Tok::ColonColon) {
                    let mut n = name;
                    while matches!(self.peek(), Tok::ColonColon) {
                        self.pos += 1;
                        let seg = self.expect_ident()?;
                        n.push_str("::");
                        n.push_str(&seg);
                    }
                    n
                } else { name };
                if name == "true" { Expr::BoolLit(true) }
                else if name == "false" { Expr::BoolLit(false) }
                else if matches!(self.peek(), Tok::LParen) {
                    self.pos += 1;
                    let mut args = Vec::new();
                    while !matches!(self.peek(), Tok::RParen) {
                        args.push(self.parse_expr()?);
                        if matches!(self.peek(), Tok::Comma) { self.pos += 1; }
                    }
                    self.expect(Tok::RParen)?;
                    Expr::Call(name, args)
                } else {
                    Expr::Ident(name)
                }
            }
            other => return Err(format!("line {}:{}: unexpected token in expression: {:?}", line0, col0, other)),
        };
        // postfix field access + v11 array indexing
        self.parse_postfix(&mut e)?;
        Ok(e)
    }
}
