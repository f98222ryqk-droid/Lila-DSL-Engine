//! ===========================================================================
//! build.rs — the Table-Driven Synthesis Pipeline (docs/OPT_RENDER.md §13)
//! ===========================================================================
//! THE FEATURE MANIFEST CODE GENERATOR. `spec/render_spec.toml` is the
//! single source of truth for cross-layer features; this script parses it
//! (strict, line-aware) and stamps out every piece of cross-layer glue:
//!
//!   compiler/src/gen_spec_registry.rs    the Rust registry (PrimKind enum,
//!                                        wire bytes, solver routing, limits)
//!   compiler/src/gen_opcodes.rs          the VM opcode vocabulary (OP_* consts,
//!                                        sig forms, disasm mnemonics) — v81:
//!                                        the full 224-op table, glob
//!                                        re-exported as codegen::OP_*
//!   compiler/src/gen_spec_gates.rs       the Rust differential gates
//!   runtime/src/gen_spec_registry.zig    the Zig registry + comptime
//!                                        cross-pins vs mosaic.zig's Kind and
//!                                        core.zig's OP_* constants
//!   runtime/src/gen_gates.zig            the Zig gate harness
//!   runtime/src/gen_host_abi.zig         the HOST ABI registry + the
//!                                        comptime export-signature pins
//!                                        (v82: the [[host_intrinsic]]
//!                                        surface — lila_c.zig <-> lila.h
//!                                        <-> LilaBridge.cs)
//!
//! THE FOUR RULES (the pipeline's contract with the future):
//!   R1  generated files land at TRACKED SOURCE PATHS (committed, never
//!       OUT_DIR) — a spec change shows in git diff as the exact
//!       synthesized lines. Files are written ONLY when content changes,
//!       so cargo never rebuilds on a no-op regeneration.
//!   R2  every generated arm carries its spec line number
//!       (`// [spec/render_spec.toml:42]`) — a compile error in generated
//!       code points at the spec entry in seconds.
//!   R3  a gate harness is synthesized BESIDE every feature: Rust probes
//!       drive the REAL lexer+parser at the spec's declared limits, Zig
//!       gates cross-pin the wire bytes against the handwritten Kind enum
//!       and pin the 24 B drawq row ABI.
//!   R4  complex math STAYS HANDWRITTEN (mosaic.zig / render_emit.rs);
//!       only routing, wire bytes, limits and gates are generated.
//!
//! DETERMINISM: the same spec bytes synthesize byte-identical output —
//! no timestamps, no absolute paths, entries in spec (declaration) order.
//! SPEC_HASH is FNV-1a over the CANONICAL form (comments and layout
//! excluded), stamped into BOTH the Rust and Zig registries; the gates
//! cross-pin the two (scripts/render_gate.sh step 0 pins it a third time).
//!
//! STRICTNESS: unknown sections, unknown keys, wrong value types,
//! duplicates and missing required keys are LOUD build errors with spec
//! line numbers — a malformed feature block fails the build, not the
//! render.

use std::fmt::Write as _;
use std::path::{Path, PathBuf};

// ---------------------------------------------------------------------------
// the parsed spec model
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq)]
enum Value {
    Str(String),
    Int(i64),
    Bool(bool),
    List(Vec<String>),
}

impl Value {
    fn type_name(&self) -> &'static str {
        match self {
            Value::Str(_) => "string",
            Value::Int(_) => "integer",
            Value::Bool(_) => "bool",
            Value::List(_) => "string list",
        }
    }
}

/// One `key = value` pair with the line it was declared on (the stamp).
#[derive(Debug, Clone)]
struct Field {
    key: String,
    val: Value,
    line: u32,
}

/// One `[[section]]` entry.
#[derive(Debug, Clone)]
struct Entry {
    section: &'static str,
    line: u32,
    fields: Vec<Field>,
}

impl Entry {
    fn get(&self, key: &str) -> Option<&Value> {
        self.fields.iter().find(|f| f.key == key).map(|f| &f.val)
    }
    fn line_of(&self, key: &str) -> u32 {
        self.fields.iter().find(|f| f.key == key).map(|f| f.line).unwrap_or(self.line)
    }
    fn name(&self) -> &str {
        match self.get("name") {
            Some(Value::Str(s)) => s,
            _ => panic!("internal: entry without a string name"),
        }
    }
    fn str_field(&self, key: &str) -> Option<&str> {
        match self.get(key) {
            Some(Value::Str(s)) => Some(s),
            _ => None,
        }
    }
    fn int_field(&self, key: &str) -> Option<i64> {
        match self.get(key) {
            Some(Value::Int(v)) => Some(*v),
            _ => None,
        }
    }
    fn list_field(&self, key: &str) -> Option<&[String]> {
        match self.get(key) {
            Some(Value::List(v)) => Some(v),
            _ => None,
        }
    }
    fn bool_field(&self, key: &str) -> Option<bool> {
        match self.get(key) {
            Some(Value::Bool(v)) => Some(*v),
            _ => None,
        }
    }
}

/// The schema of one section: (key, type, required). Unknown keys are
/// rejected LOUDLY — the strictness that keeps the format self-documenting.
fn schema_for(section: &str) -> &'static [(&'static str, &'static str, bool)] {
    match section {
        "opcode" => &[
            ("name", "string", true),
            ("code", "integer", true),
            ("form", "string list", false),
            ("tier", "string", false),
            ("reserved", "bool", false),
            ("disasm", "string", false),
            ("wire_min_ver", "integer", false),
            ("stack_pop", "string list", false),
            ("stack_push", "string list", false),
            ("aot_strategy", "string", false),
            ("zig_handler", "string", false),
            ("doc", "string", false),
        ],
        "primitive" => &[
            ("name", "string", true),
            ("id", "integer", true),
            ("zig_kind", "string", true),
            ("zig_solver", "string", true),
            ("wgsl_solver", "string", true),
            ("bin_strategy", "string", true),
            ("token", "string", true),
            ("analytic", "bool", false),
            ("doc", "string", false),
        ],
        "drawq_row" => &[
            ("name", "string", true),
            ("bytes", "integer", true),
            ("align", "integer", true),
            ("wire_ver", "integer", true),
            ("doc", "string", false),
        ],
        "drawq_kind" => &[
            ("name", "string", true),
            ("id", "integer", true),
            ("prim", "string", true),
            ("doc", "string", false),
        ],
        "sat_table" => &[
            ("name", "string", true),
            ("elem", "string", true),
            ("bytes", "integer", true),
            ("doc", "string", false),
        ],
        "epilogue" => &[
            ("name", "string", true),
            ("default_on", "bool", true),
            ("order", "string", true),
            ("doc", "string", false),
        ],
        "fast_math" => &[
            ("name", "string", true),
            ("steps", "integer", true),
            ("max_rel_err_ppb", "integer", true),
            ("doc", "string", false),
        ],
        "meshlet_row" => &[
            ("name", "string", true),
            ("bytes", "integer", true),
            ("align", "integer", true),
            ("fields", "string list", true),
            ("doc", "string", false),
        ],
        "octahedral" => &[
            ("name", "string", true),
            ("bytes", "integer", true),
            ("max_deg_x1000", "integer", true),
            ("doc", "string", false),
        ],
        "ir_type" => &[
            ("name", "string", true),
            ("lila", "string", true),
            ("storage", "string", true),
            ("doc", "string", false),
        ],
        "style_node" => &[
            ("name", "string", true),
            ("dsl_field", "string", true),
            ("kernel", "bool", false),
            ("kinds", "string list", false),
            ("max_bands", "integer", false),
            ("min_levels", "integer", false),
            ("max_levels", "integer", false),
            ("probe_marker", "string", false),
            ("probe_ok", "string list", false),
            ("probe_refused", "string list", false),
            ("doc", "string", false),
        ],
        "math_ext" => &[
            ("name", "string", true),
            ("sub", "integer", true),
            ("arity", "integer", true),
            ("doc", "string", false),
        ],
        "dd_math" => &[
            ("name", "string", true),
            ("sub", "integer", true),
            ("arity", "integer", true),
            ("doc", "string", false),
        ],
        "q32_math" => &[
            ("name", "string", true),
            ("sub", "integer", true),
            ("arity", "integer", true),
            ("doc", "string", false),
        ],
        "conv_math" => &[
            ("name", "string", true),
            ("sub", "integer", true),
            ("arity", "integer", true),
            ("doc", "string", false),
        ],
        "host_intrinsic" => &[
            ("name", "string", true),
            // the EXACT @typeName pin of lila_c.zig's export (param names
            // dropped by the language; callconv(.c) IS part of the type)
            ("zig", "string", true),
            // the export's home module ("lila_c" | "lila_aot_bridge"; the
            // aot bridge owns the guarded-install surface)
            ("module", "string", false),
            // declared in hosting/include/lila.h (the documented surface)
            ("public", "bool", true),
            // P/Invoked in hosting/unity/LilaBridge.cs
            ("cs", "bool", false),
            ("group", "string", false),
            ("doc", "string", false),
        ],
        "wire_version" => &[
            ("name", "string", true),
            ("version", "integer", true),
            ("legacy_min", "integer", true),
            ("legacy_max", "integer", true),
            ("doc", "string", false),
        ],
        _ => &[],
    }
}

const SECTIONS: &[&str] = &["opcode", "math_ext", "dd_math", "q32_math", "conv_math", "primitive", "drawq_row", "drawq_kind", "sat_table", "epilogue", "fast_math", "meshlet_row", "octahedral", "ir_type", "style_node", "host_intrinsic", "wire_version"];

// ---------------------------------------------------------------------------
// the strict, line-aware TOML-subset parser
// ---------------------------------------------------------------------------

struct ParseErr {
    line: u32,
    msg: String,
}

fn parse_spec(src: &str) -> Result<Vec<Entry>, ParseErr> {
    let mut entries: Vec<Entry> = Vec::new();
    let mut lines = src.lines().enumerate();
    while let Some((idx, raw)) = lines.next() {
        let line = (idx + 1) as u32;
        let text = strip_comment(raw).trim().to_string();
        if text.is_empty() {
            continue;
        }
        // [[section]]
        if text.starts_with("[[") {
            if !text.ends_with("]]") {
                return Err(ParseErr { line, msg: format!("malformed table header '{}' (expected [[section]])", text) });
            }
            let section = &text[2..text.len() - 2];
            let known = match SECTIONS.iter().find(|s| **s == section) {
                Some(s) => *s,
                None => {
                    return Err(ParseErr {
                        line,
                        msg: format!(
                            "unknown section [[{}]] (the set: {})",
                            section,
                            SECTIONS.iter().map(|s| format!("[[{}]]", s)).collect::<Vec<_>>().join(" ")
                        ),
                    })
                }
            };
            entries.push(Entry { section: known, line, fields: Vec::new() });
            continue;
        }
        // key = value
        let eq = match text.find('=') {
            Some(p) => p,
            None => {
                return Err(ParseErr {
                    line,
                    msg: format!("expected 'key = value' or '[[section]]', found '{}'", truncate(&text, 48)),
                })
            }
        };
        let key = text[..eq].trim().to_string();
        let mut val_text = text[eq + 1..].trim().to_string();
        if key.is_empty() || !key.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_') || key.starts_with(|c: char| c.is_ascii_digit()) {
            return Err(ParseErr { line, msg: format!("malformed key '{}' (lowercase snake_case)", key) });
        }
        if entries.is_empty() {
            return Err(ParseErr { line, msg: format!("key '{}' before any [[section]] header", key) });
        }
        // multi-line lists: accumulate until the closing bracket
        if val_text.starts_with('[') && !val_text.ends_with(']') {
            loop {
                let (_, next_raw) = match lines.next() {
                    Some(x) => x,
                    None => return Err(ParseErr { line, msg: format!("unterminated list for key '{}'", key) }),
                };
                let t = strip_comment(next_raw).trim().to_string();
                if !t.is_empty() {
                    val_text.push(' ');
                    val_text.push_str(&t);
                }
                if val_text.ends_with(']') {
                    break;
                }
                if val_text.len() > 64 * 1024 {
                    return Err(ParseErr { line, msg: format!("list for key '{}' exceeds 64 KiB — something is wrong", key) });
                }
            }
        }
        let val = parse_value(&val_text, line, &key)?;
        entries.last_mut().unwrap().fields.push(Field { key, val, line });
    }
    Ok(entries)
}

/// `#` starts a comment — but never inside a quoted string.
fn strip_comment(raw: &str) -> &str {
    let mut in_str = false;
    for (i, c) in raw.char_indices() {
        match c {
            '"' => in_str = !in_str,
            '#' if !in_str => return &raw[..i],
            _ => {}
        }
    }
    raw
}

fn parse_value(text: &str, line: u32, key: &str) -> Result<Value, ParseErr> {
    let t = text.trim();
    if t.starts_with('"') {
        if !t.ends_with('"') || t.len() < 2 {
            return Err(ParseErr { line, msg: format!("malformed string for key '{}': {}", key, truncate(t, 48)) });
        }
        return Ok(Value::Str(t[1..t.len() - 1].to_string()));
    }
    if t == "true" {
        return Ok(Value::Bool(true));
    }
    if t == "false" {
        return Ok(Value::Bool(false));
    }
    if t.starts_with('[') {
        if !t.ends_with(']') {
            return Err(ParseErr { line, msg: format!("malformed list for key '{}': {}", key, truncate(t, 48)) });
        }
        let inner = t[1..t.len() - 1].trim();
        let mut items = Vec::new();
        if !inner.is_empty() {
            for part in inner.split(',') {
                let p = part.trim();
                if p.is_empty() {
                    continue; // trailing comma (multi-line lists are idiomatic)
                }
                if !p.starts_with('"') || !p.ends_with('"') || p.len() < 2 {
                    return Err(ParseErr { line, msg: format!("list items must be quoted strings for key '{}': {}", key, truncate(p, 48)) });
                }
                items.push(p[1..p.len() - 1].to_string());
            }
        }
        return Ok(Value::List(items));
    }
    // integer: decimal or 0x hex
    let parsed = if let Some(hex) = t.strip_prefix("0x").or_else(|| t.strip_prefix("0X")) {
        i64::from_str_radix(hex, 16).ok()
    } else if !t.is_empty() && t.chars().all(|c| c.is_ascii_digit() || c == '-') {
        t.parse::<i64>().ok()
    } else {
        None
    };
    match parsed {
        Some(v) => Ok(Value::Int(v)),
        None => Err(ParseErr {
            line,
            msg: format!(
                "unsupported value for key '{}': {} (the format is strict: string | integer (0x.. or decimal) | bool | [\"...\", ...] — floats are not part of the spec vocabulary)",
                key,
                truncate(t, 48)
            ),
        }),
    }
}

fn truncate(s: &str, n: usize) -> String {
    if s.len() <= n {
        s.to_string()
    } else {
        format!("{}...", &s[..n])
    }
}

// ---------------------------------------------------------------------------
// validation (loud, with spec line numbers)
// ---------------------------------------------------------------------------

fn validate(entries: &[Entry]) -> Result<(), String> {
    for e in entries {
        let schema = schema_for(e.section);
        let known: Vec<&str> = schema.iter().map(|(k, _, _)| *k).collect();
        // required keys + type conformance + duplicates
        for (key, want_type, required) in schema {
            let found = e.fields.iter().filter(|f| f.key == *key).count();
            if *required && found == 0 {
                return Err(format!("spec/render_spec.toml:{}: [[{}]] '{}' is missing required key '{}'", e.line, e.section, e.name(), key));
            }
            if found > 1 {
                return Err(format!("spec/render_spec.toml:{}: duplicate key '{}' in [[{}]] '{}'", e.line, key, e.section, e.name()));
            }
            if let Some(f) = e.fields.iter().find(|f| f.key == *key) {
                let got = f.val.type_name();
                if got != *want_type {
                    return Err(format!(
                        "spec/render_spec.toml:{}: key '{}' of [[{}]] '{}' wants {}, got {}",
                        f.line, key, e.section, e.name(), want_type, got
                    ));
                }
            }
        }
        // unknown keys
        for f in &e.fields {
            if !known.contains(&f.key.as_str()) {
                return Err(format!(
                    "spec/render_spec.toml:{}: unknown key '{}' in [[{}]] '{}' (known keys: {})",
                    f.line, f.key, e.section, e.name(),
                    known.join(", ")
                ));
            }
        }
        // name shape
        match e.get("name") {
            Some(Value::Str(n)) => {
                if e.section == "opcode" && !n.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_') {
                    return Err(format!("spec/render_spec.toml:{}: opcode name '{}' must be UPPER_SNAKE", e.line, n));
                }
                if e.section != "opcode" && !n.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_') {
                    return Err(format!("spec/render_spec.toml:{}: [[{}]] name '{}' must be lower_snake", e.line, e.section, n));
                }
            }
            _ => return Err(format!("spec/render_spec.toml:{}: [[{}]] entry has no string 'name'", e.line, e.section)),
        }
        // per-section semantics
        match e.section {
            "opcode" => {
                let code = e.int_field("code").unwrap();
                // Logical opcode namespace: 0x00..=0xFD are single-byte
                // wire ops; 0xFE is the escape prefix and 0xFF is FUSE0.
                // Extended ops live at 0xFE00..=0xFEFF (wire: 0xFE + sub).
                let single = (0..=0xFD).contains(&code);
                let extended = (0xFE00..=0xFEFF).contains(&code);
                if !single && !extended {
                    return Err(format!("spec/render_spec.toml:{}: opcode '{}' code {} is not a legal wire opcode (0x00..=0xFD single-byte, 0xFE00..=0xFEFF extended; 0xFE is the escape prefix, 0xFF is FUSE0)", e.line, e.name(), code));
                }
                if let Some(t) = e.str_field("tier") {
                    if !TIERS.contains(&t) {
                        return Err(format!(
                            "spec/render_spec.toml:{}: opcode '{}' tier '{}' not in the set ({}",
                            e.line, e.name(), t, TIERS.join(" | ")
                        ));
                    }
                }
                if let Some(f) = e.list_field("form") {
                    if f.len() != 3 {
                        return Err(format!(
                            "spec/render_spec.toml:{}: opcode '{}' form must be exactly 3 kinds (a, b, c) — got {}",
                            e.line, e.name(), f.len()
                        ));
                    }
                    for k in f {
                        if !FORM_KINDS.contains(&k.as_str()) {
                            return Err(format!(
                                "spec/render_spec.toml:{}: opcode '{}' form kind '{}' not in the set ({})",
                                e.line, e.name(), k, FORM_KINDS.join(" | ")
                            ));
                        }
                    }
                }
                if let Some(d) = e.str_field("disasm") {
                    if !d.chars().all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_' || c == '?') {
                        return Err(format!(
                            "spec/render_spec.toml:{}: opcode '{}' disasm '{}' must be UPPER_SNAKE",
                            e.line, e.name(), d
                        ));
                    }
                }
                if e.bool_field("reserved").unwrap_or(false) && e.str_field("tier") != Some("bridge") {
                    return Err(format!(
                        "spec/render_spec.toml:{}: reserved opcode '{}' must carry tier = \"bridge\" (a reserved slot is never inlined anywhere)",
                        e.line, e.name()
                    ));
                }
            }
            "math_ext" => {
                let sub = e.int_field("sub").unwrap();
                if !(0..=255).contains(&sub) {
                    return Err(format!("spec/render_spec.toml:{}: math_ext '{}' sub {} outside 0..=255", e.line, e.name(), sub));
                }
                let arity = e.int_field("arity").unwrap();
                if !(1..=3).contains(&arity) {
                    return Err(format!("spec/render_spec.toml:{}: math_ext '{}' arity {} outside 1..=3", e.line, e.name(), arity));
                }
            }
            "dd_math" => {
                let sub = e.int_field("sub").unwrap();
                if !(49..=255).contains(&sub) {
                    return Err(format!("spec/render_spec.toml:{}: dd_math '{}' sub {} outside 49..=255", e.line, e.name(), sub));
                }
                let arity = e.int_field("arity").unwrap();
                if !(1..=3).contains(&arity) {
                    return Err(format!("spec/render_spec.toml:{}: dd_math '{}' arity {} outside 1..=3", e.line, e.name(), arity));
                }
            }
            "q32_math" => {
                let sub = e.int_field("sub").unwrap();
                if !(64..=255).contains(&sub) {
                    return Err(format!("spec/render_spec.toml:{}: q32_math '{}' sub {} outside 64..=255", e.line, e.name(), sub));
                }
                let arity = e.int_field("arity").unwrap();
                if !(1..=3).contains(&arity) {
                    return Err(format!("spec/render_spec.toml:{}: q32_math '{}' arity {} outside 1..=3", e.line, e.name(), arity));
                }
            }
            "conv_math" => {
                let sub = e.int_field("sub").unwrap();
                if !(75..=255).contains(&sub) {
                    return Err(format!("spec/render_spec.toml:{}: conv_math '{}' sub {} outside 75..=255", e.line, e.name(), sub));
                }
                let arity = e.int_field("arity").unwrap();
                if !(1..=3).contains(&arity) {
                    return Err(format!("spec/render_spec.toml:{}: conv_math '{}' arity {} outside 1..=3", e.line, e.name(), arity));
                }
            }
            "primitive" => {
                let id = e.int_field("id").unwrap();
                if !(0..=255).contains(&id) {
                    return Err(format!("spec/render_spec.toml:{}: primitive '{}' id {} outside 0..=255", e.line, e.name(), id));
                }
                let bin = e.str_field("bin_strategy").unwrap();
                // v95: "screen_rect" is the text cell's own strategy — a glyph
                // cell bins by its SCREEN rectangle (no world bound exists);
                // the mesh arm's "box_hull" stays the world-space default.
                if !["exact_conic", "sphere_exact", "capsule_union", "box_hull", "screen_rect"].contains(&bin) {
                    return Err(format!(
                        "spec/render_spec.toml:{}: primitive '{}' bin_strategy '{}' not in the set (exact_conic | sphere_exact | capsule_union | box_hull | screen_rect)",
                        e.line, e.name(), bin
                    ));
                }
                let token = e.str_field("token").unwrap();
                if !["ignored", "half_length_q8"].contains(&token) {
                    return Err(format!("spec/render_spec.toml:{}: primitive '{}' token '{}' not in the set (ignored | half_length_q8)", e.line, e.name(), token));
                }
            }
            "drawq_row" => {
                let bytes = e.int_field("bytes").unwrap();
                let align = e.int_field("align").unwrap();
                let wire_ver = e.int_field("wire_ver").unwrap();
                if !(1..=1024).contains(&bytes) {
                    return Err(format!("spec/render_spec.toml:{}: drawq_row '{}' bytes {} outside 1..=1024", e.line, e.name(), bytes));
                }
                if align <= 0 || (align & (align - 1)) != 0 {
                    return Err(format!("spec/render_spec.toml:{}: drawq_row '{}' align {} must be a power of two", e.line, e.name(), align));
                }
                if bytes % align != 0 {
                    return Err(format!("spec/render_spec.toml:{}: drawq_row '{}' bytes {} is not a multiple of align {}", e.line, e.name(), bytes, align));
                }
                if !(1..=255).contains(&wire_ver) {
                    return Err(format!("spec/render_spec.toml:{}: drawq_row '{}' wire_ver {} outside 1..=255", e.line, e.name(), wire_ver));
                }
            }
            "sat_table" => {
                let bytes = e.int_field("bytes").unwrap();
                if bytes != 4 {
                    return Err(format!("spec/render_spec.toml:{}: sat_table '{}' bytes {} — a SAT cell is one 32-bit float", e.line, e.name(), bytes));
                }
                if e.str_field("elem").unwrap() != "f32" {
                    return Err(format!("spec/render_spec.toml:{}: sat_table '{}' elem must be \"f32\"", e.line, e.name()));
                }
            }
            "epilogue" => {
                if e.str_field("order").unwrap() != "exposure,tonemap,grade,dither,transfer" {
                    return Err(format!("spec/render_spec.toml:{}: epilogue '{}' order must be exposure,tonemap,grade,dither,transfer (the HDRP order)", e.line, e.name()));
                }
            }
            "fast_math" => {
                let steps = e.int_field("steps").unwrap();
                if !(1..=16).contains(&steps) {
                    return Err(format!("spec/render_spec.toml:{}: fast_math '{}' steps {} outside 1..=16", e.line, e.name(), steps));
                }
                let b = e.int_field("max_rel_err_ppb").unwrap();
                if b <= 0 {
                    return Err(format!("spec/render_spec.toml:{}: fast_math '{}' max_rel_err_ppb must be > 0 (a bound the gate can fail on)", e.line, e.name()));
                }
            }
            "meshlet_row" => {
                let bytes = e.int_field("bytes").unwrap();
                if bytes != 10 {
                    return Err(format!("spec/render_spec.toml:{}: meshlet_row '{}' bytes {} — a meshlet is EXACTLY 10 bytes", e.line, e.name(), bytes));
                }
                if e.list_field("fields").map(|f| f.len()).unwrap_or(0) < 4 {
                    return Err(format!("spec/render_spec.toml:{}: meshlet_row '{}' needs its field list (the 10-byte layout)", e.line, e.name()));
                }
            }
            "octahedral" => {
                let bytes = e.int_field("bytes").unwrap();
                if bytes != 2 {
                    return Err(format!("spec/render_spec.toml:{}: octahedral '{}' bytes {} — an octahedral normal is 2 bytes", e.line, e.name(), bytes));
                }
                let d = e.int_field("max_deg_x1000").unwrap();
                if !(1..=1000).contains(&d) {
                    return Err(format!("spec/render_spec.toml:{}: octahedral '{}' max_deg_x1000 {} outside 1..=1000", e.line, e.name(), d));
                }
            }
            "ir_type" => {
                let ident_ok = |s: &str| {
                    !s.is_empty()
                        && s.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '_')
                };
                if !ident_ok(e.name()) {
                    return Err(format!("spec/render_spec.toml:{}: ir_type '{}' name must be [a-z0-9_]+", e.line, e.name()));
                }
                let lila = e.str_field("lila").unwrap();
                if !ident_ok(lila) {
                    return Err(format!("spec/render_spec.toml:{}: ir_type '{}' lila '{}' must be [a-z0-9_]+", e.line, e.name(), lila));
                }
                let st = e.str_field("storage").unwrap();
                if !["f32", "fixed", "u16", "f32x4"].contains(&st) {
                    return Err(format!("spec/render_spec.toml:{}: ir_type '{}' storage '{}' not in the set (f32 | fixed | u16 | f32x4)", e.line, e.name(), st));
                }
            }
            "drawq_kind" => {
                let id = e.int_field("id").unwrap();
                if !(0..=254).contains(&id) {
                    return Err(format!("spec/render_spec.toml:{}: drawq_kind '{}' id {} outside 0..=254", e.line, e.name(), id));
                }
                let prim = e.str_field("prim").unwrap();
                if !entries.iter().any(|p| p.section == "primitive" && p.name() == prim) {
                    return Err(format!("spec/render_spec.toml:{}: drawq_kind '{}' prim '{}' is not a [[primitive]]", e.line, e.name(), prim));
                }
            }
            "style_node" => {
                if let (Some(lo), Some(hi)) = (e.int_field("min_levels"), e.int_field("max_levels")) {
                    if lo >= hi {
                        return Err(format!("spec/render_spec.toml:{}: style_node '{}' min_levels {} must be < max_levels {}", e.line, e.name(), lo, hi));
                    }
                }
                if let Some(b) = e.int_field("max_bands") {
                    if !(1..=64).contains(&b) {
                        return Err(format!("spec/render_spec.toml:{}: style_node '{}' max_bands {} outside 1..=64", e.line, e.name(), b));
                    }
                }
            }
            "host_intrinsic" => {
                let n = e.name();
                if !n.starts_with("lila_") {
                    return Err(format!("spec/render_spec.toml:{}: host_intrinsic '{}' must start with 'lila_' (the C ABI namespace)", e.line, n));
                }
                let module = e.str_field("module").unwrap_or("lila_c");
                if !HOST_MODULES.contains(&module) {
                    return Err(format!(
                        "spec/render_spec.toml:{}: host_intrinsic '{}' module '{}' not in the set ({})",
                        e.line, n, module, HOST_MODULES.join(" | ")
                    ));
                }
                let zig = e.str_field("zig").unwrap();
                if !zig.starts_with("fn (") {
                    return Err(format!(
                        "spec/render_spec.toml:{}: host_intrinsic '{}' zig must be the @typeName pin form 'fn (<params>) callconv(.c) <ret>' — got '{}'",
                        e.line, n, zig
                    ));
                }
                if !zig.contains("callconv(.c)") {
                    return Err(format!(
                        "spec/render_spec.toml:{}: host_intrinsic '{}' zig pin '{}' has no callconv(.c) — every host ABI export speaks the C convention",
                        e.line, n, zig
                    ));
                }
                // balanced parens (the pin is one flat type string)
                let mut depth: i32 = 0;
                for c in zig.chars() {
                    if c == '(' { depth += 1; }
                    if c == ')' { depth -= 1; }
                    if depth < 0 { break; }
                }
                if depth != 0 {
                    return Err(format!(
                        "spec/render_spec.toml:{}: host_intrinsic '{}' zig pin '{}' has unbalanced parens",
                        e.line, n, zig
                    ));
                }
            }
            _ => {}
        }
    }
    // uniqueness across each section
    for section in SECTIONS {
        let names: Vec<(&str, u32)> = entries
            .iter()
            .filter(|e| e.section == *section)
            .map(|e| (e.name(), e.line))
            .collect();
        for (i, (n, line)) in names.iter().enumerate() {
            if names[..i].iter().any(|(p, _)| p == n) {
                return Err(format!("spec/render_spec.toml:{}: duplicate [[{}]] name '{}'", line, section, n));
            }
        }
    }
    // dsl_field uniqueness across style nodes
    let fields: Vec<(&str, u32)> = entries
        .iter()
        .filter(|e| e.section == "style_node")
        .map(|e| (e.str_field("dsl_field").unwrap(), e.line))
        .collect();
    for (i, (f, line)) in fields.iter().enumerate() {
        if fields[..i].iter().any(|(p, _)| p == f) {
            return Err(format!("spec/render_spec.toml:{}: duplicate style_node dsl_field '{}'", line, f));
        }
    }
    // effective disasm mnemonics (disasm ?? name) must be unique — two ops
    // sharing a mnemonic would make disassembly ambiguous
    let mns: Vec<(String, u32)> = entries
        .iter()
        .filter(|e| e.section == "opcode")
        .map(|e| (
            e.str_field("disasm").unwrap_or(e.name()).to_string(),
            e.line,
        ))
        .collect();
    for (i, (m, line)) in mns.iter().enumerate() {
        if mns[..i].iter().any(|(p, _)| p == m) {
            return Err(format!(
                "spec/render_spec.toml:{}: opcode disasm mnemonic '{}' collides with an earlier entry — disassembly would be ambiguous",
                line, m
            ));
        }
    }
    // E10.3c: exactly one latest wire version entry, bounds sane
    let wvs: Vec<&Entry> = entries.iter().filter(|e| e.section == "wire_version").collect();
    if wvs.len() != 1 {
        return Err(format!("spec/render_spec.toml: [[wire_version]] must appear exactly once (found {})", wvs.len()));
    }
    let wv = wvs[0];
    let wver = wv.int_field("version").unwrap();
    let wmin = wv.int_field("legacy_min").unwrap();
    let wmax = wv.int_field("legacy_max").unwrap();
    if wver < 1 || wver > 65535 || wmin < 1 || wmax < wmin || wmax >= wver {
        return Err(format!("spec/render_spec.toml:{}: wire_version bounds invalid (version={}, legacy={}..={})", wv.line, wver, wmin, wmax));
    }
    // unique drawq_kind ids (the row's kind byte) — the ABI demands it
    let mut seen_dk: Vec<(i64, &str, u32)> = Vec::new();
    for e in entries.iter().filter(|e| e.section == "drawq_kind") {
        let id = e.int_field("id").unwrap();
        if let Some((_, prev, line)) = seen_dk.iter().find(|(i, _, _)| *i == id) {
            return Err(format!(
                "spec/render_spec.toml:{}: drawq_kind '{}' id {} already claimed by '{}' (line {}) — wire bytes must be unique",
                e.line, e.name(), id, prev, line
            ));
        }
        seen_dk.push((id, e.name(), e.line));
    }

    // unique ir_type names — one spelling per front-end type
    let mut seen_ir: Vec<(&str, u32)> = Vec::new();
    for e in entries.iter().filter(|e| e.section == "ir_type") {
        if let Some((_, line)) = seen_ir.iter().find(|(n, _)| *n == e.name()) {
            return Err(format!(
                "spec/render_spec.toml:{}: ir_type '{}' already declared (line {}) — IR spellings must be unique",
                e.line, e.name(), line
            ));
        }
        seen_ir.push((e.name(), e.line));
    }

    // unique primitive ids (wire bytes) — the ABI demands it
    let ids: Vec<(i64, u32, &str)> = entries
        .iter()
        .filter(|e| e.section == "primitive")
        .map(|e| (e.int_field("id").unwrap(), e.line, e.name()))
        .collect();
    for (i, (id, line, n)) in ids.iter().enumerate() {
        if let Some((_, prev_line, prev_name)) = ids[..i].iter().find(|(p, _, _)| p == id) {
            return Err(format!(
                "spec/render_spec.toml:{}: primitive '{}' id {} already claimed by '{}' (line {}) — wire bytes must be unique",
                line, n, id, prev_name, prev_line
            ));
        }
    }
    // unique opcode codes
    let codes: Vec<(i64, u32, &str)> = entries
        .iter()
        .filter(|e| e.section == "opcode")
        .map(|e| (e.int_field("code").unwrap(), e.line, e.name()))
        .collect();
    for (i, (c, line, n)) in codes.iter().enumerate() {
        if let Some((_, prev_line, prev_name)) = codes[..i].iter().find(|(p, _, _)| p == c) {
            return Err(format!(
                "spec/render_spec.toml:{}: opcode '{}' code 0x{:04X} already claimed by '{}' (line {})",
                line, n, c, prev_name, prev_line
            ));
        }
    }
// unique math_ext sub-opcode ids (the 0xFE11 `a` field vocabulary)
    let subs: Vec<(i64, u32, &str)> = entries
        .iter()
        .filter(|e| e.section == "math_ext")
        .map(|e| (e.int_field("sub").unwrap(), e.line, e.name()))
        .collect();
    for (i, (sub, line, n)) in subs.iter().enumerate() {
        if let Some((_, prev_line, prev_name)) = subs[..i].iter().find(|(p, _, _)| p == sub) {
            return Err(format!(
                "spec/render_spec.toml:{}: math_ext '{}' sub {} already claimed by '{}' (line {})",
                line, n, sub, prev_name, prev_line
            ));
        }
    }
    // F3: dd_math sub ids are unique among themselves and disjoint from math_ext.
    let dd_subs: Vec<(i64, u32, &str)> = entries
        .iter()
        .filter(|e| e.section == "dd_math")
        .map(|e| (e.int_field("sub").unwrap(), e.line, e.name()))
        .collect();
    for (i, (sub, line, n)) in dd_subs.iter().enumerate() {
        if let Some((_, prev_line, prev_name)) = dd_subs[..i].iter().find(|(p, _, _)| p == sub) {
            return Err(format!(
                "spec/render_spec.toml:{}: dd_math '{}' sub {} already claimed by '{}' (line {})",
                line, n, sub, prev_name, prev_line
            ));
        }
        if let Some((_, prev_line, prev_name)) = subs.iter().find(|(p, _, _)| p == sub) {
            return Err(format!(
                "spec/render_spec.toml:{}: dd_math '{}' sub {} collides with math_ext '{}' (line {})",
                line, n, sub, prev_name, prev_line
            ));
        }
    }
    // F5b: q32_math ids are unique and disjoint from math_ext + dd_math.
    let q32_subs: Vec<(i64, u32, &str)> = entries
        .iter()
        .filter(|e| e.section == "q32_math")
        .map(|e| (e.int_field("sub").unwrap(), e.line, e.name()))
        .collect();
    for (i, (sub, line, n)) in q32_subs.iter().enumerate() {
        if let Some((_, prev_line, prev_name)) = q32_subs[..i].iter().find(|(p, _, _)| p == sub) {
            return Err(format!(
                "spec/render_spec.toml:{}: q32_math '{}' sub {} already claimed by '{}' (line {})",
                line, n, sub, prev_name, prev_line
            ));
        }
        if let Some((_, prev_line, prev_name)) = subs.iter().chain(dd_subs.iter()).find(|(p, _, _)| p == sub) {
            return Err(format!(
                "spec/render_spec.toml:{}: q32_math '{}' sub {} collides with '{}' (line {})",
                line, n, sub, prev_name, prev_line
            ));
        }
    }
    // F5c: conv_math ids are unique and disjoint from math_ext + dd_math + q32_math.
    let conv_subs: Vec<(i64, u32, &str)> = entries
        .iter()
        .filter(|e| e.section == "conv_math")
        .map(|e| (e.int_field("sub").unwrap(), e.line, e.name()))
        .collect();
    for (i, (sub, line, n)) in conv_subs.iter().enumerate() {
        if let Some((_, prev_line, prev_name)) = conv_subs[..i].iter().find(|(p, _, _)| p == sub) {
            return Err(format!(
                "spec/render_spec.toml:{}: conv_math '{}' sub {} already claimed by '{}' (line {})",
                line, n, sub, prev_name, prev_line
            ));
        }
        if let Some((_, prev_line, prev_name)) = subs.iter().chain(dd_subs.iter()).chain(q32_subs.iter()).find(|(p, _, _)| p == sub) {
            return Err(format!(
                "spec/render_spec.toml:{}: conv_math '{}' sub {} collides with '{}' (line {})",
                line, n, sub, prev_name, prev_line
            ));
        }
    }
    Ok(())
}


// ---------------------------------------------------------------------------
// the canonical form + SPEC_HASH (the drift alarm between every layer)
// ---------------------------------------------------------------------------

fn fnv1a64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        h ^= b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

/// Canonical form: entries in declaration order, fields in parsed order,
/// comments and whitespace excluded — a cosmetic spec edit (a comment, a
/// re-indent) leaves SPEC_HASH untouched, so generated files stay
/// byte-identical except where a LINE STAMP legitimately moved.
fn canonical(entries: &[Entry]) -> String {
    let mut s = String::new();
    for e in entries {
        let _ = writeln!(s, "[[{}]] {}", e.section, e.name());
        for f in &e.fields {
            if f.key == "name" {
                continue;
            }
            match &f.val {
                Value::Str(v) => {
                    let _ = writeln!(s, "{} = \"{}\"", f.key, v);
                }
                Value::Int(v) => {
                    let _ = writeln!(s, "{} = {}", f.key, v);
                }
                Value::Bool(v) => {
                    let _ = writeln!(s, "{} = {}", f.key, v);
                }
                Value::List(vs) => {
                    let _ = writeln!(s, "{} = [{}]", f.key, vs.iter().map(|v| format!("\"{}\"", v)).collect::<Vec<_>>().join(", "));
                }
            }
        }
    }
    s
}

/// HOST_ABI_HASH — FNV-1a over the canonical form of ONLY the
/// [[host_intrinsic]] entries. Cross-pinned three ways: the Rust registry
/// constant, the Zig registry constant, and render_gate.sh step 0's grep.
fn host_abi_hash(entries: &[Entry]) -> u64 {
    let owned: Vec<Entry> = entries
        .iter()
        .filter(|e| e.section == "host_intrinsic")
        .cloned()
        .collect();
    fnv1a64(canonical(&owned).as_bytes())
}

/// escape a string for a Zig string literal
fn zig_str_lit(s: &str) -> String {
    let mut o = String::new();
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            _ => o.push(c),
        }
    }
    o
}

// ---------------------------------------------------------------------------
// emitters (deterministic; every arm stamped with its spec line)
// ---------------------------------------------------------------------------

fn camel(name: &str) -> String {
    let mut out = String::new();
    let mut up = true;
    for c in name.chars() {
        if c == '_' {
            up = true;
        } else if up {
            out.extend(c.to_uppercase());
            up = false;
        } else {
            out.push(c);
        }
    }
    out
}

struct Banner {
    hash: u64,
    artifacts: &'static [(&'static str, &'static str)],
}

fn banner(b: &Banner) -> String {
    let mut o = String::new();
    o.push_str("// ===========================================================================\n");
    o.push_str("// AUTO-GENERATED from spec/render_spec.toml — DO NOT EDIT\n");
    o.push_str("// ===========================================================================\n");
    o.push_str("// The Table-Driven Synthesis Pipeline (compiler/build.rs) stamped this\n");
    o.push_str("// file from the feature manifest. Edit spec/render_spec.toml and rebuild\n");
    o.push_str("// (`cargo build`); never this file. Deterministic: the same spec bytes\n");
    o.push_str("// synthesize byte-identical output (scripts/render_gate.sh step 0).\n");
    o.push_str("//\n");
    o.push_str("// Every arm carries its spec line number (`// [spec/render_spec.toml:N]`)\n");
    o.push_str("// — a compile error here points at the spec entry in seconds (R2).\n");
    o.push_str("//\n");
    let _ = writeln!(o, "// The pipeline's {} artifacts (R1 — all committed, no OUT_DIR):", b.artifacts.len());
    for (path, what) in b.artifacts {
        let _ = writeln!(o, "//   {:44} {}", path, what);
    }
    o.push_str("//\n");
    let _ = writeln!(o, "// SPEC_HASH {:#018x} — FNV-1a over the spec's canonical form; the SAME", b.hash);
    o.push_str("// constant is stamped into every artifact and cross-pinned by the gates.\n");
    o
}

const ARTIFACTS: &[(&str, &str)] = &[
    ("compiler/src/gen_spec_registry.rs", "the Rust registry (kinds/wire/limits)"),
    ("compiler/src/gen_opcodes.rs", "the VM opcode vocabulary (consts/sig/mnemonics)"),
    ("compiler/src/gen_spec_gates.rs", "the Rust differential gates"),
    ("runtime/src/gen_spec_registry.zig", "the Zig registry + Kind/OP cross-pins"),
    ("runtime/src/gen_gates.zig", "the Zig gate harness"),
    ("runtime/src/gen_host_abi.zig", "the host ABI registry + export pins"),
];

/// the manifest path as it appears in R2 line stamps
const SPEC_FILE_PATH: &str = "spec/render_spec.toml";

/// the export home modules a [[host_intrinsic]] row may name
const HOST_MODULES: &[&str] = &["lila_c", "lila_aot_bridge"];

/// The OpK vocabulary (codegen.rs's operand-kind enum — v81: generated
/// here, glob-re-exported through codegen so every existing `OpK`/
/// `sig`/`OP_*` path keeps compiling unchanged).
const OPKS: &[&str] = &["None", "U8", "U16", "S16", "S8", "PoolU16"];

/// `[[opcode]]` `form` elements (lowercase mirrors of the OpK variants).
const FORM_KINDS: &[&str] = &["none", "u8", "u16", "s16", "s8", "pool_u16"];

/// `[[opcode]]` `tier` vocabulary: the AOT posture.
const TIERS: &[&str] = &["all", "c", "llvm", "bridge"];

/// The effective mnemonic of an opcode entry (the `disasm` key, else the
/// name) — the disasm table's value.
fn effective_mnemonic(e: &Entry) -> &str {
    e.str_field("disasm").unwrap_or(e.name())
}

/// The effective form of an opcode entry (the `form` key, else the
/// all-None default) — sig()'s operand triple. Borrowed from the entry
/// (the default is a leaked &'static — one per unique value, bounded by
/// the spec's own shape validation).
fn effective_form(e: &Entry) -> Vec<&str> {
    match e.list_field("form") {
        Some(v) => v.iter().map(|s| s.as_str()).collect(),
        None => vec!["none", "none", "none"],
    }
}

/// `OpK::None`-style variant name for a lowercase form kind.
fn opk_variant(kind: &str) -> String {
    kind.split('_')
        .map(|p| {
            let mut c = p.chars();
            match c.next() {
                Some(f) => f.to_ascii_uppercase().to_string() + c.as_str(),
                None => String::new(),
            }
        })
        .collect::<Vec<_>>()
        .join("")
}

// ---------------------------------------------------------------------------
// gen_opcodes.rs — THE VM OPCODE VOCABULARY (v81: the full 224-op table).
// codegen.rs glob-re-exports this (`pub use crate::gen_opcodes::*;`) so
// every existing `codegen::OP_*` / `codegen::sig` / `codegen::OpK` path
// keeps compiling unchanged — the constants moved from handwritten to
// generated without moving at all, namespace-wise.
// ---------------------------------------------------------------------------
fn emit_opcodes_rs(entries: &[Entry], hash: u64) -> String {
    let opcodes: Vec<&Entry> = entries.iter().filter(|e| e.section == "opcode").collect();
    let mut o = String::new();
    o.push_str(&banner(&Banner { hash, artifacts: ARTIFACTS }));
    o.push('\n');
    o.push_str("// THE WIRE VOCABULARY: the OP_* constants, the operand forms (sig)\n");
    o.push_str("// and the disasm mnemonics — one row per [[opcode]] block in the\n");
    o.push_str("// manifest. codegen.rs glob-re-exports this module, so the constants\n");
    let _ = writeln!(o, "// are `codegen::OP_*` exactly as before ({} of them — v81).", opcodes.len());
    o.push_str("//\n");
    o.push_str("// Adding an opcode: ONE [[opcode]] block in spec/render_spec.toml + the\n");
    o.push_str("// arms (the math body — the codegen emit arm, the vm.zig interpreter\n");
    o.push_str("// arm, the backend arms the tier names). This file, the registries and\n");
    o.push_str("// the gates stamp out automatically on `cargo build`.\n\n");
    o.push_str("#![allow(dead_code)] // routing tables are read by the gates, not the compiler core\n\n");

    // ---- the constants ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// The OP_* constants — the wire bytes (was: codegen.rs's 223-line block)\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    o.push_str("/// 0xFE wire byte is the two-byte escape prefix (OP_EXT + u8 sub-op);\n");
    o.push_str("/// extended logical bytes live at OP_EXT_BASE | sub (0xFE00..=0xFEFF).\n");
    o.push_str("pub const OP_EXT: u16 = 0xFE;\n");
    o.push_str("pub const OP_EXT_BASE: u16 = 0xFE00;\n\n");
    for oc in &opcodes {
        let code = oc.int_field("code").unwrap();
        let cs = if code <= 0xFF { format!("{:#04X}", code) } else { format!("{:#06X}", code) };
        let _ = writeln!(o, "pub const OP_{}: u16 = {}; // [spec/render_spec.toml:{}]", oc.name(), cs, oc.line);
    }
    o.push('\n');
    // F2: the 0xFE11 MATH_EXT sub-opcode ids (`a` field), spec-owned.
    let math_exts: Vec<&Entry> = entries.iter().filter(|e| e.section == "math_ext").collect();
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// MATH_EXT sub-opcode ids (the `a` field of 0xFE11) — from [[math_ext]]\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    let mut max_sub: i64 = 0;
    for me in &math_exts {
        let sub = me.int_field("sub").unwrap();
        if sub > max_sub { max_sub = sub; }
        let _ = writeln!(o, "pub const MATH_{}: i32 = {}; // [spec/render_spec.toml:{}]", me.name().to_ascii_uppercase(), sub, me.line);
    }
    let _ = writeln!(o, "pub const MATH_EXT_MAX_SUB: i32 = {};\n", max_sub);

    // F3: dd_math sub-opcode ids (the SAME 0xFE11 `a` field, ids 49..).
    let dd_maths: Vec<&Entry> = entries.iter().filter(|e| e.section == "dd_math").collect();
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// DD_MATH sub-opcode ids (the `a` field of 0xFE11) — from [[dd_math]]\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    let mut dd_max_sub: i64 = 48;
    for dm in &dd_maths {
        let sub = dm.int_field("sub").unwrap();
        if sub > dd_max_sub { dd_max_sub = sub; }
        let _ = writeln!(o, "pub const {}: i32 = {}; // [spec/render_spec.toml:{}]", dm.name().to_ascii_uppercase(), sub, dm.line);
    }
    let _ = writeln!(o, "pub const DD_MAX_SUB: i32 = {};\n", dd_max_sub);

    // F5b: q32_math sub-opcode ids (the SAME 0xFE11 `a` field, ids 64..).
    let q32_maths: Vec<&Entry> = entries.iter().filter(|e| e.section == "q32_math").collect();
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// Q32_MATH sub-opcode ids (the `a` field of 0xFE11) — from [[q32_math]]\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    let mut q32_max_sub: i64 = 63;
    for qm in &q32_maths {
        let sub = qm.int_field("sub").unwrap();
        if sub > q32_max_sub { q32_max_sub = sub; }
        let _ = writeln!(o, "pub const {}: i32 = {}; // [spec/render_spec.toml:{}]", qm.name().to_ascii_uppercase(), sub, qm.line);
    }
    let _ = writeln!(o, "pub const Q32_MAX_SUB: i32 = {};\n", q32_max_sub);

    // F5c: conv_math sub-opcode ids (the SAME 0xFE11 `a` field, ids 75..).
    let conv_maths: Vec<&Entry> = entries.iter().filter(|e| e.section == "conv_math").collect();
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// CONV_MATH sub-opcode ids (the `a` field of 0xFE11) — from [[conv_math]]\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    let mut conv_max_sub: i64 = 74;
    for cm in &conv_maths {
        let sub = cm.int_field("sub").unwrap();
        if sub > conv_max_sub { conv_max_sub = sub; }
        let _ = writeln!(o, "pub const {}: i32 = {}; // [spec/render_spec.toml:{}]", cm.name().to_ascii_uppercase(), sub, cm.line);
    }
    let _ = writeln!(o, "pub const CONV_MAX_SUB: i32 = {};\n", conv_max_sub);

    // ---- OpK ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// The operand kinds (was: codegen.rs's OpK) — the wire's immediate shapes\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    o.push_str("#[derive(Debug, Clone, Copy, PartialEq, Eq)]\n");
    o.push_str("pub enum OpK {");
    for k in OPKS {
        let _ = writeln!(o, "    {},", k);
    }
    o.push_str("}\n\n");
    o.push_str("/// OpK's lowercase name — the spec's `form` vocabulary (the gates compare\n");
    o.push_str("/// sig() output against the manifest through this mirror).\n");
    o.push_str("pub const fn opk_name(k: OpK) -> &'static str {\n");
    o.push_str("    match k {\n");
    for (k, fk) in OPKS.iter().zip(FORM_KINDS.iter()) {
        let _ = writeln!(o, "        OpK::{} => \"{}\",", k, fk);
    }
    o.push_str("    }\n");
    o.push_str("}\n\n");

    // ---- sig() ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// sig() — the operand triple per opcode (was: codegen.rs's match). The\n");
    o.push_str("// semantics are IDENTICAL: one arm per spec entry, the same (a,b,c)\n");
    o.push_str("// kinds, the same all-None default for unknown bytes.\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    o.push_str("pub fn sig(op: u16) -> (OpK, OpK, OpK) {\n");
    o.push_str("    match op {\n");
    for oc in &opcodes {
        let form = effective_form(oc);
        let (a, b, c) = (
            opk_variant(form[0]),
            opk_variant(form[1]),
            opk_variant(form[2]),
        );
        let _ = writeln!(
            o,
            "        OP_{} => (OpK::{}, OpK::{}, OpK::{}), // [spec/render_spec.toml:{}]",
            oc.name(), a, b, c, oc.line
        );
    }
    o.push_str("        _ => (OpK::None, OpK::None, OpK::None), // unknown byte: no operands\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");

    // ---- opname() ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// opname() — the disasm mnemonic (was: disasm.rs's 150-line closure).\n");
    o.push_str("// The six legacy short forms ride the spec's `disasm` key; every other\n");
    o.push_str("// mnemonic is the const name; unknown bytes stay \"???\".\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    o.push_str("pub fn opname(op: u16) -> &'static str {\n");
    o.push_str("    match op {\n");
    for oc in &opcodes {
        let _ = writeln!(
            o,
            "        OP_{} => \"{}\", // [spec/render_spec.toml:{}]",
            oc.name(), effective_mnemonic(oc), oc.line
        );
    }
    o.push_str("        _ => \"???\",\n");
    o.push_str("    }\n");
    o.push_str("}\n");
    o
}

fn emit_rust_registry(entries: &[Entry], hash: u64) -> String {
    let prims: Vec<&Entry> = entries.iter().filter(|e| e.section == "primitive").collect();
    let styles: Vec<&Entry> = entries.iter().filter(|e| e.section == "style_node").collect();
    let opcodes: Vec<&Entry> = entries.iter().filter(|e| e.section == "opcode").collect();

    let mut o = String::new();
    o.push_str(&banner(&Banner { hash, artifacts: ARTIFACTS }));
    o.push('\n');

    // ---- SPEC_HASH ----
    let _ = writeln!(o, "/// FNV-1a over the spec's canonical form (comments/layout excluded).");
    let _ = writeln!(o, "/// Cross-pinned: gen_spec_gates.rs reads the Zig registry's copy off disk");
    let _ = writeln!(o, "/// and compares; render_gate.sh step 0 greps both files. Drift anywhere");
    let _ = writeln!(o, "/// fails a gate, never a rendered pixel.");
    let _ = writeln!(o, "pub const SPEC_HASH: u64 = {:#x};", hash);
    let _ = writeln!(o, "pub const SPEC_HASH_HEX: &str = \"{:016x}\";", hash);
    let _ = writeln!(o, "pub const SPEC_FILE: &str = \"spec/render_spec.toml\";");
    let _ = writeln!(o, "pub const PRIM_COUNT: usize = {};", prims.len());
    let _ = writeln!(o, "pub const STYLE_NODE_COUNT: usize = {};", styles.len());
    let _ = writeln!(o, "pub const OPCODE_COUNT: usize = {};", opcodes.len());
    let host: Vec<&Entry> = entries.iter().filter(|e| e.section == "host_intrinsic").collect();
    let host_hash = host_abi_hash(entries);
    let _ = writeln!(o, "pub const HOST_ABI_COUNT: usize = {};", host.len());
    let _ = writeln!(o, "pub const HOST_ABI_HASH: u64 = {:#x};", host_hash);
    let _ = writeln!(o, "pub const HOST_ABI_HASH_HEX: &str = \"{:016x}\";", host_hash);
    if let Some(w) = entries.iter().find(|e| e.section == "wire_version") {
        let _ = writeln!(o, "// [spec/render_spec.toml:{}] wire_version latest", w.line);
        let _ = writeln!(o, "pub const WIRE_VERSION_LATEST: u16 = {};", w.int_field("version").unwrap());
        let _ = writeln!(o, "pub const WIRE_VERSION_LEGACY_MIN: u16 = {};", w.int_field("legacy_min").unwrap());
        let _ = writeln!(o, "pub const WIRE_VERSION_LEGACY_MAX: u16 = {};", w.int_field("legacy_max").unwrap());
    }
    o.push('\n');

    // ---- the host ABI name table (the Rust mirror of gen_host_abi.zig's
    // registry; the gate cross-pins the two) ----
    o.push_str("/// Every [[host_intrinsic]] name, spec order. gen_spec_gates.rs pins the\n");
    o.push_str("/// COMMITTED Zig registry against this list — one side can never rot.\n");
    o.push_str("pub const HOST_INTRINSIC_NAMES: &[&str] = &[\n");
    for e in &host {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] {}", e.line, e.name());
        let _ = writeln!(o, "    {:?},", e.name());
    }
    o.push_str("];");
    o.push('\n');

    // ---- PrimKind ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// [[primitive]] — the render primitive vocabulary (the ONLY definition:\n");
    o.push_str("// opt::render re-exports this enum; the checker, codegen, the libyte\n");
    o.push_str("// trailer and the emitter all flow through it)\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    o.push_str("/// The prim vocabulary — one enum, spec (declaration) order. Adding a\n");
    o.push_str("/// primitive: one [[primitive]] block in spec/render_spec.toml + the\n");
    o.push_str("/// handwritten solver in mosaic.zig the block points at. The generator\n");
    o.push_str("/// wires the wire byte, the routing table and the gates (R3).\n");
    o.push_str("#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]\n");
    o.push_str("pub enum PrimKind {\n");
    for p in &prims {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] primitive {} (wire {})", p.line, p.name(), p.int_field("id").unwrap());
        if let Some(doc) = p.str_field("doc") {
            let _ = writeln!(o, "    /// {}", doc);
        }
        let _ = writeln!(o, "    {},", camel(p.name()));
    }
    o.push_str("}\n\n");

    o.push_str("impl PrimKind {\n");
    let _ = writeln!(o, "    /// every declared primitive, in spec order ({} of them)", prims.len());
    let _ = writeln!(o, "    pub const ALL: [PrimKind; {}] = [", prims.len());
    for p in &prims {
        let _ = writeln!(o, "        PrimKind::{}, // [spec/render_spec.toml:{}]", camel(p.name()), p.line);
    }
    let _ = writeln!(o, "    ];\n");

    o.push_str("    /// the ABI-8 wire byte (lila.h's kind codes). MUST equal the\n");
    o.push_str("    /// discriminant of mosaic.zig's Kind member `zig_kind` — pinned at\n");
    o.push_str("    /// comptime by runtime/src/gen_spec_registry.zig and at runtime by\n");
    o.push_str("    /// runtime/src/gen_gates.zig (the drift alarm).\n");
    o.push_str("    pub const fn wire_byte(self) -> u8 {\n");
    o.push_str("        match self {\n");
    for p in &prims {
        let _ = writeln!(o, "            // [spec/render_spec.toml:{}] {}", p.line, p.name());
        let _ = writeln!(o, "            PrimKind::{} => {},", camel(p.name()), p.int_field("id").unwrap());
    }
    o.push_str("        }\n");
    o.push_str("    }\n\n");

    o.push_str("    /// the DSL keyword (`prim <name> <slot> (cap);`) — also the\n");
    o.push_str("    /// canonical manifest key and the parser's vocabulary.\n");
    o.push_str("    pub const fn name(self) -> &'static str {\n");
    o.push_str("        match self {\n");
    for p in &prims {
        let _ = writeln!(o, "            // [spec/render_spec.toml:{}] id {}", p.line_of("name"), p.int_field("id").unwrap());
        let _ = writeln!(o, "            PrimKind::{} => \"{}\",", camel(p.name()), p.name());
    }
    o.push_str("        }\n");
    o.push_str("    }\n\n");

    o.push_str("    /// parse the DSL keyword (the parser's prim arm)\n");
    o.push_str("    pub fn from_name(s: &str) -> Option<PrimKind> {\n");
    o.push_str("        match s {\n");
    for p in &prims {
        let _ = writeln!(o, "            // [spec/render_spec.toml:{}]", p.line_of("name"));
        let _ = writeln!(o, "            \"{}\" => Some(PrimKind::{}),", p.name(), camel(p.name()));
    }
    o.push_str("            _ => None,\n");
    o.push_str("        }\n");
    o.push_str("    }\n\n");

    for (key, doc) in [
        ("zig_kind", "the mosaic.zig Kind member (the solver dispatch target)"),
        ("zig_solver", "the handwritten Zig solver this primitive routes to (R4: the math lives there)"),
        ("wgsl_solver", "the WGSL kernel name (the GPU mirror's routing contract)"),
        ("bin_strategy", "the emitter's binning law (render_emit.rs routing)"),
    ] {
        let _ = writeln!(o, "    /// {}", doc);
        let _ = writeln!(o, "    pub const fn {}(self) -> &'static str {{", key);
        o.push_str("        match self {\n");
        for p in &prims {
            let _ = writeln!(o, "            // [spec/render_spec.toml:{}]", p.line_of(key));
            let _ = writeln!(o, "            PrimKind::{} => \"{}\",", camel(p.name()), p.str_field(key).unwrap());
        }
        o.push_str("        }\n");
        let _ = writeln!(o, "    }}\n");
    }

    o.push_str("    /// true when the primitive has an analytic solver (a mesh does not)\n");
    o.push_str("    pub const fn analytic(self) -> bool {\n");
    o.push_str("        match self {\n");
    for p in &prims {
        let _ = writeln!(o, "            // [spec/render_spec.toml:{}]", p.line);
        let _ = writeln!(o, "            PrimKind::{} => {},", camel(p.name()), p.bool_field("analytic").unwrap_or(true));
    }
    o.push_str("        }\n");
    o.push_str("    }\n\n");

    o.push_str("    /// the drawq row's u16 token payload semantics (the 24 B ABI's\n");
    o.push_str("    /// per-kind contract — lila_mosaic.zig's buildFromDrawq decodes it)\n");
    o.push_str("    pub const fn token_semantics(self) -> TokenSemantics {\n");
    o.push_str("        match self {\n");
    for p in &prims {
        let _ = writeln!(o, "            // [spec/render_spec.toml:{}]", p.line_of("token"));
        let sem = match p.str_field("token").unwrap() {
            "half_length_q8" => "HalfLengthQ8",
            _ => "Ignored",
        };
        let _ = writeln!(o, "            PrimKind::{} => TokenSemantics::{},", camel(p.name()), sem);
    }
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");

    o.push_str("/// the drawq token payload semantics (spec/render_spec.toml's `token`)\n");
    o.push_str("#[derive(Debug, Clone, Copy, PartialEq, Eq)]\n");
    o.push_str("pub enum TokenSemantics {\n");
    let mut seen_sem: Vec<&str> = Vec::new();
    for p in &prims {
        let sem = p.str_field("token").unwrap();
        if !seen_sem.contains(&sem) {
            seen_sem.push(sem);
            let variant = if sem == "half_length_q8" { "HalfLengthQ8" } else { "Ignored" };
            let _ = writeln!(o, "    /// `{}` — first used by [spec/render_spec.toml:{}] {}", sem, p.line, p.name());
            let _ = writeln!(o, "    {},", variant);
        }
    }
    o.push_str("}\n\n");

    o.push_str("/// the emitter's binning law (generated as an enum so a typo'd strategy\n");
    o.push_str("/// is a TYPE error, not a silent string mismatch)\n");
    o.push_str("#[derive(Debug, Clone, Copy, PartialEq, Eq)]\n");
    o.push_str("pub enum BinStrategy {\n");
    let mut seen_bin: Vec<&str> = Vec::new();
    for p in &prims {
        let bin = p.str_field("bin_strategy").unwrap();
        if !seen_bin.contains(&bin) {
            seen_bin.push(bin);
            let variant = camel(bin);
            let _ = writeln!(o, "    /// `{}` — [spec/render_spec.toml:{}:{}] {}", bin, p.line, p.line_of("bin_strategy"), p.name());
            let _ = writeln!(o, "    {},", variant);
        }
    }
    o.push_str("}\n\n");

    // ---- the drawq row ABI + the six-kind vocabulary ----
    let rows: Vec<&Entry> = entries.iter().filter(|e| e.section == "drawq_row").collect();
    let dks: Vec<&Entry> = entries.iter().filter(|e| e.section == "drawq_kind").collect();
    let row = *rows.first().expect("the spec declares a [[drawq_row]]");
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// [[drawq_row]] — the analytic draw row ABI (the 64 B aligned row)\n");
    o.push_str("// ---------------------------------------------------------------------------\n");
    let _ = writeln!(o, "/// the drawq row's packed size in bytes (spec line {})", row.line);
    let _ = writeln!(o, "pub const DRAWQ_ROW_BYTES: usize = {};", row.int_field("bytes").unwrap());
    let _ = writeln!(o, "/// the row's alignment (every row starts on this boundary)");
    let _ = writeln!(o, "pub const DRAWQ_ROW_ALIGN: usize = {};", row.int_field("align").unwrap());
    let _ = writeln!(o, "/// the .libyte version that carries this row shape (older versions keep 24 B)");
    let _ = writeln!(o, "pub const DRAWQ_ROW_WIRE_VER: u8 = {};", row.int_field("wire_ver").unwrap());
    o.push('\n');
    o.push_str("/// One row kind: the row's kind byte and the primitive it routes to.\n");
    o.push_str("#[derive(Debug, Clone, Copy, PartialEq, Eq)]\npub struct DrawqKindSpec {\n    pub name: &'static str,\n    pub id: u8,\n    pub prim: &'static str,\n    pub spec_line: u32,\n}\n\n");
    let _ = writeln!(o, "/// every declared row kind, in spec order ({} kinds)", dks.len());
    let _ = writeln!(o, "pub const DRAWQ_KINDS: [DrawqKindSpec; {}] = [", dks.len());
    for d in &dks {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] drawq_kind {}", d.line, d.name());
        let _ = writeln!(o, "    DrawqKindSpec {{ name: \"{}\", id: {}, prim: \"{}\", spec_line: {} }},", d.name(), d.int_field("id").unwrap(), d.str_field("prim").unwrap(), d.line);
    }
    o.push_str("];\n\n");
    o.push_str("/// the row kind byte for a DSL name (the parser's kind argument)\npub fn drawq_kind_id(name: &str) -> Option<u8> {\n    DRAWQ_KINDS.iter().find(|k| k.name == name).map(|k| k.id)\n}\n\n");
    o.push_str("/// the primitive name a row kind routes to (the checker's inference)\npub fn drawq_kind_prim(id: u8) -> Option<&'static str> {\n    DRAWQ_KINDS.iter().find(|k| k.id == id).map(|k| k.prim)\n}\n\n");

    // ---- the front-end IR type spellings (SectorF32 and friends) ----
    let irts: Vec<&Entry> = entries.iter().filter(|e| e.section == "ir_type").collect();
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// [[ir_type]] — the front-end IR type spellings (the host number\n");
    o.push_str("// vocabulary's names; .lila fixed stays Q24.8)\n");
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("/// One IR type spelling: the generated name, the exact .lila spelling and\n");
    o.push_str("/// the scalar storage width behind it.\n");
    o.push_str("#[derive(Debug, Clone, Copy, PartialEq, Eq)]\npub struct IrTypeSpec {\n    pub name: &'static str,\n    pub lila: &'static str,\n    pub storage: &'static str,\n    pub spec_line: u32,\n}\n\n");
    let _ = writeln!(o, "/// every declared IR type spelling, in spec order ({} types)", irts.len());
    let _ = writeln!(o, "pub const IR_TYPES: [IrTypeSpec; {}] = [", irts.len());
    for t in &irts {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] ir_type {}", t.line, t.name());
        let _ = writeln!(
            o,
            "    IrTypeSpec {{ name: \"{}\", lila: \"{}\", storage: \"{}\", spec_line: {} }},",
            t.name(),
            t.str_field("lila").unwrap(),
            t.str_field("storage").unwrap(),
            t.line
        );
    }
    o.push_str("];\n\n");
    if let Some(t) = irts.iter().find(|t| t.name() == "sector_f32") {
        let _ = writeln!(o, "/// the front-end's f32 position spelling ([spec/render_spec.toml:{}])", t.line);
        let _ = writeln!(o, "pub const SECTOR_F32_SPELLING: &str = \"{}\";", t.str_field("lila").unwrap());
        let _ = writeln!(o, "/// the scalar width behind that spelling");
        let _ = writeln!(o, "pub const SECTOR_F32_STORAGE: &str = \"{}\";", t.str_field("storage").unwrap());
        o.push('\n');
    }


    // ---- the structural rows: the 10 B meshlet + the 2 B octahedral normal ----
    if let Some(m) = entries.iter().find(|e| e.section == "meshlet_row") {
        let fs = m.list_field("fields").unwrap_or_default();
        let mut list = String::new();
        for (i, f) in fs.iter().enumerate() {
            if i > 0 { list.push_str(", "); }
            list.push('"'); list.push_str(f); list.push('"');
        }
        let _ = writeln!(o, "/// [spec/render_spec.toml:{}] meshlet_row {} — EXACTLY {} bytes", m.line, m.name(), m.int_field("bytes").unwrap());
        let _ = writeln!(o, "pub const MESHLET_ROW_BYTES: usize = {};", m.int_field("bytes").unwrap());
        let _ = writeln!(o, "pub const MESHLET_ROW_ALIGN: usize = {};", m.int_field("align").unwrap());
        let _ = writeln!(o, "pub const MESHLET_ROW_FIELDS: [&str; {}] = [{}];", fs.len(), list);
        o.push('\n');
    }
    if let Some(x) = entries.iter().find(|e| e.section == "octahedral") {
        let _ = writeln!(o, "/// [spec/render_spec.toml:{}] octahedral {} — the 2 B normal codec", x.line, x.name());
        let _ = writeln!(o, "pub const OCTAHEDRAL_NORMAL_BYTES: usize = {};", x.int_field("bytes").unwrap());
        let _ = writeln!(o, "pub const OCTAHEDRAL_MAX_MICRODEG: u64 = {};", x.int_field("max_deg_x1000").unwrap() as u64 * 1000);
        o.push('\n');
    }


    // ---- the SAT table + the fast-math bounds (slice 4) ----
    if let Some(t) = entries.iter().find(|e| e.section == "sat_table") {
        let _ = writeln!(o, "/// [spec/render_spec.toml:{}] sat_table {} — one summed-area cell", t.line, t.name());
        let _ = writeln!(o, "pub const SAT_CELL_BYTES: usize = {};", t.int_field("bytes").unwrap());
        let _ = writeln!(o, "pub const SAT_CELL_ELEM: &str = \"{}\";", t.str_field("elem").unwrap());
        o.push('\n');
    }
    let fms: Vec<&Entry> = entries.iter().filter(|e| e.section == "fast_math").collect();
    o.push_str("/// one [[fast_math]] row: the variant, its fixed step count and the\n/// measured-error bound the gate fails above (parts per billion)\n");
    o.push_str("#[derive(Debug, Clone, Copy, PartialEq, Eq)]\npub struct FastMathSpec {\n    pub name: &'static str,\n    pub steps: u32,\n    pub max_rel_err_ppb: u64,\n    pub spec_line: u32,\n}\n\n");
    let _ = writeln!(o, "pub const FAST_MATH: [FastMathSpec; {}] = [", fms.len());
    for f in &fms {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] fast_math {}", f.line, f.name());
        let _ = writeln!(o, "    FastMathSpec {{ name: \"{}\", steps: {}, max_rel_err_ppb: {}, spec_line: {} }},",
            f.name(), f.int_field("steps").unwrap(), f.int_field("max_rel_err_ppb").unwrap(), f.line);
    }
    o.push_str("];\n\n");
    o.push_str("/// the bound for a named fast-math variant (None: not declared)\npub fn fast_math_bound_ppb(name: &str) -> Option<u64> {\n    FAST_MATH.iter().find(|f| f.name == name).map(|f| f.max_rel_err_ppb)\n}\n\n");
    if let Some(ep) = entries.iter().find(|e| e.section == "epilogue") {
        let _ = writeln!(o, "/// [spec/render_spec.toml:{}] epilogue {} — {}", ep.line, ep.name(), ep.str_field("order").unwrap());
        let _ = writeln!(o, "pub const EPILOGUE_ORDER: &str = \"{}\";", ep.str_field("order").unwrap());
        let _ = writeln!(o, "pub const EPILOGUE_DEFAULT_ON: bool = {};", if ep.bool_field("default_on").unwrap() { "true" } else { "false" });
        o.push('\n');
    }
    // ---- style nodes ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// [[style_node]] — the style block vocabulary + THE limits\n");
    o.push_str("// (parser.rs reads these consts; the gates probe the real parser at the\n");
    o.push_str("// declared boundaries — moving a limit is a one-line spec edit)\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    for s in &styles {
        if let Some(bands) = s.int_field("max_bands") {
            let _ = writeln!(o, "/// [spec/render_spec.toml:{}] style_node {} — the cel band ceiling", s.line_of("max_bands"), s.name());
            let _ = writeln!(o, "pub const MAX_CEL_BANDS: usize = {};", bands);
        }
        if let Some(lo) = s.int_field("min_levels") {
            let _ = writeln!(o, "/// [spec/render_spec.toml:{}] style_node {} — the posterize floor", s.line_of("min_levels"), s.name());
            let _ = writeln!(o, "pub const QUANT_MIN_LEVELS: u32 = {};", lo);
        }
        if let Some(hi) = s.int_field("max_levels") {
            let _ = writeln!(o, "/// [spec/render_spec.toml:{}] style_node {} — the posterize ceiling", s.line_of("max_levels"), s.name());
            let _ = writeln!(o, "pub const QUANT_MAX_LEVELS: u32 = {};", hi);
        }
    }
    o.push('\n');
    o.push_str("/// One style node's contract (routing-grade; the kernel math is R4 and\n");
    o.push_str("/// lives in render_emit.rs)\n");
    o.push_str("pub struct StyleNodeSpec {\n");
    o.push_str("    pub name: &'static str,\n");
    o.push_str("    pub dsl_field: &'static str,\n");
    o.push_str("    /// participates in the fused style kernel (flat alone is kernelless — RG4)\n");
    o.push_str("    pub kernel: bool,\n");
    o.push_str("    /// the spec line this node was declared on (R2)\n");
    o.push_str("    pub spec_line: u32,\n");
    o.push_str("}\n\n");
    let _ = writeln!(o, "/// the style node set, in spec order ({} nodes)", styles.len());
    o.push_str("pub const STYLE_NODES: &[StyleNodeSpec] = &[\n");
    for s in &styles {
        let kernel = s.bool_field("kernel").unwrap_or(false);
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] style_node {}", s.line, s.name());
        if let Some(doc) = s.str_field("doc") {
            let _ = writeln!(o, "    // {}", doc);
        }
        let _ = writeln!(o, "    StyleNodeSpec {{ name: \"{}\", dsl_field: \"{}\", kernel: {}, spec_line: {} }},", s.name(), s.str_field("dsl_field").unwrap(), kernel, s.line);
    }
    o.push_str("];\n\n");
    o.push_str("/// look up a style node by its DSL field name (the parser's arm)\n");
    o.push_str("pub fn style_node(dsl_field: &str) -> Option<&'static StyleNodeSpec> {\n");
    o.push_str("    STYLE_NODES.iter().find(|n| n.dsl_field == dsl_field)\n");
    o.push_str("}\n\n");

    // ---- opcodes ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// [[opcode]] — THE VM OPCODE TABLE (v81: the full wire vocabulary;\n");
    o.push_str("// the constants live in gen_opcodes.rs, glob-re-exported as codegen::OP_*)\n");
    o.push_str("// ---------------------------------------------------------------------------\n\n");
    o.push_str("/// One opcode's contract (routing-grade; the semantics are R4 and live in\n");
    o.push_str("/// the interpreter + both AOT backends)\n");
    o.push_str("pub struct OpcodeSpec {\n");
    o.push_str("    pub name: &'static str,\n");
    o.push_str("    /// codegen.rs's OP_* constant (gen_opcodes.rs — glob-re-exported);\n");
    o.push_str("    /// gen_spec_gates cross-pins every entry\n");
    o.push_str("    pub code: u16,\n");
    o.push_str("    /// the AOT posture: \"all\" | \"c\" | \"llvm\" | \"bridge\" (both backends\n");
    o.push_str("    /// fall back to the bridge snippet for bridge-tier ops)\n");
    o.push_str("    pub tier: &'static str,\n");
    o.push_str("    /// the disasm mnemonic (the six legacy short forms differ from the name)\n");
    o.push_str("    pub disasm: &'static str,\n");
    o.push_str("    /// sig()'s operand kinds (a, b, c) — the wire's immediate shape\n");
    o.push_str("    pub form: &'static [&'static str],\n");
    o.push_str("    /// a reserved slot (never emitted, no Zig const — 0x7E SIGNAL)\n");
    o.push_str("    pub reserved: bool,\n");
    o.push_str("    /// the minimum .libyte wire version a runtime must speak\n");
    o.push_str("    pub wire_min_ver: u32,\n");
    o.push_str("    pub stack_pop: &'static [&'static str],\n");
    o.push_str("    pub stack_push: &'static [&'static str],\n");
    o.push_str("    pub aot_strategy: &'static str,\n");
    o.push_str("    pub zig_handler: &'static str,\n");
    o.push_str("    pub spec_line: u32,\n");
    o.push_str("}\n\n");
    let _ = writeln!(o, "/// the opcode set, in spec order ({} opcodes)", opcodes.len());
    o.push_str("pub const OPCODES: &[OpcodeSpec] = &[\n");
    for oc in &opcodes {
        let pops = match oc.list_field("stack_pop") {
            Some(v) => format!("&[{}]", v.iter().map(|x| format!("\"{}\"", x)).collect::<Vec<_>>().join(", ")),
            None => "&[]".to_string(),
        };
        let pushes = match oc.list_field("stack_push") {
            Some(v) => format!("&[{}]", v.iter().map(|x| format!("\"{}\"", x)).collect::<Vec<_>>().join(", ")),
            None => "&[]".to_string(),
        };
        let form = format!("&[{}]", effective_form(oc).iter().map(|x| format!("\"{}\"", x)).collect::<Vec<_>>().join(", "));
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] opcode {} (0x{:04X})", oc.line, oc.name(), oc.int_field("code").unwrap());
        let _ = writeln!(
            o,
            "    OpcodeSpec {{ name: \"{}\", code: {}, tier: \"{}\", disasm: \"{}\", form: {}, reserved: {}, wire_min_ver: {}, stack_pop: {}, stack_push: {}, aot_strategy: \"{}\", zig_handler: \"{}\", spec_line: {} }},",
            oc.name(),
            oc.int_field("code").unwrap(),
            oc.str_field("tier").unwrap_or("bridge"),
            effective_mnemonic(oc),
            form,
            oc.bool_field("reserved").unwrap_or(false),
            oc.int_field("wire_min_ver").unwrap_or(0),
            pops,
            pushes,
            oc.str_field("aot_strategy").unwrap_or(""),
            oc.str_field("zig_handler").unwrap_or(""),
            oc.line
        );
    }
    o.push_str("];\n\n");
    o.push_str("/// look up an opcode by its UPPER_SNAKE name\n");
    o.push_str("pub fn opcode(name: &str) -> Option<&'static OpcodeSpec> {\n");
    o.push_str("    OPCODES.iter().find(|o| o.name == name)\n");
    o.push_str("}\n");
    o
}

fn emit_zig_registry(entries: &[Entry], hash: u64) -> String {
    let prims: Vec<&Entry> = entries.iter().filter(|e| e.section == "primitive").collect();
    let styles: Vec<&Entry> = entries.iter().filter(|e| e.section == "style_node").collect();
    let opcodes: Vec<&Entry> = entries.iter().filter(|e| e.section == "opcode").collect();
    let mut o = String::new();

    o.push_str(&banner(&Banner { hash, artifacts: ARTIFACTS }));
    o.push('\n');
    o.push_str("const std = @import(\"std\");\n");
    o.push_str("const mosaic = @import(\"mosaic.zig\");\n");
    o.push_str("const drawq = @import(\"drawq_plane.zig\");\n");
    o.push_str("const core = @import(\"core.zig\"); // the interpreter-side OP_* constants (the cross-pin target)\n\n");

    let _ = writeln!(o, "/// FNV-1a over the spec's canonical form — the SAME constant as");
    let _ = writeln!(o, "/// compiler/src/gen_spec_registry.rs (gen_spec_gates.rs reads this file");
    let _ = writeln!(o, "/// off disk and compares; render_gate.sh step 0 greps both).");
    let _ = writeln!(o, "pub const SPEC_HASH: u64 = {:#x};", hash);
    let _ = writeln!(o, "pub const SPEC_HASH_HEX: []const u8 = \"{:016x}\";\n", hash);
    if let Some(w) = entries.iter().find(|e| e.section == "wire_version") {
        let _ = writeln!(o, "// [spec/render_spec.toml:{}] wire_version latest", w.line);
        let _ = writeln!(o, "pub const WIRE_VERSION_LATEST: u16 = {};", w.int_field("version").unwrap());
        let _ = writeln!(o, "pub const WIRE_VERSION_LEGACY_MIN: u16 = {};", w.int_field("legacy_min").unwrap());
        let _ = writeln!(o, "pub const WIRE_VERSION_LEGACY_MAX: u16 = {};", w.int_field("legacy_max").unwrap());
    }
    // F2: the 0xFE11 MATH_EXT sub-opcode vocabulary (spec-owned, cross-pinned
    // against core.zig's hand constants by scripts/test_fmathex.sh).
    {
        let me: Vec<&Entry> = entries.iter().filter(|e| e.section == "math_ext").collect();
        let mut max_sub: i64 = 0;
        for m in &me {
            let sub = m.int_field("sub").unwrap();
            if sub > max_sub { max_sub = sub; }
            let _ = writeln!(o, "pub const MATH_{}: i32 = {}; // [spec/render_spec.toml:{}]", m.name().to_ascii_uppercase(), sub, m.line);
        }
        let _ = writeln!(o, "pub const MATH_EXT_MAX_SUB: i32 = {};\n", max_sub);
        o.push_str("pub const MathExtSpec = struct { name: []const u8, sub: i32, arity: i32, spec_line: u32 };\n");
        o.push_str("pub const MATH_EXT_SUBS = [_]MathExtSpec{\n");
        for m in &me {
            let _ = writeln!(o, "    .{{ .name = \"{}\", .sub = {}, .arity = {}, .spec_line = {} }}, // [spec/render_spec.toml:{}]", m.name(), m.int_field("sub").unwrap(), m.int_field("arity").unwrap(), m.line, m.line);
        }
        o.push_str("};\n\n");
    }
    // F3: dd_math sub-opcode vocabulary (same 0xFE11 `a` field, ids 49..).
    {
        let dm: Vec<&Entry> = entries.iter().filter(|e| e.section == "dd_math").collect();
        let mut max_sub: i64 = 48;
        for m in &dm {
            let sub = m.int_field("sub").unwrap();
            if sub > max_sub { max_sub = sub; }
            let _ = writeln!(o, "pub const {}: i32 = {}; // [spec/render_spec.toml:{}]", m.name().to_ascii_uppercase(), sub, m.line);
        }
        let _ = writeln!(o, "pub const DD_MAX_SUB: i32 = {};\n", max_sub);
        o.push_str("pub const DDMathSpec = struct { name: []const u8, sub: i32, arity: i32, spec_line: u32 };\n");
        o.push_str("pub const DD_MATH_SUBS = [_]DDMathSpec{\n");
        for m in &dm {
            let _ = writeln!(o, "    .{{ .name = \"{}\", .sub = {}, .arity = {}, .spec_line = {} }}, // [spec/render_spec.toml:{}]", m.name(), m.int_field("sub").unwrap(), m.int_field("arity").unwrap(), m.line, m.line);
        }
        o.push_str("};\n\n");
    }
    // F5b: q32_math sub-opcode vocabulary (same 0xFE11 `a` field, ids 64..).
    {
        let qm: Vec<&Entry> = entries.iter().filter(|e| e.section == "q32_math").collect();
        let mut max_sub: i64 = 63;
        for m in &qm {
            let sub = m.int_field("sub").unwrap();
            if sub > max_sub { max_sub = sub; }
            let _ = writeln!(o, "pub const {}: i32 = {}; // [spec/render_spec.toml:{}]", m.name().to_ascii_uppercase(), sub, m.line);
        }
        let _ = writeln!(o, "pub const Q32_MAX_SUB: i32 = {};\n", max_sub);
        o.push_str("pub const Q32MathSpec = struct { name: []const u8, sub: i32, arity: i32, spec_line: u32 };\n");
        o.push_str("pub const Q32_MATH_SUBS = [_]Q32MathSpec{\n");
        for m in &qm {
            let _ = writeln!(o, "    .{{ .name = \"{}\", .sub = {}, .arity = {}, .spec_line = {} }}, // [spec/render_spec.toml:{}]", m.name(), m.int_field("sub").unwrap(), m.int_field("arity").unwrap(), m.line, m.line);
        }
        o.push_str("};\n\n");
    }
    // F5c: conv_math sub-opcode vocabulary (same 0xFE11 `a` field, ids 75..).
    {
        let cm: Vec<&Entry> = entries.iter().filter(|e| e.section == "conv_math").collect();
        let mut max_sub: i64 = 74;
        for m in &cm {
            let sub = m.int_field("sub").unwrap();
            if sub > max_sub { max_sub = sub; }
            let _ = writeln!(o, "pub const {}: i32 = {}; // [spec/render_spec.toml:{}]", m.name().to_ascii_uppercase(), sub, m.line);
        }
        let _ = writeln!(o, "pub const CONV_MAX_SUB: i32 = {};\n", max_sub);
        o.push_str("pub const ConvMathSpec = struct { name: []const u8, sub: i32, arity: i32, spec_line: u32 };\n");
        o.push_str("pub const CONV_MATH_SUBS = [_]ConvMathSpec{\n");
        for m in &cm {
            let _ = writeln!(o, "    .{{ .name = \"{}\", .sub = {}, .arity = {}, .spec_line = {} }}, // [spec/render_spec.toml:{}]", m.name(), m.int_field("sub").unwrap(), m.int_field("arity").unwrap(), m.line, m.line);
        }
        o.push_str("};\n\n");
    }

    o.push_str("pub const TokenSemantics = enum {\n");
    let mut seen_sem: Vec<&str> = Vec::new();
    for p in &prims {
        let sem = p.str_field("token").unwrap();
        if !seen_sem.contains(&sem) {
            seen_sem.push(sem);
            let _ = writeln!(o, "    // `{}` — first used by [spec/render_spec.toml:{}] {}", sem, p.line, p.name());
            let _ = writeln!(o, "    {},", sem);
        }
    }
    o.push_str("};\n\n");

    o.push_str("pub const BinStrategy = enum {\n");
    let mut seen_bin: Vec<&str> = Vec::new();
    for p in &prims {
        let bin = p.str_field("bin_strategy").unwrap();
        if !seen_bin.contains(&bin) {
            seen_bin.push(bin);
            let _ = writeln!(o, "    // `{}` — [spec/render_spec.toml:{}] {}", bin, p.line, p.name());
            let _ = writeln!(o, "    {},", bin);
        }
    }
    o.push_str("};\n\n");

    o.push_str("/// One primitive's registry row — routing only (R4: the math is\n");
    o.push_str("/// handwritten in mosaic.zig at `zig_solver`)\n");
    o.push_str("pub const PrimSpec = struct {\n");
    o.push_str("    name: []const u8,\n");
    o.push_str("    /// the ABI-8 wire byte — cross-pinned against mosaic.Kind below\n");
    o.push_str("    wire: u8,\n");
    o.push_str("    /// the mosaic.zig Kind member name (the cross-pin target)\n");
    o.push_str("    zig_kind: []const u8,\n");
    o.push_str("    zig_solver: []const u8,\n");
    o.push_str("    wgsl_solver: []const u8,\n");
    o.push_str("    bin: BinStrategy,\n");
    o.push_str("    token: TokenSemantics,\n");
    o.push_str("    /// false for a mesh archetype (the meshlet path, no analytic solve)\n");
    o.push_str("    analytic: bool,\n");
    o.push_str("    spec_line: u32,\n");
    o.push_str("};\n\n");
    let _ = writeln!(o, "/// the primitive vocabulary, in spec order ({} primitives)", prims.len());
    let _ = writeln!(o, "pub const prims = [{}]PrimSpec{{", prims.len());
    for p in &prims {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] primitive {} (wire {})", p.line, p.name(), p.int_field("id").unwrap());
        if let Some(doc) = p.str_field("doc") {
            let _ = writeln!(o, "    // {}", doc);
        }
        let _ = writeln!(
            o,
            "    .{{ .name = \"{}\", .wire = {}, .zig_kind = \"{}\", .zig_solver = \"{}\", .wgsl_solver = \"{}\", .bin = .{}, .token = .{}, .analytic = {}, .spec_line = {} }},",
            p.name(),
            p.int_field("id").unwrap(),
            p.str_field("zig_kind").unwrap(),
            p.str_field("zig_solver").unwrap(),
            p.str_field("wgsl_solver").unwrap(),
            p.str_field("bin_strategy").unwrap(),
            p.str_field("token").unwrap(),
            p.bool_field("analytic").unwrap_or(true),
            p.line
        );
    }
    o.push_str("};\n\n");

    // ---- the drawq row ABI + the six-kind vocabulary ----
    let rows: Vec<&Entry> = entries.iter().filter(|e| e.section == "drawq_row").collect();
    let dks: Vec<&Entry> = entries.iter().filter(|e| e.section == "drawq_kind").collect();
    let row = *rows.first().expect("the spec declares a [[drawq_row]]");
    let _ = writeln!(o, "/// the drawq row's packed size (spec/render_spec.toml:{})", row.line);
    let _ = writeln!(o, "pub const DRAWQ_ROW_BYTES: u32 = {};", row.int_field("bytes").unwrap());
    let _ = writeln!(o, "/// the row alignment: every row starts on this boundary");
    let _ = writeln!(o, "pub const DRAWQ_ROW_ALIGN: u32 = {};", row.int_field("align").unwrap());
    let _ = writeln!(o, "/// the .libyte version that carries the 64 B row (older carts keep 24 B)");
    let _ = writeln!(o, "pub const DRAWQ_ROW_WIRE_VER: u8 = {};", row.int_field("wire_ver").unwrap());
    o.push_str("pub const DrawqKindSpec = struct { name: []const u8, id: u8, prim: []const u8, spec_line: u32 };\n\n");
    let _ = writeln!(o, "/// the six row kinds, in spec order ({} kinds)", dks.len());
    let _ = writeln!(o, "pub const drawq_kinds = [{}]DrawqKindSpec{{", dks.len());
    for d in &dks {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] drawq_kind {}", d.line, d.name());
        let _ = writeln!(o, "    .{{ .name = \"{}\", .id = {}, .prim = \"{}\", .spec_line = {} }},", d.name(), d.int_field("id").unwrap(), d.str_field("prim").unwrap(), d.line);
    }
    o.push_str("};\n\n");
    o.push_str("/// look up a row kind's wire id by name\npub fn drawqKindId(n: []const u8) ?u8 {\n    for (drawq_kinds) |k| { if (std.mem.eql(u8, k.name, n)) return k.id; }\n    return null;\n}\n\n");
    o.push_str("/// the mosaic Kind a row kind routes to (null for mesh)\npub fn drawqKindPrim(id: u8) ?[]const u8 {\n    for (drawq_kinds) |k| { if (k.id == id) return k.prim; }\n    return null;\n}\n\n");

    // ---- the front-end IR type spellings (SectorF32 and friends) ----
    let irts: Vec<&Entry> = entries.iter().filter(|e| e.section == "ir_type").collect();
    o.push_str("/// one IR type spelling: generated name, the .lila spelling, the storage width\npub const IrTypeSpec = struct { name: []const u8, lila: []const u8, storage: []const u8, spec_line: u32 };\n\n");
    let _ = writeln!(o, "/// every declared IR type spelling, in spec order ({} types)", irts.len());
    let _ = writeln!(o, "pub const ir_types = [{}]IrTypeSpec{{", irts.len());
    for t in &irts {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] ir_type {}", t.line, t.name());
        let _ = writeln!(
            o,
            "    .{{ .name = \"{}\", .lila = \"{}\", .storage = \"{}\", .spec_line = {} }},",
            t.name(),
            t.str_field("lila").unwrap(),
            t.str_field("storage").unwrap(),
            t.line
        );
    }
    o.push_str("};\n\n");
    if let Some(t) = irts.iter().find(|t| t.name() == "sector_f32") {
        let _ = writeln!(o, "/// the front-end's f32 position spelling (spec/render_spec.toml:{})", t.line);
        let _ = writeln!(o, "pub const sector_f32_spelling = \"{}\";", t.str_field("lila").unwrap());
        let _ = writeln!(o, "/// the scalar width behind that spelling");
        let _ = writeln!(o, "pub const sector_f32_storage = \"{}\";", t.str_field("storage").unwrap());
        o.push('\n');
    }
    // ---- the structural rows: the 10 B meshlet + the 2 B octahedral normal ----
    if let Some(m) = entries.iter().find(|e| e.section == "meshlet_row") {
        let fs = m.list_field("fields").unwrap_or_default();
        let mut list = String::new();
        for (i, f) in fs.iter().enumerate() {
            if i > 0 { list.push_str(", "); }
            list.push('"'); list.push_str(f); list.push('"');
        }
        let _ = writeln!(o, "/// [spec/render_spec.toml:{}] meshlet_row {} — EXACTLY {} bytes", m.line, m.name(), m.int_field("bytes").unwrap());
        let _ = writeln!(o, "pub const meshlet_row_bytes: usize = {};", m.int_field("bytes").unwrap());
        let _ = writeln!(o, "pub const meshlet_row_align: usize = {};", m.int_field("align").unwrap());
        let _ = writeln!(o, "pub const meshlet_row_fields = [_][]const u8{{ {} }};", list);
        o.push('\n');
    }
    if let Some(x) = entries.iter().find(|e| e.section == "octahedral") {
        let _ = writeln!(o, "/// [spec/render_spec.toml:{}] octahedral {} — the 2 B normal codec", x.line, x.name());
        let _ = writeln!(o, "pub const octahedral_normal_bytes: usize = {};", x.int_field("bytes").unwrap());
        let _ = writeln!(o, "pub const octahedral_max_microdeg: u64 = {};", x.int_field("max_deg_x1000").unwrap() as u64 * 1000);
        o.push('\n');
    }

    // ---- the SAT table + the fast-math bounds (slice 4) ----
    if let Some(t) = entries.iter().find(|e| e.section == "sat_table") {
        let _ = writeln!(o, "/// [spec/render_spec.toml:{}] sat_table {} — one summed-area cell", t.line, t.name());
        let _ = writeln!(o, "pub const sat_cell_bytes: usize = {};", t.int_field("bytes").unwrap());
        o.push('\n');
    }
    let fms: Vec<&Entry> = entries.iter().filter(|e| e.section == "fast_math").collect();
    o.push_str("/// one [[fast_math]] row: variant, fixed step count, error bound (ppb)\npub const FastMathSpec = struct { name: []const u8, steps: u32, max_rel_err_ppb: u64, spec_line: u32 };\n\n");
    let _ = writeln!(o, "pub const fast_math = [{}]FastMathSpec{{", fms.len());
    for f in &fms {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] fast_math {}", f.line, f.name());
        let _ = writeln!(o, "    .{{ .name = \"{}\", .steps = {}, .max_rel_err_ppb = {}, .spec_line = {} }},",
            f.name(), f.int_field("steps").unwrap(), f.int_field("max_rel_err_ppb").unwrap(), f.line);
    }
    o.push_str("};\n\n");
    o.push_str("/// the bound for a named variant (null: not declared)\npub fn fastMathBoundPpb(n: []const u8) ?u64 {\n    for (fast_math) |f| { if (std.mem.eql(u8, f.name, n)) return f.max_rel_err_ppb; }\n    return null;\n}\n\n");
    if let Some(ep) = entries.iter().find(|e| e.section == "epilogue") {
        let _ = writeln!(o, "/// [spec/render_spec.toml:{}] epilogue {} — {}", ep.line, ep.name(), ep.str_field("order").unwrap());
        let _ = writeln!(o, "pub const epilogue_order: []const u8 = \"{}\";", ep.str_field("order").unwrap());
        let _ = writeln!(o, "pub const epilogue_default_on: bool = {};", if ep.bool_field("default_on").unwrap() { "true" } else { "false" });
        o.push('\n');
    }
    o.push_str("comptime {\n");
    o.push_str("    // the 64 B row IS the runtime struct: size, alignment and kind offset\n");
    o.push_str("    if (@sizeOf(drawq.Row64) != DRAWQ_ROW_BYTES)\n");
    o.push_str("        @compileError(\"drawq.Row64 drifted from the spec's drawq_row bytes\");\n");
    o.push_str("    if (@sizeOf(drawq.Row64) % DRAWQ_ROW_ALIGN != 0)\n");
    o.push_str("        @compileError(\"drawq.Row64's size is not a multiple of the spec's drawq_row align\");\n");
    o.push_str("    if (@offsetOf(drawq.Row64, \"kind\") != 22)\n");
    o.push_str("        @compileError(\"drawq.Row64.kind drifted from offset 22\");\n");
    o.push_str("    for (drawq_kinds, 0..) |a, i| {\n");
    o.push_str("        if (a.id >= 64) @compileError(\"drawq kind id must leave 63..255 free\");\n");
    o.push_str("        for (drawq_kinds[i + 1 ..]) |b| if (a.id == b.id)\n");
    o.push_str("            @compileError(\"spec/render_spec.toml: duplicate drawq kind id\");\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");

    o.push_str("/// look up by wire byte (the drawq plane's slotKind consumer)\n");
    o.push_str("pub fn byWire(w: u8) ?*const PrimSpec {\n");
    o.push_str("    for (&prims) |*p| {\n");
    o.push_str("        if (p.wire == w) return p;\n");
    o.push_str("    }\n");
    o.push_str("    return null;\n");
    o.push_str("}\n\n");
    o.push_str("/// look up by DSL name\n");
    o.push_str("pub fn byName(n: []const u8) ?*const PrimSpec {\n");
    o.push_str("    for (&prims) |*p| {\n");
    o.push_str("        if (std.mem.eql(u8, p.name, n)) return p;\n");
    o.push_str("    }\n");
    o.push_str("    return null;\n");
    o.push_str("}\n\n");

    // style nodes (routing-grade mirror for the runtime-side gates)
    o.push_str("/// One style node's routing row (the kernel math is render_emit.rs — R4)\n");
    o.push_str("pub const StyleNodeSpec = struct {\n");
    o.push_str("    name: []const u8,\n");
    o.push_str("    dsl_field: []const u8,\n");
    o.push_str("    kernel: bool,\n");
    o.push_str("    spec_line: u32,\n");
    o.push_str("};\n\n");
    let _ = writeln!(o, "/// the style node set, in spec order ({} nodes)", styles.len());
    let _ = writeln!(o, "pub const style_nodes = [{}]StyleNodeSpec{{", styles.len());
    for s in &styles {
        let kernel = s.bool_field("kernel").unwrap_or(false);
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] style_node {}", s.line, s.name());
        if let Some(doc) = s.str_field("doc") {
            let _ = writeln!(o, "    // {}", doc);
        }
        let _ = writeln!(o, "    .{{ .name = \"{}\", .dsl_field = \"{}\", .kernel = {}, .spec_line = {} }},", s.name(), s.str_field("dsl_field").unwrap(), kernel, s.line);
    }
    o.push_str("};\n\n");

    // opcode routing mirror
    o.push_str("pub const OpcodeSpec = struct {\n");
    o.push_str("    name: []const u8,\n");
    o.push_str("    code: u16,\n");
    o.push_str("    /// the AOT posture: \"all\" | \"c\" | \"llvm\" | \"bridge\"\n");
    o.push_str("    tier: []const u8,\n");
    o.push_str("    /// a reserved slot (never emitted, no core.zig OP_* const)\n");
    o.push_str("    reserved: bool,\n");
    o.push_str("    wire_min_ver: u32,\n");
    o.push_str("    spec_line: u32,\n");
    o.push_str("};\n\n");
    let _ = writeln!(o, "/// the opcode set, in spec order ({} opcodes — v81: the full table)", opcodes.len());
    let _ = writeln!(o, "pub const opcodes = [{}]OpcodeSpec{{", opcodes.len());
    for oc in &opcodes {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] opcode {} (0x{:04X})", oc.line, oc.name(), oc.int_field("code").unwrap());
        let _ = writeln!(
            o,
            "    .{{ .name = \"{}\", .code = {}, .tier = \"{}\", .reserved = {}, .wire_min_ver = {}, .spec_line = {} }},",
            oc.name(),
            oc.int_field("code").unwrap(),
            oc.str_field("tier").unwrap_or("bridge"),
            oc.bool_field("reserved").unwrap_or(false),
            oc.int_field("wire_min_ver").unwrap_or(0),
            oc.line
        );
    }
    o.push_str("};\n\n");
    o.push_str("/// look up an opcode by wire byte (the gates' consumer)\n");
    o.push_str("pub fn opByCode(c: u16) ?*const OpcodeSpec {\n");
    o.push_str("    for (&opcodes) |*oc| {\n");
    o.push_str("        if (oc.code == c) return oc;\n");
    o.push_str("    }\n");
    o.push_str("    return null;\n");
    o.push_str("}\n\n");

    // THE comptime cross-pins
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// THE CROSS-PINS (R3): if the spec and the handwritten runtime ever\n");
    o.push_str("// disagree, the BUILD stops here — not at a rendered pixel\n");
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("comptime {\n");
    o.push_str("    // every spec wire byte IS the mosaic.Kind discriminant named by\n");
    o.push_str("    // zig_kind — the drift alarm between spec and solver\n");
    o.push_str("    for (prims) |p| {\n");
    o.push_str("        if (!p.analytic) continue; // mesh: the meshlet path, no analytic Kind\n");
    o.push_str("        if (@intFromEnum(@field(mosaic.Kind, p.zig_kind)) != p.wire)\n");
    o.push_str("            @compileError(\"spec/render_spec.toml: primitive '\" ++ p.name ++ \"' wire byte != mosaic.Kind.\" ++ p.zig_kind ++ \"'s discriminant (spec line \" ++ std.fmt.comptimePrint(\"{d}\", .{p.spec_line}) ++ \")\");\n");
    o.push_str("    }\n");
    o.push_str("    // unique wire bytes + unique names\n");
    o.push_str("    for (prims, 0..) |a, i| {\n");
    o.push_str("        for (prims[i + 1 ..]) |b| {\n");
    o.push_str("            if (a.wire == b.wire)\n");
    o.push_str("                @compileError(\"spec/render_spec.toml: duplicate primitive wire byte (\" ++ std.fmt.comptimePrint(\"{d}\", .{a.wire}) ++ \")\");\n");
    o.push_str("            if (std.mem.eql(u8, a.name, b.name))\n");
    o.push_str("                @compileError(\"spec/render_spec.toml: duplicate primitive name '\" ++ a.name ++ \"'\");\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("    // the drawq row ABI: 24 B packed, the token at offset 20 (the\n");
    o.push_str("    // Staged-B contract — pinned here AND in drawq_plane.zig)\n");
    o.push_str("    if (@sizeOf(drawq.Row) != 24)\n");
    o.push_str("        @compileError(\"drawq.Row drifted from the spec's 24 B packed row ABI\");\n");
    o.push_str("    if (@offsetOf(drawq.Row, \"token\") != 20)\n");
    o.push_str("        @compileError(\"drawq.Row.token drifted from offset 20 (the 24 B packed row ABI)\");\n");
    o.push_str("    // v81: every NON-RESERVED spec opcode's code IS core.zig's OP_*\n");
    o.push_str("    // constant — the drift alarm between the generated table and the\n");
    o.push_str("    // handwritten interpreter-side constants (Rust and Zig both keep a\n");
    o.push_str("    // full OP table; the manifest is the one source of both)\n");
    o.push_str("    for (opcodes) |oc| {\n");
    o.push_str("        if (oc.reserved) continue;\n");
    o.push_str("        const cname = \"OP_\" ++ oc.name;\n");
    o.push_str("        if (!@hasDecl(core, cname))\n");
    o.push_str("            @compileError(\"spec/render_spec.toml: opcode '\" ++ oc.name ++ \"' (line \" ++ std.fmt.comptimePrint(\"{d}\", .{oc.spec_line}) ++ \") has no core.zig OP_* constant — add the interpreter-side constant or mark the slot reserved\");\n");
    o.push_str("        if (@field(core, cname) != oc.code)\n");
    o.push_str("            @compileError(\"spec/render_spec.toml: opcode '\" ++ oc.name ++ \"' code != core.zig.\" ++ cname ++ \" (spec line \" ++ std.fmt.comptimePrint(\"{d}\", .{oc.spec_line}) ++ \")\");\n");
    o.push_str("    }\n");
    o.push_str("}\n");
    o
}

/// The band-chain fragment for N ascending cel thresholds in (0,1),
/// 2-decimal Q24.8 literals (the lexer's fixed-literal law).
fn band_chain(n: usize) -> String {
    (1..=n).map(|i| format!("{:.2}", i as f64 / (n as f64 + 1.0))).collect::<Vec<_>>().join(" ")
}

fn emit_rust_gates(entries: &[Entry], hash: u64) -> String {
    let prims: Vec<&Entry> = entries.iter().filter(|e| e.section == "primitive").collect();
    let styles: Vec<&Entry> = entries.iter().filter(|e| e.section == "style_node").collect();
    let opcodes: Vec<&Entry> = entries.iter().filter(|e| e.section == "opcode").collect();
    let mut o = String::new();

    o.push_str(&banner(&Banner { hash, artifacts: ARTIFACTS }));
    o.push_str("// SYNTHESIZED GATE HARNESS (R3): one test family per feature block —\n");
    o.push_str("// boundary probes derived from the spec's own numeric limits, driven\n");
    o.push_str("// through the REAL lexer+parser+codegen surfaces (never string compares\n");
    o.push_str("// against generated text alone). Compiled into the lib's test target\n");
    o.push_str("// (lib.rs: #[cfg(test)] mod gen_spec_gates).\n");
    o.push_str("#![cfg(test)]\n\n");
    o.push_str("use crate::gen_spec_registry::*;\n\n");

    // ---- the probe driver ----
    o.push_str("// the probe driver: a full cart through the REAL frontend — the same\n");
    o.push_str("// flow main.rs uses (lex, parse, then drain every recorded error).\n");
    o.push_str("fn parse_cart(src: &str) -> Result<(), String> {\n");
    o.push_str("    let (toks, atom_names) = crate::lexer::Lexer::new(src).tokenize()?;\n");
    o.push_str("    let mut p = crate::parser::Parser::new(toks, atom_names);\n");
    o.push_str("    p.parse_program()?;\n");
    o.push_str("    crate::drain_parse_errors(&p)\n");
    o.push_str("}\n\n");
    o.push_str("fn style_cart(node_src: &str) -> String {\n");
    o.push_str("    format!(\n");
    o.push_str("        \"game {{ title: \\\"T\\\"  width: 64  height: 64  wrap: false }}\\nstyle #s {{ {} }}\\nrender #r {{ prim sphere a (64); style: #s; }}\\nfn update() {{}}\\nfn draw() {{}}\\n\",\n");
    o.push_str("        node_src\n");
    o.push_str("    )\n");
    o.push_str("}\n\n");
    o.push_str("fn assert_ok(node_src: &str, why: &str) {\n");
    o.push_str("    if let Err(e) = parse_cart(&style_cart(node_src)) {\n");
    o.push_str("        panic!(\"spec probe '{}' should parse, but was refused: {}\", why, e);\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");
    o.push_str("fn assert_refused(node_src: &str, why: &str, marker: &str) {\n");
    o.push_str("    match parse_cart(&style_cart(node_src)) {\n");
    o.push_str("        Ok(()) => panic!(\"spec probe '{}' should be refused loudly, but the parser accepted it\", why),\n");
    o.push_str("        Err(e) => assert!(\n");
    o.push_str("            e.contains(marker),\n");
    o.push_str("            \"spec probe '{}' refused for the WRONG reason (wanted '{}', got: {})\",\n");
    o.push_str("            why, marker, e\n");
    o.push_str("        ),\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");

    // ---- opcode gates ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// [[opcode]] gates — the spec pins the real code generators. v81: the\n");
    o.push_str("// constants are GENERATED (gen_opcodes.rs, glob-re-exported as\n");
    o.push_str("// codegen::OP_*), so these pins are the drift alarms between the\n");
    o.push_str("// manifest and every handwritten consumer that still owns an arm.\n");
    o.push_str("// ---------------------------------------------------------------------------\n");
    // (a) THE consolidated constant pin: one 224-arm match walks every spec
    // opcode through codegen's effective constant — a hand-shadowed const in
    // codegen.rs (a local definition beats the glob re-export) fires HERE
    o.push_str("/// every spec opcode's code IS codegen's effective OP_* constant (the\n");
    o.push_str("/// glob re-export carries gen_opcodes.rs — a hand-shadowed local const\n");
    o.push_str("/// in codegen.rs beats the re-export and mismatches here, loudly)\n");
    o.push_str("#[test]\nfn opcodes_pin_codegen_constants() {\n");
    o.push_str("    for spec in OPCODES {\n");
    o.push_str("        let actual = match spec.name {\n");
    for oc in &opcodes {
        let _ = writeln!(o, "            \"{}\" => crate::codegen::OP_{}, // [spec/render_spec.toml:{}]", oc.name(), oc.name(), oc.line);
    }
    o.push_str("            _ => panic!(\"{} has no codegen::OP_* constant — the spec and codegen.rs drifted (regenerate + rewire)\", spec.name),\n");
    o.push_str("        };\n");
    o.push_str("        assert_eq!(\n");
    o.push_str("            spec.code, actual,\n");
    o.push_str("            \"[spec/render_spec.toml:{}] opcode {} and codegen's OP_{} must agree — edit one of them\",\n");
    o.push_str("            spec.spec_line, spec.name, spec.name\n");
    o.push_str("        );\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");
    // (b) the sig form pin: the generated operand triple IS the spec's form
    o.push_str("/// every spec opcode's sig() triple IS the manifest's `form` (the wire's\n");
    o.push_str("/// immediate shape — a spec edit that forgot the emit-side read_k walk\n");
    o.push_str("/// fires here at the first decode)\n");
    o.push_str("#[test]\nfn opcodes_sig_forms_are_the_spec() {\n");
    o.push_str("    for spec in OPCODES {\n");
    o.push_str("        let (a, b, c) = crate::codegen::sig(spec.code);\n");
    o.push_str("        let got = [crate::gen_opcodes::opk_name(a), crate::gen_opcodes::opk_name(b), crate::gen_opcodes::opk_name(c)];\n");
    o.push_str("        assert_eq!(\n");
    o.push_str("            got.as_slice(), spec.form,\n");
    o.push_str("            \"[spec/render_spec.toml:{}] opcode {} sig form drifted from the manifest — the emit/decode walks disagree\",\n");
    o.push_str("            spec.spec_line, spec.name\n");
    o.push_str("        );\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");
    // (c) the mnemonic table: injective + every entry named
    o.push_str("/// the disasm mnemonic table is injective over the vocabulary — two ops\n");
    o.push_str("/// sharing a mnemonic would make disassembly ambiguous\n");
    o.push_str("#[test]\nfn opcodes_mnemonics_stay_unique() {\n");
    o.push_str("    let mut seen = std::collections::HashSet::new();\n");
    o.push_str("    for spec in OPCODES {\n");
    o.push_str("        let m = crate::gen_opcodes::opname(spec.code);\n");
    o.push_str("        assert!(\n");
    o.push_str("            seen.insert(m),\n");
    o.push_str("            \"two opcodes share the disasm mnemonic '{}' — disassembly is ambiguous (spec lines name them)\",\n");
    o.push_str("            m\n");
    o.push_str("        );\n");
    o.push_str("        assert_eq!(m, spec.disasm, \"[spec/render_spec.toml:{}] opcode {} mnemonic drifted\", spec.spec_line, spec.name);\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");
    // (d) the tier pins: the declared AOT posture matches the REAL backend
    // sources (the arm you forgot when adding the opcode)
    o.push_str("/// the tier's word is law: \"all\"/\"c\"/\"llvm\" opcodes MUST have the arm\n");
    o.push_str("/// in the named backend source (string-pin through include_str! — the\n");
    o.push_str("/// same law the DRAWQ libyte needle uses)\n");
    o.push_str("#[test]\nfn opcodes_tier_pins_the_backends() {\n");
    o.push_str("    let cbackend_src = include_str!(\"opt/cbackend.rs\");\n");
    o.push_str("    let llvm_src = include_str!(\"opt/llvm_backend.rs\");\n");
    o.push_str("    for spec in OPCODES {\n");
    o.push_str("        let c = format!(\"OP_{}\", spec.name);\n");
    o.push_str("        match spec.tier {\n");
    o.push_str("            \"all\" => {\n");
    o.push_str("                assert!(cbackend_src.contains(&c), \"[spec/render_spec.toml:{}] opcode {} is tier all but opt/cbackend.rs has no OP_{} arm\", spec.spec_line, spec.name, spec.name);\n");
    o.push_str("                assert!(llvm_src.contains(&c), \"[spec/render_spec.toml:{}] opcode {} is tier all but opt/llvm_backend.rs has no OP_{} arm\", spec.spec_line, spec.name, spec.name);\n");
    o.push_str("            }\n");
    o.push_str("            \"c\" => {\n");
    o.push_str("                assert!(cbackend_src.contains(&c), \"[spec/render_spec.toml:{}] opcode {} is tier c but opt/cbackend.rs has no OP_{} arm\", spec.spec_line, spec.name, spec.name);\n");
    o.push_str("            }\n");
    o.push_str("            \"llvm\" => {\n");
    o.push_str("                assert!(llvm_src.contains(&c), \"[spec/render_spec.toml:{}] opcode {} is tier llvm but opt/llvm_backend.rs has no OP_{} arm\", spec.spec_line, spec.name, spec.name);\n");
    o.push_str("            }\n");
    o.push_str("            \"bridge\" => {} // the bridge snippet path — no inline arm to pin\n");
    o.push_str("            _ => panic!(\"unknown tier '{}' — the spec validated this at build time\", spec.tier),\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");
    // (e) per-entry gates where the entry declares extras (arity, wire gates)
    for oc in &opcodes {
        let name = oc.name();
        let rust_const = format!("OP_{}", name);
        if let Some(pops) = oc.list_field("stack_pop") {
            let _ = writeln!(o, "/// [spec/render_spec.toml:{}] {} pops {} stack values — the arity the VM AND both AOT backends must implement", oc.line, name, pops.len());
            let _ = writeln!(o, "#[test]\nfn opcode_{}_arity_is_the_spec() {{", name.to_lowercase());
            let _ = writeln!(o, "    let spec = opcode(\"{}\").expect(\"the spec declares {}\");", name, name);
            let _ = writeln!(
                o,
                "    assert_eq!(spec.stack_pop.len(), {}, \"[spec/render_spec.toml:{}] the stack arity is wire-visible — changing it bumps wire_min_ver\");",
                pops.len(),
                oc.line
            );
            let _ = writeln!(o, "}}\n");
        }
        if let Some(wv) = oc.int_field("wire_min_ver") {
            let _ = writeln!(o, "/// [spec/render_spec.toml:{}] {} carts force wire v{} — libyte.rs's version gate must return exactly that", oc.line, name, wv);
            let _ = writeln!(o, "#[test]\nfn opcode_{}_wire_min_ver_pins_libyte() {{", name.to_lowercase());
            let _ = writeln!(o, "    let spec = opcode(\"{}\").expect(\"the spec declares {}\");", name, name);
            let _ = writeln!(o, "    let needle = format!(\n        \"if code.instrs.iter().any(|i| i.op == crate::codegen::{}) {{{{\\n            return {{}};\",\n        spec.wire_min_ver\n    );", rust_const);
            let _ = writeln!(o, "    let libyte_src = include_str!(\"libyte.rs\");");
            let _ = writeln!(
                o,
                "    assert!(\n        libyte_src.contains(&needle),\n        \"libyte.rs's {} version gate no longer returns {} for OP_{} — update the spec or libyte.rs (they must move together)\",\n    );",
                name,
                wv,
                name
            );
            let _ = writeln!(o, "}}\n");
        }
    }

    // ---- primitive gates ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// [[primitive]] gates — round-trips + the Rust<->Zig registry pin\n");
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("#[test]\nfn primitives_round_trip_name_wire() {\n");
    o.push_str("    for k in PrimKind::ALL {\n");
    o.push_str("        // name -> from_name -> wire_byte -> the same kind\n");
    o.push_str("        let back = PrimKind::from_name(k.name())\n");
    o.push_str("            .unwrap_or_else(|| panic!(\"from_name({}) lost the kind\", k.name()));\n");
    o.push_str("        assert_eq!(back, k);\n");
    o.push_str("        assert_eq!(back.wire_byte(), k.wire_byte());\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");
    o.push_str("#[test]\nfn primitive_wire_bytes_unique() {\n");
    o.push_str("    let mut seen = std::collections::HashSet::new();\n");
    o.push_str("    for k in PrimKind::ALL {\n");
    o.push_str("        assert!(seen.insert(k.wire_byte()), \"duplicate wire byte {} — the spec refuses this at build time\", k.wire_byte());\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");
    o.push_str("/// THE cross-layer pin: the Rust registry and the Zig registry are\n");
    o.push_str("/// generated from the same spec, but this test re-reads the COMMITTED\n");
    o.push_str("/// Zig file off disk and compares hashes + wire bytes — a half-regenerated\n");
    o.push_str("/// tree (one file stale) fails HERE, before any gate renders a pixel.\n");
    o.push_str("#[test]\nfn primitives_pin_the_zig_registry() {\n");
    o.push_str("    let zig = include_str!(\"../../runtime/src/gen_spec_registry.zig\");\n");
    o.push_str("    assert!(\n");
    o.push_str("        zig.contains(&format!(\"pub const SPEC_HASH: u64 = {:#x};\", SPEC_HASH)),\n");
    o.push_str("        \"SPEC_HASH drifted between the Rust and Zig registries — run `cargo build` (the generator writes both) and commit the pair\",\n");
    o.push_str("    );\n");
    o.push_str("    for k in PrimKind::ALL {\n");
    o.push_str("        // the Zig registry row carries `.name = \"...\", .wire = N,`\n");
    o.push_str("        let pin = format!(\".name = \\\"{}\\\", .wire = {},\", k.name(), k.wire_byte());\n");
    o.push_str("        assert!(zig.contains(&pin), \"the Zig registry has no '{}' row with wire {} — regenerate (cargo build) and commit both sides\", k.name(), k.wire_byte());\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");

    // v81: the opcode table's own cross-layer pin — same law, 224 rows
    o.push_str("/// the opcode table's cross-layer pin: every spec opcode's row must be\n");
    o.push_str("/// in the COMMITTED Zig registry with the same wire byte (a stale Zig\n");
    o.push_str("/// side fails here, not at a decoded instr)\n");
    o.push_str("#[test]\nfn opcodes_pin_the_zig_registry() {\n");
    o.push_str("    let zig = include_str!(\"../../runtime/src/gen_spec_registry.zig\");\n");
    o.push_str("    for spec in OPCODES {\n");
    o.push_str("        let pin = format!(\".name = \\\"{}\\\", .code = {},\", spec.name, spec.code);\n");
    o.push_str("        assert!(\n");
    o.push_str("            zig.contains(&pin),\n");
    o.push_str("            \"the Zig registry has no '{}' row with code {} — run `cargo build` (the generator writes both) and commit the pair\",\n");
    o.push_str("            spec.name, spec.code\n");
    o.push_str("        );\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");

    // v82: the host ABI's cross-layer pin — the committed Zig registry
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// [[host_intrinsic]] gates — the host ABI's cross-layer pin\n");
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("/// the host ABI's cross-layer pin: the COMMITTED Zig registry must carry\n");
    o.push_str("/// the same HOST_ABI_HASH and every spec row (a stale either side fails\n");
    o.push_str("/// here — a host integration never binds a drifted export)\n");
    o.push_str("#[test]\nfn host_intrinsics_pin_the_zig_registry() {\n");
    o.push_str("    let zig = include_str!(\"../../runtime/src/gen_host_abi.zig\");\n");
    o.push_str("    assert!(\n");
    o.push_str("        zig.contains(&format!(\"pub const HOST_ABI_HASH: u64 = {:#x};\", HOST_ABI_HASH)),\n");
    o.push_str("        \"HOST_ABI_HASH drifted between the Rust and Zig host registries — run `cargo build` and commit the pair\",\n");
    o.push_str("    );\n");
    o.push_str("    for name in HOST_INTRINSIC_NAMES {\n");
    o.push_str("        let pin = format!(\".name = \\\"{}\\\", \", name);\n");
    o.push_str("        assert!(\n");
    o.push_str("            zig.contains(&pin),\n");
    o.push_str("            \"the Zig host-ABI registry has no '{}' row — run `cargo build` (the generator writes both) and commit the pair\",\n");
    o.push_str("            name\n");
    o.push_str("        );\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");

    // ---- style node gates ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// [[style_node]] gates — boundary probes through the REAL parser\n");
    o.push_str("// (auto-derived from the spec's numeric limits + the explicit probe lists)\n");
    o.push_str("// ---------------------------------------------------------------------------\n");
    for s in &styles {
        let _ = writeln!(o, "/// [spec/render_spec.toml:{}] style_node {} — the declared limits ARE the parser's", s.line, s.name());
        let _ = writeln!(o, "#[test]\nfn style_node_{}_probes() {{", s.name());
        if let Some(bands) = s.int_field("max_bands") {
            let nb = bands as usize;
            let _ = writeln!(o, "    // max_bands = {}: {} ascending bands parse, {} refuse", bands, nb, nb + 1);
            let _ = writeln!(o, "    assert_ok(\"light: cel {};\", \"max_bands chain\");", band_chain(nb));
            let _ = writeln!(o, "    assert_refused(\"light: cel {};\", \"max_bands + 1\", \"max\");", band_chain(nb + 1));
        }
        if let (Some(lo), Some(hi)) = (s.int_field("min_levels"), s.int_field("max_levels")) {
            let _ = writeln!(o, "    // levels {}..={}: both edges parse, both neighbors refuse", lo, hi);
            let _ = writeln!(o, "    assert_ok(\"quantize: {};\", \"min_levels edge\");", lo);
            let _ = writeln!(o, "    assert_ok(\"quantize: {};\", \"max_levels edge\");", hi);
            let _ = writeln!(o, "    assert_refused(\"quantize: {};\", \"min_levels - 1\", \"quantize\");", lo - 1);
            let _ = writeln!(o, "    assert_refused(\"quantize: {};\", \"max_levels + 1\", \"quantize\");", hi + 1);
        }
        if let Some(ok_list) = s.list_field("probe_ok") {
            for probe in ok_list {
                let _ = writeln!(o, "    assert_ok(\"{}\", \"spec probe_ok\");", probe);
            }
        }
        if let Some(refused) = s.list_field("probe_refused") {
            let marker = s.str_field("probe_marker").unwrap_or_else(|| s.str_field("dsl_field").unwrap());
            for probe in refused {
                let _ = writeln!(o, "    assert_refused(\"{}\", \"spec probe_refused\", \"{}\");", probe, marker);
            }
        }
        let _ = writeln!(o, "}}\n");
    }

    // ---- spec shape ----
    let _ = writeln!(o, "// ---------------------------------------------------------------------------");
    let _ = writeln!(o, "// the spec's own shape (a malformed manifest fails the BUILD, so these");
    let _ = writeln!(o, "// can only fail if build.rs and this file drifted apart)");
    let _ = writeln!(o, "// ---------------------------------------------------------------------------");
    let _ = writeln!(o, "#[test]\nfn spec_shape_matches_the_manifest() {{");
    let _ = writeln!(o, "    assert_eq!(PRIM_COUNT, {});", prims.len());
    let _ = writeln!(o, "    assert_eq!(STYLE_NODE_COUNT, {});", styles.len());
    let _ = writeln!(o, "    assert_eq!(OPCODE_COUNT, {});", opcodes.len());
    let _ = writeln!(o, "    assert_eq!(SPEC_FILE, \"spec/render_spec.toml\");");
    let _ = writeln!(o, "}}\n");
    o
}

fn emit_zig_gates(entries: &[Entry], hash: u64) -> String {
    let prims: Vec<&Entry> = entries.iter().filter(|e| e.section == "primitive").collect();
    let styles: Vec<&Entry> = entries.iter().filter(|e| e.section == "style_node").collect();
    let opcodes: Vec<&Entry> = entries.iter().filter(|e| e.section == "opcode").collect();
    let mut o = String::new();

    o.push_str(&banner(&Banner { hash, artifacts: ARTIFACTS }));
    o.push_str("// SYNTHESIZED GATE HARNESS (R3). Imported by test_render_gen.zig's\n");
    o.push_str("// unnamed test block — the render gate runs these beside RG1-RG7.\n");
    o.push_str("const std = @import(\"std\");\n");
    o.push_str("const testing = std.testing;\n");
    o.push_str("const reg = @import(\"gen_spec_registry.zig\");\n");
    o.push_str("const mosaic = @import(\"mosaic.zig\");\n");
    o.push_str("const drawq = @import(\"drawq_plane.zig\");\n");
    o.push_str("const core = @import(\"core.zig\"); // the interpreter-side OP_* constants + opName\n\n");

    // SPEC-1: wire bytes vs handwritten Kind (runtime re-pin of the comptime check)
    o.push_str("test \"SPEC-1: every primitive wire byte matches the HANDWRITTEN mosaic.Kind (the drift alarm)\" {\n");
    o.push_str("    // comptime already stops a mismatch; this re-pin prints WHICH entry\n");
    o.push_str("    // (the spec line) so a failure reads like a spec error, not a Zig one\n");
    for p in &prims {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] primitive {} (wire {})", p.line, p.name(), p.int_field("id").unwrap());
        let _ = writeln!(
            o,
            "    try testing.expectEqual(@as(u8, {}), @intFromEnum(mosaic.Kind.{}));",
            p.int_field("id").unwrap(),
            p.str_field("zig_kind").unwrap()
        );
    }
    o.push_str("}\n\n");

    // SPEC-2: vocabulary round-trip
    o.push_str("test \"SPEC-2: the primitive vocabulary round-trips name <-> wire\" {\n");
    for p in &prims {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] {}", p.line, p.name());
        let _ = writeln!(o, "    {{");
        let _ = writeln!(o, "        const by_name = reg.byName(\"{}\").?;", p.name());
        let _ = writeln!(o, "        try testing.expectEqual(@as(u8, {}), by_name.wire);", p.int_field("id").unwrap());
        let _ = writeln!(o, "        try testing.expectEqual(reg.byWire({}).?, by_name);", p.int_field("id").unwrap());
        let _ = writeln!(o, "    }}");
    }
    o.push_str("    try testing.expect(reg.byWire(0xFF) == null);\n");
    o.push_str("}\n\n");

    // SPEC-3: the 24B row ABI
    o.push_str("test \"SPEC-3: the drawq row ABI is the spec's 24 B packed row\" {\n");
    o.push_str("    const Row = drawq.Row;\n");
    o.push_str("    try testing.expectEqual(@as(usize, 24), @sizeOf(Row));\n");
    o.push_str("    try testing.expectEqual(@as(usize, 0), @offsetOf(Row, \"cx\"));\n");
    o.push_str("    try testing.expectEqual(@as(usize, 4), @offsetOf(Row, \"cy\"));\n");
    o.push_str("    try testing.expectEqual(@as(usize, 8), @offsetOf(Row, \"cz\"));\n");
    o.push_str("    try testing.expectEqual(@as(usize, 12), @offsetOf(Row, \"r\"));\n");
    o.push_str("    try testing.expectEqual(@as(usize, 16), @offsetOf(Row, \"rgba\"));\n");
    o.push_str("    try testing.expectEqual(@as(usize, 20), @offsetOf(Row, \"token\"));\n");
    o.push_str("}\n\n");

    // SPEC-4: the plane decodes every spec kind end-to-end
    o.push_str("test \"SPEC-4: the drawq plane carries every spec kind (configure/append/read)\" {\n");
    o.push_str("    // one slot per spec primitive, capacity 2 each\n");
    let _ = writeln!(o, "    const kinds = [{}]u8{{", prims.len());
    for p in &prims {
        let _ = writeln!(o, "        {}, // [spec/render_spec.toml:{}] {}", p.int_field("id").unwrap(), p.line, p.name());
    }
    o.push_str("    };\n");
    let _ = writeln!(o, "    const caps = [{}]u16{{", prims.len());
    for p in &prims {
        let _ = writeln!(o, "        2, // [spec/render_spec.toml:{}] {}", p.line, p.name());
    }
    o.push_str("    };\n");
    o.push_str("    drawq.configure(&kinds, &caps);\n");
    o.push_str("    drawq.beginFrame();\n");
    o.push_str("    for (0..kinds.len) |i| {\n");
    o.push_str("        drawq.append(@intCast(i), .{ .cx = 1, .cy = 2, .cz = 3, .r = 4, .rgba = 0x11223344, .token = 5 });\n");
    o.push_str("        try testing.expectEqual(kinds[i], drawq.slotKind(@intCast(i)));\n");
    o.push_str("        try testing.expectEqual(@as(u32, 1), drawq.slotCount(@intCast(i)));\n");
    o.push_str("        const rows = drawq.slotRows(@intCast(i));\n");
    o.push_str("        try testing.expectEqual(@as(usize, 1), rows.len);\n");
    o.push_str("        try testing.expectEqual(@as(u16, 5), rows[0].token);\n");
    o.push_str("    }\n");
    let _ = writeln!(o, "    try testing.expectEqual(@as(u32, {}), drawq.totalRows());", prims.len());
    o.push_str("    try testing.expect(!drawq.overflowed());\n");
    o.push_str("    // overflow is LOUD (the manifest's capacities are HARD ring limits)\n");
    o.push_str("    drawq.append(0, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 });\n");
    o.push_str("    drawq.append(0, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 });\n");
    o.push_str("    drawq.append(0, .{ .cx = 0, .cy = 0, .cz = 0, .r = 0, .rgba = 0 });\n");
    o.push_str("    try testing.expect(drawq.overflowed());\n");
    o.push_str("    drawq.resetOnLoad();\n");
    o.push_str("}\n\n");

    // SPEC-5: Rust<->Zig single source
    let _ = writeln!(o, "test \"SPEC-5: SPEC_HASH is the Rust registry's hash (the shared pin)\" {{");
    o.push_str("    // the literal below is generated FROM the same hash that stamped\n");
    o.push_str("    // compiler/src/gen_spec_registry.rs; gen_spec_gates.rs re-reads the\n");
    o.push_str("    // Zig file off disk — both directions covered, one source of truth\n");
    let _ = writeln!(o, "    try testing.expectEqual(@as(u64, {:#x}), reg.SPEC_HASH);", hash);
    o.push_str("}\n\n");

    // SPEC-6: style node + opcode routing sanity
    o.push_str("test \"SPEC-6: the style-node and opcode routing tables are the spec's\" {\n");
    let _ = writeln!(o, "    try testing.expectEqual(@as(usize, {}), reg.style_nodes.len);", styles.len());
    let _ = writeln!(o, "    try testing.expectEqual(@as(usize, {}), reg.opcodes.len);", opcodes.len());
    for (i, s) in styles.iter().enumerate() {
        let _ = writeln!(o, "    // [spec/render_spec.toml:{}] style_node {}", s.line, s.name());
        let _ = writeln!(
            o,
            "    try testing.expect(std.mem.eql(u8, reg.style_nodes[{}].dsl_field, \"{}\"));",
            i,
            s.str_field("dsl_field").unwrap()
        );
    }
    o.push_str("    // every opcode row: name -> code -> back (v81: the full table)\n");
    o.push_str("    for (&reg.opcodes) |*oc| {\n");
    o.push_str("        try testing.expect(reg.opByCode(oc.code) == oc);\n");
    o.push_str("        try testing.expect(!oc.reserved or std.mem.eql(u8, oc.tier, \"bridge\"));\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");
    // SPEC-7 (v81): every NON-RESERVED spec opcode's code IS core.zig's
    // OP_* constant — a comptime re-pin (@hasDecl/@field need comptime
    // strings; the registry's own comptime block is the first alarm, this
    // one keeps firing even if that block is edited away)
    o.push_str("test \"SPEC-7: every opcode's code IS core.zig's OP_* constant (the interpreter-side pin)\" {\n");
    o.push_str("    comptime {\n");
    o.push_str("        for (reg.opcodes) |oc| {\n");
    o.push_str("            if (oc.reserved) continue; // the reserved slot: no interpreter constant by design\n");
    o.push_str("            const cname = \"OP_\" ++ oc.name;\n");
    o.push_str("            if (!@hasDecl(core, cname))\n");
    o.push_str("                @compileError(\"SPEC-7: spec opcode '\" ++ oc.name ++ \"' has no core.zig OP_* constant (see gen_spec_registry.zig's comptime pin)\");\n");
    o.push_str("            if (@field(core, cname) != oc.code)\n");
    o.push_str("                @compileError(\"SPEC-7: spec opcode '\" ++ oc.name ++ \"' code != core.zig.\" ++ cname);\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("}\n\n");
    // SPEC-8 (v81): core.opName names every spec opcode (the Zig mnemonic
    // table — full const names, distinct from the Rust disasm short forms)
    o.push_str("test \"SPEC-8: core.opName names every spec opcode (the Zig mnemonic pin)\" {\n");
    o.push_str("    for (&reg.opcodes) |*oc| {\n");
    o.push_str("        const n = core.opName(oc.code);\n");
    o.push_str("        if (oc.reserved) {\n");
    o.push_str("            try testing.expect(n == null); // the reserved slot is unnamed on the wire\n");
    o.push_str("        } else {\n");
    o.push_str("            try testing.expect(n != null);\n");
    o.push_str("            try testing.expect(std.mem.eql(u8, n.?, oc.name));\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("}\n");
    o
}

// ---------------------------------------------------------------------------
// gen_host_abi.zig — THE HOST ABI REGISTRY (v82: [[host_intrinsic]]).
// Every `lila_*` export of lila_c.zig, pinned three ways:
//   SPEC-9   comptime @typeName pins vs the live lila_c decls
//   SPEC-10  public rows <=> LILA_API decls in hosting/include/lila.h
//            (arg counts compared against the zig pins)
//   SPEC-12  the reverse: header decls <=> public spec rows (rot is loud)
//   SPEC-11  cs rows <=> DllImports in hosting/unity/LilaBridge.cs
// The mirrors stay HANDWRITTEN (their prose is the documented API — R4);
// the spec owns the signature once and every drift becomes a loud gate.
// ---------------------------------------------------------------------------
fn emit_host_abi_zig(entries: &[Entry], hash: u64) -> String {
    let host: Vec<&Entry> = entries.iter().filter(|e| e.section == "host_intrinsic").collect();
    let host_hash = host_abi_hash(entries);
    let mut o = String::new();
    o.push_str(&banner(&Banner { hash, artifacts: ARTIFACTS }));
    o.push('\n');
    o.push_str("// THE HOST ABI REGISTRY: every [[host_intrinsic]] row — the `lila_*`\n");
    o.push_str("// C exports of runtime/src/lila_c.zig. `zig` is the EXACT\n");
    o.push_str("// @typeName(@TypeOf(lila_c.<name>)) pin (param names are dropped by\n");
    o.push_str("// the language; callconv(.c) IS part of the type), so the comptime pins\n");
    o.push_str("// below make export/manifest drift a COMPILE error (SPEC-9).\n");
    o.push_str("//\n");
    o.push_str("//   public = declared in hosting/include/lila.h (SPEC-10/SPEC-12)\n");
    o.push_str("//   cs     = P/Invoked in hosting/unity/LilaBridge.cs (SPEC-11)\n");
    o.push_str("//\n");
    o.push_str("// Adding a host intrinsic: ONE [[host_intrinsic]] block in\n");
    o.push_str("// spec/render_spec.toml + the `pub export fn` body in lila_c.zig (the\n");
    let _ = writeln!(o, "// math). This registry, the pins and the mirror gates stamp out\n// automatically on `cargo build`. ({} intrinsics.)\n", host.len());
    o.push_str("\nconst std = @import(\"std\");\n");
    o.push_str("const testing = std.testing;\n");
    o.push_str("const lila_c = @import(\"lila_c.zig\");\n");
    o.push_str("const lila_aot_bridge = @import(\"lila_aot_bridge.zig\");\n\n");

    // ---- the registry ----
    o.push_str("pub const SPEC_FILE = \"spec/render_spec.toml\";\n\n");
    o.push_str("pub const HostIntrinsic = struct {\n");
    o.push_str("    name: []const u8,\n");
    o.push_str("    /// the @typeName pin — the exact export type string\n");
    o.push_str("    zig: []const u8,\n");
    o.push_str("    /// the export's home module (lila_c | lila_aot_bridge)\n");
    o.push_str("    module: []const u8,\n");
    o.push_str("    /// declared in hosting/include/lila.h (the documented surface)\n");
    o.push_str("    public: bool,\n");
    o.push_str("    /// P/Invoked in hosting/unity/LilaBridge.cs\n");
    o.push_str("    cs: bool,\n");
    o.push_str("    group: []const u8,\n");
    o.push_str("    doc: []const u8,\n");
    o.push_str("    /// the spec line (R2 — a failure names the manifest entry)\n");
    o.push_str("    line: u32,\n");
    o.push_str("};\n\n");
    o.push_str("pub const HOST_INTRINSICS = [_]HostIntrinsic{\n");
    for e in &host {
        let name = e.name();
        let zig = e.str_field("zig").unwrap();
        let module = e.str_field("module").unwrap_or("lila_c");
        let public = e.bool_field("public").unwrap_or(false);
        let cs = e.bool_field("cs").unwrap_or(false);
        let group = e.str_field("group").unwrap_or("");
        let doc = e.str_field("doc").unwrap_or("");
        let _ = writeln!(o, "    // [{}:{}] {} — {}", SPEC_FILE_PATH, e.line, name, group);
        let _ = writeln!(
            o,
            "    .{{ .name = \"{}\", .zig = \"{}\", .module = \"{}\", .public = {}, .cs = {}, .group = \"{}\", .doc = \"{}\", .line = {} }},",
            name, zig_str_lit(zig), module, public, cs, zig_str_lit(group), zig_str_lit(doc), e.line
        );
    }
    o.push_str("};\n\n");
    let _ = writeln!(o, "pub const HOST_ABI_COUNT: usize = HOST_INTRINSICS.len;");
    let _ = writeln!(o, "/// FNV-1a over the [[host_intrinsic]] canonical rows (SPEC_HASH's sibling;\n/// pinned by the Rust gate and render_gate.sh step 0).");
    let _ = writeln!(o, "pub const HOST_ABI_HASH: u64 = {:#x};", host_hash);
    let _ = writeln!(o, "pub const SPEC_HASH: u64 = {:#x};\n", hash);

    // ---- SPEC-9: the comptime signature pins ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// SPEC-9 — the signature pins: an export that drifts from the manifest\n");
    o.push_str("// is a COMPILE error (before any test, before any host binds it)\n");
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("comptime {\n");
    for e in &host {
        let name = e.name();
        let zig = e.str_field("zig").unwrap();
        let module = e.str_field("module").unwrap_or("lila_c");
        let _ = writeln!(o, "    // [{}:{}] {}", SPEC_FILE_PATH, e.line, name);
        let _ = writeln!(
            o,
            "    if (!std.mem.eql(u8, @typeName(@TypeOf({}.{})), \"{}\"))\n        @compileError(\"host ABI drift [{}:{}]: {} is '\" ++ @typeName(@TypeOf({}.{})) ++ \"' in {}.zig but the manifest pins '{}'\");",
            module, name, zig_str_lit(zig), SPEC_FILE_PATH, e.line, name, module, name, module, zig_str_lit(zig)
        );
    }
    o.push_str("}\n\n");

    // ---- the live-mirror helpers (one copy; hand-shaped, deterministic) ----
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("// the live-mirror helpers: the gates read the HANDWRITTEN mirrors off\n");
    o.push_str("// disk at test time (POSIX, no snapshot files to go stale)\n");
    o.push_str("// ---------------------------------------------------------------------------\n");
    o.push_str("fn slurp(candidates: []const []const u8, buf: []u8) ?usize {\n");
    o.push_str("    for (candidates) |path| {\n");
    o.push_str("        const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0) catch continue;\n");
    o.push_str("        defer std.Io.Threaded.closeFd(fd);\n");
    o.push_str("        var total: usize = 0;\n");
    o.push_str("        while (total < buf.len) {\n");
    o.push_str("            const n = std.posix.read(fd, buf[total..]) catch break;\n");
    o.push_str("            if (n == 0) break;\n");
    o.push_str("            total += n;\n");
    o.push_str("        }\n");
    o.push_str("        return total;\n");
    o.push_str("    }\n");
    o.push_str("    return null;\n");
    o.push_str("}\n\n");
    o.push_str("fn isIdent(c: u8) bool {\n");
    o.push_str("    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or c == '_';\n");
    o.push_str("}\n\n");
    o.push_str("/// top-level argument count of a C or zig-pin parameter list\n");
    o.push_str("/// (depth-aware: fn-pointer args nest; `(void)` is zero args)\n");
    o.push_str("fn argCount(params: []const u8) usize {\n");
    o.push_str("    const t = std.mem.trim(u8, params, \" \\t\\r\\n\");\n");
    o.push_str("    if (t.len == 0 or std.mem.eql(u8, t, \"void\")) return 0;\n");
    o.push_str("    var depth: usize = 0;\n");
    o.push_str("    var commas: usize = 0;\n");
    o.push_str("    for (t) |c| {\n");
    o.push_str("        switch (c) {\n");
    o.push_str("            '(', '[' => depth += 1,\n");
    o.push_str("            ')', ']' => if (depth > 0) {\n");
    o.push_str("                depth -= 1;\n");
    o.push_str("            },\n");
    o.push_str("            ',' => if (depth == 0) {\n");
    o.push_str("                commas += 1;\n");
    o.push_str("            },\n");
    o.push_str("            else => {},\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("    return commas + 1;\n");
    o.push_str("}\n\n");
    o.push_str("/// the params span of `name(` in a C decl line (null: no such decl).\n");
    o.push_str("/// `lila_input` will not match `lila_input_get(` (prefix collision law).\n");
    o.push_str("fn cParams(line: []const u8, name: []const u8) ?[]const u8 {\n");
    o.push_str("    var from: usize = 0;\n");
    o.push_str("    while (std.mem.indexOfPos(u8, line, from, name)) |at| {\n");
    o.push_str("        from = at + 1;\n");
    o.push_str("        if (at > 0 and isIdent(line[at - 1])) continue;\n");
    o.push_str("        if (at + name.len >= line.len or line[at + name.len] != '(') continue;\n");
    o.push_str("        var depth: usize = 0;\n");
    o.push_str("        var i = at + name.len + 1;\n");
    o.push_str("        while (i < line.len) : (i += 1) {\n");
    o.push_str("            if (line[i] == '(') depth += 1;\n");
    o.push_str("            if (line[i] == ')') {\n");
    o.push_str("                if (depth == 0) return line[at + name.len + 1 .. i];\n");
    o.push_str("                depth -= 1;\n");
    o.push_str("            }\n");
    o.push_str("        }\n");
    o.push_str("        return null;\n");
    o.push_str("    }\n");
    o.push_str("    return null;\n");
    o.push_str("}\n\n");
    o.push_str("/// the params span of a spec zig pin: `fn (A, B) callconv(.c) R` -> `A, B`\n");
    o.push_str("fn pinParams(pin: []const u8) []const u8 {\n");
    o.push_str("    const open = std.mem.indexOf(u8, pin, \"fn (\") orelse return \"\";\n");
    o.push_str("    var depth: usize = 0;\n");
    o.push_str("    var i = open + 4;\n");
    o.push_str("    while (i < pin.len) : (i += 1) {\n");
    o.push_str("        if (pin[i] == '(') depth += 1;\n");
    o.push_str("        if (pin[i] == ')') {\n");
    o.push_str("            if (depth == 0) return pin[open + 4 .. i];\n");
    o.push_str("            depth -= 1;\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("    return \"\";\n");
    o.push_str("}\n\n");
    o.push_str("/// the decl name of a lila.h LILA_API line (null: not a decl line)\n");
    o.push_str("fn hDeclName(line: []const u8) ?[]const u8 {\n");
    o.push_str("    const api = std.mem.indexOf(u8, line, \"LILA_API\") orelse return null;\n");
    o.push_str("    const open = std.mem.indexOfScalarPos(u8, line, api, '(') orelse return null;\n");
    o.push_str("    var end = open;\n");
    o.push_str("    while (end > api + 8 and (line[end - 1] == ' ' or line[end - 1] == '\\t' or line[end - 1] == '*')) end -= 1;\n");
    o.push_str("    var start = end;\n");
    o.push_str("    while (start > api + 8 and isIdent(line[start - 1])) start -= 1;\n");
    o.push_str("    if (start == end) return null;\n");
    o.push_str("    const name = line[start..end];\n");
    o.push_str("    if (!std.mem.startsWith(u8, name, \"lila_\")) return null;\n");
    o.push_str("    return name;\n");
    o.push_str("}\n\n");
    o.push_str("/// the P/Invoke name of a LilaBridge.cs DllImport line (null: not one)\n");
    o.push_str("fn csDeclName(line: []const u8) ?[]const u8 {\n");
    o.push_str("    if (std.mem.indexOf(u8, line, \"DllImport\") == null) return null;\n");
    o.push_str("    const at = std.mem.indexOf(u8, line, \"lila_\") orelse return null;\n");
    o.push_str("    const open = std.mem.indexOfScalarPos(u8, line, at, '(') orelse return null;\n");
    o.push_str("    if (open <= at) return null;\n");
    o.push_str("    const name = std.mem.trim(u8, line[at..open], \" \\t\");\n");
    o.push_str("    for (name) |c| if (!isIdent(c)) return null;\n");
    o.push_str("    return name;\n");
    o.push_str("}\n\n");
    o.push_str("/// strip C comments from src into out (newlines preserved so lines\n");
    o.push_str("/// stay addressable); returns the stripped length. Strings never occur\n");
    o.push_str("/// in these decls (comment content is dropped wholesale).\n");
    o.push_str("fn stripComments(src: []const u8, out: []u8) usize {\n");
    o.push_str("    var i: usize = 0;\n");
    o.push_str("    var w: usize = 0;\n");
    o.push_str("    var in_bc = false;\n");
    o.push_str("    while (i < src.len) {\n");
    o.push_str("        if (in_bc) {\n");
    o.push_str("            if (src[i] == '\\n') {\n");
    o.push_str("                if (w < out.len) {\n");
    o.push_str("                    out[w] = '\\n';\n");
    o.push_str("                    w += 1;\n");
    o.push_str("                }\n");
    o.push_str("            }\n");
    o.push_str("            if (i + 1 < src.len and src[i] == '*' and src[i + 1] == '/') {\n");
    o.push_str("                in_bc = false;\n");
    o.push_str("                i += 2;\n");
    o.push_str("                continue;\n");
    o.push_str("            }\n");
    o.push_str("            i += 1;\n");
    o.push_str("            continue;\n");
    o.push_str("        }\n");
    o.push_str("        if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '*') {\n");
    o.push_str("            in_bc = true;\n");
    o.push_str("            i += 2;\n");
    o.push_str("            continue;\n");
    o.push_str("        }\n");
    o.push_str("        if (i + 1 < src.len and src[i] == '/' and src[i + 1] == '/') {\n");
    o.push_str("            const j = std.mem.indexOfScalarPos(u8, src, i, '\\n') orelse src.len;\n");
    o.push_str("            i = j;\n");
    o.push_str("            continue;\n");
    o.push_str("        }\n");
    o.push_str("        if (w < out.len) {\n");
    o.push_str("            out[w] = src[i];\n");
    o.push_str("            w += 1;\n");
    o.push_str("        }\n");
    o.push_str("        i += 1;\n");
    o.push_str("    }\n");
    o.push_str("    return w;\n");
    o.push_str("}\n\n");
    o.push_str("/// logical lila_ decl lines of the (comment-stripped) header: LILA_API\n");
    o.push_str("/// and plain extern-C decls, multi-line spans joined contiguously,\n");
    o.push_str("/// definitions ('{') and `static inline` helpers excluded.\n");
    o.push_str("fn collectDeclLines(src: []const u8, out: [][]const u8) usize {\n");
    o.push_str("    var count: usize = 0;\n");
    o.push_str("    var i: usize = 0;\n");
    o.push_str("    var open_idx: ?usize = null;\n");
    o.push_str("    var open_start: usize = 0;\n");
    o.push_str("    while (i < src.len) {\n");
    o.push_str("        const nl = std.mem.indexOfScalarPos(u8, src, i, '\\n') orelse src.len;\n");
    o.push_str("        const line_start = i;\n");
    o.push_str("        const line = src[i..nl];\n");
    o.push_str("        const next = if (nl < src.len) nl + 1 else src.len;\n");
    o.push_str("        i = next;\n");
    o.push_str("        const t = std.mem.trim(u8, line, \" \\t\");\n");
    o.push_str("        if (t.len == 0) continue;\n");
    o.push_str("        if (std.mem.indexOfScalar(u8, t, '{') != null) continue; // definitions\n");
    o.push_str("        const noise = t[0] == '*' or t[0] == '/' or t[0] == '#' or t[0] == '}';\n");
    o.push_str("        if (open_idx != null) {\n");
    o.push_str("            if (!noise and std.mem.endsWith(u8, t, \";\")) {\n");
    o.push_str("                const idx = open_idx.?;\n");
    o.push_str("                out[idx] = src[open_start..nl];\n");
    o.push_str("                open_idx = null;\n");
    o.push_str("            }\n");
    o.push_str("            continue;\n");
    o.push_str("        }\n");
    o.push_str("        if (noise) continue;\n");
    o.push_str("        if (std.mem.startsWith(u8, t, \"static inline\")) continue; // header helpers\n");
    o.push_str("        if (std.mem.indexOf(u8, t, \"lila_\") == null) continue;\n");
    o.push_str("        if (std.mem.indexOfScalar(u8, t, '(') == null) continue;\n");
    o.push_str("        if (count >= out.len) continue;\n");
    o.push_str("        if (std.mem.endsWith(u8, t, \";\")) {\n");
    o.push_str("            out[count] = src[line_start..nl];\n");
    o.push_str("            count += 1;\n");
    o.push_str("        } else {\n");
    o.push_str("            open_idx = count;\n");
    o.push_str("            open_start = line_start;\n");
    o.push_str("            count += 1; // reserve the slot; the span closes later\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("    if (open_idx) |idx| return idx; // drop an unterminated tail\n");
    o.push_str("    return count;\n");
    o.push_str("}\n\n");

    // ---- the gates ----
    o.push_str("const MIRROR_CAP: usize = 1 << 17; // 128 KiB — both mirrors fit with room\n\n");
    o.push_str("test \"SPEC-9: the export pins held (the comptime block compiled)\" {\n");
    o.push_str("    // the pins above are comptime asserts — importing this file IS the\n");
    o.push_str("    // proof. The walk is the smoke: the registry is non-empty and shaped.\n");
    o.push_str("    var n: usize = 0;\n");
    o.push_str("    for (HOST_INTRINSICS) |hi| {\n");
    o.push_str("        n += 1;\n");
    o.push_str("        try testing.expect(std.mem.startsWith(u8, hi.name, \"lila_\"));\n");
    o.push_str("    }\n");
    o.push_str("    try testing.expectEqual(HOST_ABI_COUNT, n);\n");
    o.push_str("}\n\n");
    o.push_str("test \"SPEC-10: every public intrinsic is declared in lila.h with the pin's arg count\" {\n");
    o.push_str("    var buf: [MIRROR_CAP]u8 = undefined;\n");
    o.push_str("    var clean: [MIRROR_CAP]u8 = undefined;\n");
    o.push_str("    const n = slurp(&[_][]const u8{ \"../../hosting/include/lila.h\", \"../hosting/include/lila.h\", \"hosting/include/lila.h\" }, &buf) orelse return error.LilaHeaderUnreadable;\n");
    o.push_str("    const m = stripComments(buf[0..n], &clean);\n");
    o.push_str("    var lines_buf: [256][]const u8 = undefined;\n");
    o.push_str("    const n_lines = collectDeclLines(clean[0..m], &lines_buf);\n");
    o.push_str("    var fails: usize = 0;\n");
    o.push_str("    for (HOST_INTRINSICS) |hi| {\n");
    o.push_str("        if (!hi.public) continue;\n");
    o.push_str("        var found = false;\n");
    o.push_str("        for (lines_buf[0..n_lines]) |line| {\n");
    o.push_str("            const params = cParams(line, hi.name) orelse continue;\n");
    o.push_str("            found = true;\n");
    o.push_str("            const c_args = argCount(params);\n");
    o.push_str("            const z_args = argCount(pinParams(hi.zig));\n");
    o.push_str("            if (c_args != z_args) {\n");
    o.push_str("                std.debug.print(\"SPEC-10: {s} [spec/render_spec.toml:{d}]: lila.h declares {d} args, the zig pin has {d}\\n  decl: {s}\\n  pin:  {s}\\n\", .{ hi.name, hi.line, c_args, z_args, std.mem.trim(u8, line, \" \\t\"), hi.zig });\n");
    o.push_str("                fails += 1;\n");
    o.push_str("            }\n");
    o.push_str("            break;\n");
    o.push_str("        }\n");
    o.push_str("        if (!found) {\n");
    o.push_str("            std.debug.print(\"SPEC-10: {s} [spec/render_spec.toml:{d}] is public but lila.h has no LILA_API decl\\n\", .{ hi.name, hi.line });\n");
    o.push_str("            fails += 1;\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("    if (fails != 0) return error.HostHeaderDrift;\n");
    o.push_str("}\n\n");
    o.push_str("test \"SPEC-12: every lila.h decl is a public spec intrinsic (header rot is loud)\" {\n");
    o.push_str("    var buf: [MIRROR_CAP]u8 = undefined;\n");
    o.push_str("    var clean: [MIRROR_CAP]u8 = undefined;\n");
    o.push_str("    const n = slurp(&[_][]const u8{ \"../../hosting/include/lila.h\", \"../hosting/include/lila.h\", \"hosting/include/lila.h\" }, &buf) orelse return error.LilaHeaderUnreadable;\n");
    o.push_str("    const m = stripComments(buf[0..n], &clean);\n");
    o.push_str("    var lines_buf: [256][]const u8 = undefined;\n");
    o.push_str("    const n_lines = collectDeclLines(clean[0..m], &lines_buf);\n");
    o.push_str("    var fails: usize = 0;\n");
    o.push_str("    for (lines_buf[0..n_lines]) |line| {\n");
    o.push_str("        const name = hDeclName(line) orelse continue;\n");
    o.push_str("        var known = false;\n");
    o.push_str("        var pub_ = false;\n");
    o.push_str("        for (HOST_INTRINSICS) |hi| {\n");
    o.push_str("            if (std.mem.eql(u8, hi.name, name)) {\n");
    o.push_str("                known = true;\n");
    o.push_str("                pub_ = hi.public;\n");
    o.push_str("                break;\n");
    o.push_str("            }\n");
    o.push_str("        }\n");
    o.push_str("        if (!known or !pub_) {\n");
    o.push_str("            std.debug.print(\"SPEC-12: lila.h declares {s} but the spec has no public row for it\\n\", .{name});\n");
    o.push_str("            fails += 1;\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("    if (fails != 0) return error.HeaderRot;\n");
    o.push_str("}\n\n");
    o.push_str("test \"SPEC-11: the C# mirror is exactly the spec's cs set\" {\n");
    o.push_str("    var buf: [MIRROR_CAP]u8 = undefined;\n");
    o.push_str("    const n = slurp(&[_][]const u8{ \"../../hosting/unity/LilaBridge.cs\", \"../hosting/unity/LilaBridge.cs\", \"hosting/unity/LilaBridge.cs\" }, &buf) orelse return error.BridgeCsUnreadable;\n");
    o.push_str("    const cs = buf[0..n];\n");
    o.push_str("    var fails: usize = 0;\n");
    o.push_str("    // forward: every cs row is DllImport'd\n");
    o.push_str("    for (HOST_INTRINSICS) |hi| {\n");
    o.push_str("        if (!hi.cs) continue;\n");
    o.push_str("        var found = false;\n");
    o.push_str("        var it = std.mem.splitScalar(u8, cs, '\\n');\n");
    o.push_str("        while (it.next()) |line| {\n");
    o.push_str("            const nm = csDeclName(line) orelse continue;\n");
    o.push_str("            if (std.mem.eql(u8, nm, hi.name)) {\n");
    o.push_str("                found = true;\n");
    o.push_str("                break;\n");
    o.push_str("            }\n");
    o.push_str("        }\n");
    o.push_str("        if (!found) {\n");
    o.push_str("            std.debug.print(\"SPEC-11: {s} [spec/render_spec.toml:{d}] is cs-mirrored but LilaBridge.cs has no DllImport\\n\", .{ hi.name, hi.line });\n");
    o.push_str("            fails += 1;\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("    // reverse: every DllImport is a spec cs row\n");
    o.push_str("    var it2 = std.mem.splitScalar(u8, cs, '\\n');\n");
    o.push_str("    while (it2.next()) |line| {\n");
    o.push_str("        const nm = csDeclName(line) orelse continue;\n");
    o.push_str("        var known = false;\n");
    o.push_str("        var cs_ = false;\n");
    o.push_str("        for (HOST_INTRINSICS) |hi| {\n");
    o.push_str("            if (std.mem.eql(u8, hi.name, nm)) {\n");
    o.push_str("                known = true;\n");
    o.push_str("                cs_ = hi.cs;\n");
    o.push_str("                break;\n");
    o.push_str("            }\n");
    o.push_str("        }\n");
    o.push_str("        if (!known or !cs_) {\n");
    o.push_str("            std.debug.print(\"SPEC-11: LilaBridge.cs P/Invokes {s} but the spec has no cs row for it\\n\", .{nm});\n");
    o.push_str("            fails += 1;\n");
    o.push_str("        }\n");
    o.push_str("    }\n");
    o.push_str("    if (fails != 0) return error.CsMirrorDrift;\n");
    o.push_str("}\n");
    o
}

// ---------------------------------------------------------------------------
// write-only-on-change (R1: committed files, no rebuild loops)
// ---------------------------------------------------------------------------

fn write_if_changed(path: &Path, content: &str) -> bool {
    if let Ok(existing) = std::fs::read_to_string(path) {
        if existing == content {
            return false;
        }
    }
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).expect("create gen dir");
    }
    std::fs::write(path, content).unwrap_or_else(|e| panic!("write {}: {}", path.display(), e));
    true
}

fn main() {
    let manifest_dir = std::env::var("CARGO_MANIFEST_DIR").expect("CARGO_MANIFEST_DIR (cargo always sets it)");
    let root = PathBuf::from(&manifest_dir)
        .parent()
        .expect("compiler/'s parent (the engine root)")
        .to_path_buf();
    let spec_path = root.join("spec/render_spec.toml");
    println!("cargo:rerun-if-changed={}", spec_path.display());
    println!("cargo:rerun-if-changed={}", PathBuf::from(&manifest_dir).join("build.rs").display());

    let src = std::fs::read_to_string(&spec_path)
        .unwrap_or_else(|e| panic!("spec/render_spec.toml not readable ({}): the feature manifest IS the build's source of truth", e));

    let entries = match parse_spec(&src) {
        Ok(e) => e,
        Err(pe) => panic!("spec/render_spec.toml:{}: {}", pe.line, pe.msg),
    };
    if let Err(e) = validate(&entries) {
        panic!("{}", e);
    }

    let hash = fnv1a64(canonical(&entries).as_bytes());

    let artifacts: [(PathBuf, String); 6] = [
        (PathBuf::from(&manifest_dir).join("src/gen_spec_registry.rs"), emit_rust_registry(&entries, hash)),
        (PathBuf::from(&manifest_dir).join("src/gen_opcodes.rs"), emit_opcodes_rs(&entries, hash)),
        (PathBuf::from(&manifest_dir).join("src/gen_spec_gates.rs"), emit_rust_gates(&entries, hash)),
        (root.join("runtime/src/gen_spec_registry.zig"), emit_zig_registry(&entries, hash)),
        (root.join("runtime/src/gen_gates.zig"), emit_zig_gates(&entries, hash)),
        (root.join("runtime/src/gen_host_abi.zig"), emit_host_abi_zig(&entries, hash)),
    ];

    let mut changed = 0usize;
    for (path, content) in &artifacts {
        if write_if_changed(path, content) {
            changed += 1;
            println!("cargo:warning=spec synthesis: wrote {} (commit the diff — R1)", path.display());
        }
    }
    if changed == 0 {
        // the steady state: committed artifacts already match the manifest
        if let Ok(out_dir) = std::env::var("OUT_DIR") {
            let _ = std::fs::write(
                PathBuf::from(out_dir).join("spec_synthesis.txt"),
                format!("0 files changed; SPEC_HASH {:#x}\n", hash),
            );
        }
    }

    // Slice 14c-2: static Zig library for `forge ogg --decode` (fixed-point
    // Vorbis decoder in runtime/src/vorbis.zig + vorbis_twiddle.zig).
    let out_dir = PathBuf::from(std::env::var("OUT_DIR").expect("OUT_DIR"));
    for rel in ["runtime/src/vorbis_c.zig", "runtime/src/vorbis.zig", "runtime/src/vorbis_twiddle.zig", "runtime/src/ogg.zig", "runtime/src/engine_config.zig"] {
        let p = root.join(rel);
        println!("cargo:rerun-if-changed={}", p.display());
    }
    let zig = std::env::var("ZIG").ok().filter(|z| !z.is_empty()).unwrap_or_else(|| {
        let cand = PathBuf::from(std::env::var("HOME").unwrap_or_default()).join(".local/zig/zig");
        if cand.exists() { cand.display().to_string() } else { "zig".to_string() }
    });
    let lib = out_dir.join("libvorbis_fixed.a");
    let status = std::process::Command::new(&zig)
        .arg("build-lib")
        .arg(root.join("runtime/src/vorbis_c.zig"))
        .arg("-O").arg("ReleaseFast")
        .arg("-fPIC")
        .arg(format!("-femit-bin={}", lib.display()))
        .output()
        .unwrap_or_else(|e| panic!("cannot run zig '{}': {}", zig, e));
    if !status.status.success() {
        panic!("zig build-lib failed:\n{}\n{}", String::from_utf8_lossy(&status.stdout), String::from_utf8_lossy(&status.stderr));
    }
    println!("cargo:rustc-link-search=native={}", out_dir.display());
    println!("cargo:rustc-link-lib=static=vorbis_fixed");

    // Slice 14d-1: static Zig library for `forge opus --info` and `opus_file`
    // bake validation (Opus header/TOC parser in runtime/src/opus.zig, reusing
    // runtime/src/ogg.zig).
    for rel in ["runtime/src/opus_c.zig", "runtime/src/opus.zig", "runtime/src/ogg.zig", "runtime/src/engine_config.zig"] {
        let p = root.join(rel);
        println!("cargo:rerun-if-changed={}", p.display());
    }
    let opus_lib = out_dir.join("libopus_parse.a");
    let opus_status = std::process::Command::new(&zig)
        .arg("build-lib")
        .arg(root.join("runtime/src/opus_c.zig"))
        .arg("-O").arg("ReleaseFast")
        .arg("-fPIC")
        .arg(format!("-femit-bin={}", opus_lib.display()))
        .output()
        .unwrap_or_else(|e| panic!("cannot run zig '{}': {}", zig, e));
    if !opus_status.status.success() {
        panic!("zig build-lib (opus) failed:\n{}\n{}", String::from_utf8_lossy(&opus_status.stdout), String::from_utf8_lossy(&opus_status.stderr));
    }
    println!("cargo:rustc-link-lib=static=opus_parse");
}
