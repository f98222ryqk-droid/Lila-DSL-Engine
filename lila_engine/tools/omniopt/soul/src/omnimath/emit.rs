//! OmniMath·emit — code generation from staged programs (the Rust port of
//! `emit.py`).
//!
//! Zig is the primary target (MOSAIC is Zig; the emitted code uses only
//! the strict-op contract: + - * / @sqrt @abs @min @max @copysign and
//! if/else selects under @setFloatMode(.strict)).  GLSL and C99 targets
//! are included for the "other stuff" audience.
//!
//! Port note: the Python `emit_flat` emitted `const x = …;` declarations
//! for GLSL/C (untypeable, and never compiled by any of its gates — only
//! the Zig path was).  The Rust port emits type-correct declarations
//! (`float x = …;`) because gate 3 here actually compiles the C99 output
//! (zig 0.17 is unavailable in this environment; gcc -O2 with
//! FP_CONTRACT OFF is the same bit-strictness experiment).

use super::ast::*;
use super::ast::Let;
use super::passes::Staged;

fn emit_clit(v: f64) -> Result<String, String> {
    if v.is_nan() {
        return Err("NaN constant in emission".into());
    }
    if v == f64::INFINITY {
        return Ok("1.0 / 0.0".into());
    }
    if v == f64::NEG_INFINITY {
        return Ok("-1.0 / 0.0".into());
    }
    let s = super::ast::py_repr(v);
    if s.contains('.') || s.contains('e') || s.contains('E') {
        Ok(s)
    } else {
        Ok(s + ".0")
    }
}

#[derive(Clone, Copy, PartialEq)]
pub enum Lang {
    Zig,
    Glsl,
    C,
}

impl Lang {
    pub fn parse(s: &str) -> Option<Lang> {
        match s {
            "zig" => Some(Lang::Zig),
            "glsl" => Some(Lang::Glsl),
            "c" => Some(Lang::C),
            _ => None,
        }
    }
}

struct E<'a> {
    lang: Lang,
    stage_refs: &'a HashMap2,
}

/// var name → "pr" | "px" (which stage struct supplies it)
type HashMap2 = std::collections::HashMap<String, String>;

impl<'a> E<'a> {
    fn e(&self, n: &Node) -> Result<String, String> {
        match n {
            Node::Const(bits) => {
                let lit = emit_clit(f32::from_bits(*bits) as f64)?;
                if self.lang == Lang::Zig {
                    Ok(format!("@as(f32, {})", lit)) // peer-type resolution: keep f32
                } else {
                    Ok(lit)
                }
            }
            Node::Var(name) => {
                if let Some(r) = self.stage_refs.get(name) {
                    return Ok(format!("{}.{}", r, name));
                }
                Ok(name.clone())
            }
            Node::Bin(op, a, b) => match op {
                BinOp::Min | BinOp::Max => {
                    let f = match self.lang {
                        Lang::Zig => format!("@{}", op.as_str()),
                        Lang::Glsl => op.as_str().to_string(),
                        Lang::C => format!("f{}f", op.as_str()),
                    };
                    Ok(format!("{}({}, {})", f, self.e(a)?, self.e(b)?))
                }
                BinOp::Copysign => {
                    if self.lang == Lang::Zig {
                        return Ok(format!(
                            "std.math.copysign({}, {})",
                            self.e(a)?,
                            self.e(b)?
                        ));
                    }
                    if self.lang == Lang::C {
                        return Ok(format!(
                            "copysignf({}, {})",
                            self.e(a)?,
                            self.e(b)?
                        ));
                    }
                    // GLSL: rebuild the sign bit exactly
                    let (a, b) = (self.e(a)?, self.e(b)?);
                    Ok(format!(
                        "uintBitsToFloat(floatBitsToUint({}) | (floatBitsToUint({}) & 0x80000000u))",
                        a, b
                    ))
                }
                _ => Ok(format!("({} {} {})", self.e(a)?, op.as_str(), self.e(b)?)),
            },
            Node::Fma(x, y, z) => match self.lang {
                Lang::C => Ok(format!(
                    "fmaf({}, {}, {})",
                    self.e(x)?,
                    self.e(y)?,
                    self.e(z)?
                )),
                Lang::Zig => Ok(format!(
                    "@fma({}, {}, {})",
                    self.e(x)?,
                    self.e(y)?,
                    self.e(z)?
                )),
                Lang::Glsl => Ok(format!(
                    "({} * {} + {})",
                    self.e(x)?,
                    self.e(y)?,
                    self.e(z)?
                )),
            },
            Node::Un(op, a) => match op {
                UnOp::Sqrt => {
                    let f = match self.lang {
                        Lang::Zig => "@sqrt",
                        Lang::Glsl => "sqrt",
                        Lang::C => "sqrtf",
                    };
                    Ok(format!("{}({})", f, self.e(a)?))
                }
                UnOp::Abs => {
                    let f = match self.lang {
                        Lang::Zig => "@abs",
                        Lang::Glsl => "abs",
                        Lang::C => "fabsf",
                    };
                    Ok(format!("{}({})", f, self.e(a)?))
                }
                UnOp::Neg => Ok(format!("(-{})", self.e(a)?)),
            },
            Node::Cmp(op, a, b) => {
                Ok(format!("({} {} {})", self.e(a)?, op.as_str(), self.e(b)?))
            }
            Node::And(a, b) => {
                let op = match self.lang {
                    Lang::Zig => "and",
                    _ => "&&",
                };
                Ok(format!("({} {} {})", self.e(a)?, op, self.e(b)?))
            }
            Node::Or(a, b) => {
                let op = match self.lang {
                    Lang::Zig => "or",
                    _ => "||",
                };
                Ok(format!("({} {} {})", self.e(a)?, op, self.e(b)?))
            }
            Node::Sel(c, t, e) => {
                if self.lang == Lang::Zig {
                    Ok(format!(
                        "(if ({}) {} else {})",
                        self.e(c)?,
                        self.e(t)?,
                        self.e(e)?
                    ))
                } else {
                    Ok(format!(
                        "({} ? {} : {})",
                        self.e(c)?,
                        self.e(t)?,
                        self.e(e)?
                    ))
                }
            }
        }
    }
}

fn decl(lang: Lang, name: &str, rhs: &str) -> String {
    match lang {
        Lang::Zig => format!("const {} = {};", name, rhs),
        _ => format!("float {} = {};", name, rhs),
    }
}

fn body(
    lets: &[Let],
    ret: &Node,
    lang: Lang,
    indent: &str,
    stage_refs: Option<&HashMap2>,
) -> Result<Vec<String>, String> {
    let empty = HashMap2::new();
    let refs = stage_refs.unwrap_or(&empty);
    let em = E { lang, stage_refs: refs };
    let mut lines = Vec::new();
    for l in lets {
        lines.push(format!(
            "{}{}",
            indent,
            decl(lang, &l.name, &em.e(&l.expr)?)
        ));
    }
    lines.push(format!("{}return {};", indent, em.e(ret)?));
    Ok(lines)
}

fn free_of(lets: &[Let]) -> std::collections::BTreeSet<String> {
    let mut free = std::collections::BTreeSet::new();
    fn walk(n: &Node, free: &mut std::collections::BTreeSet<String>) {
        if let Node::Var(v) = n {
            free.insert(v.clone());
        }
        for k in n.kids() {
            walk(k, free);
        }
    }
    for l in lets {
        walk(&l.expr, &mut free);
    }
    for l in lets {
        free.remove(&l.name);
    }
    free
}

fn free_of_node(n: &Node) -> std::collections::BTreeSet<String> {
    let mut free = std::collections::BTreeSet::new();
    fn walk(x: &Node, free: &mut std::collections::BTreeSet<String>) {
        if let Node::Var(v) = x {
            free.insert(v.clone());
        }
        for k in x.kids() {
            walk(k, free);
        }
    }
    walk(n, &mut free);
    free
}

/// the call plan: arg lists the harness mirrors
pub struct Plan {
    pub prep_args: Vec<String>,
    pub pix_args: Vec<String>,
    pub kernel_args: Vec<String>,
    pub has_prep: bool,
    pub has_pix: bool,
    pub prep_outs: Vec<String>,
    pub pix_outs: Vec<String>,
}

fn zig_stage(
    fn_name: &str,
    params: &str,
    lets: &[Let],
    outs: &[String],
    stage_refs: Option<&HashMap2>,
) -> Result<String, String> {
    let empty = HashMap2::new();
    let refs = stage_refs.unwrap_or(&empty);
    let em = E { lang: Lang::Zig, stage_refs: refs };
    let mut out = Vec::new();
    out.push("@setFloatMode(.strict);".to_string());
    for l in lets {
        out.push(format!("const {} = {};", l.name, em.e(&l.expr)?));
    }
    let ret = format!(
        "return .{{ {} }};",
        outs.iter().map(|v| format!(".{} = {}", v, v)).collect::<Vec<_>>().join(", ")
    );
    Ok(format!(
        "pub fn {}({}) struct {{ {} }} {{\n{}\n{}\n}}\n",
        fn_name,
        params,
        outs.iter().map(|v| format!("{}: f32", v)).collect::<Vec<_>>().join(", "),
        out.join("\n"),
        ret
    ))
}

/// Three functions: <name>_prep (per frame+prim), <name>_pix (per pixel)
/// and <name> (per pixel-prim visit).  Prep/pixel results travel in
/// anonymous structs; the kernel takes them plus its own-stage inputs.
/// Every float op stays inside MOSAIC's strict-op contract.
/// Returns (source, plan).
pub fn plan_staged(
    sg: &Staged,
    name: &str,
    frame_inputs: &[String],
    pixel_inputs: &[String],
    lang: Lang,
) -> Result<(String, Plan), String> {
    if lang != Lang::Zig {
        return Ok((emit_flat(sg, name, frame_inputs, pixel_inputs, lang)?, Plan {
            prep_args: vec![],
            pix_args: vec![],
            kernel_args: vec![],
            has_prep: false,
            has_pix: false,
            prep_outs: vec![],
            pix_outs: vec![],
        }));
    }

    let prep_outs: Vec<String> = sg.prep.iter().map(|l| l.name.clone()).collect();
    let pix_outs: Vec<String> = sg.pixel.iter().map(|l| l.name.clone()).collect();

    let mut out: Vec<String> = Vec::new();
    let fi: std::collections::HashSet<&String> = frame_inputs.iter().collect();
    let pi: std::collections::HashSet<&String> = pixel_inputs.iter().collect();
    let prep_args: Vec<String> = if sg.prep.is_empty() {
        vec![]
    } else {
        free_of(&sg.prep).into_iter().filter(|v| fi.contains(v)).collect()
    };
    let pix_args: Vec<String> = if sg.pixel.is_empty() {
        vec![]
    } else {
        free_of(&sg.pixel).into_iter().filter(|v| pi.contains(v)).collect()
    };
    if !sg.prep.is_empty() {
        let params = prep_args.iter().map(|v| format!("{}: f32", v)).collect::<Vec<_>>().join(", ");
        out.push(zig_stage(&format!("{}_prep", name), &params, &sg.prep, &prep_outs, None)?);
    }
    if !sg.pixel.is_empty() {
        let params = pix_args.iter().map(|v| format!("{}: f32", v)).collect::<Vec<_>>().join(", ");
        out.push(zig_stage(&format!("{}_pix", name), &params, &sg.pixel, &pix_outs, None)?);
    }

    // the kernel body: its own lets are locals; prep/pixel outputs arrive
    // via the pr/px structs; everything else is a plain parameter
    let mut stage_refs = HashMap2::new();
    for v in &prep_outs {
        stage_refs.insert(v.clone(), "pr".to_string());
    }
    for v in &pix_outs {
        stage_refs.insert(v.clone(), "px".to_string());
    }
    let mut ker_free = free_of(&sg.kernel);
    ker_free.extend(free_of_node(&sg.ret));
    let kernel_let_names: std::collections::HashSet<&String> =
        sg.kernel.iter().map(|l| &l.name).collect();
    let stage_inputs: Vec<String> = ker_free
        .into_iter()
        .filter(|v| {
            !prep_outs.contains(v) && !pix_outs.contains(v) && !kernel_let_names.contains(v)
        })
        .collect();
    let mut ker_params: Vec<String> = Vec::new();
    if !sg.prep.is_empty() {
        ker_params.push("pr: anytype".to_string());
    }
    if !sg.pixel.is_empty() {
        ker_params.push("px: anytype".to_string());
    }
    ker_params.extend(stage_inputs.iter().map(|v| format!("{}: f32", v)));
    let mut lines =
        body(&sg.kernel, &sg.ret, Lang::Zig, "    ", Some(&stage_refs))?;
    lines.insert(0, "    @setFloatMode(.strict);".to_string());
    out.push(format!(
        "pub fn {}({}) f32 {{\n{}\n}}\n",
        name,
        ker_params.join(", "),
        lines.join("\n")
    ));
    let plan = Plan {
        prep_args,
        pix_args,
        kernel_args: stage_inputs,
        has_prep: !sg.prep.is_empty(),
        has_pix: !sg.pixel.is_empty(),
        prep_outs,
        pix_outs,
    };
    Ok((out.join("\n"), plan))
}

pub fn emit_staged(
    sg: &Staged,
    name: &str,
    frame_inputs: &[String],
    pixel_inputs: &[String],
    lang: Lang,
) -> Result<String, String> {
    plan_staged(sg, name, frame_inputs, pixel_inputs, lang).map(|(s, _)| s)
}

/// One flat function (prep/pixel inlined as lets) for GLSL/C quick use.
pub fn emit_flat(
    sg: &Staged,
    name: &str,
    frame_inputs: &[String],
    pixel_inputs: &[String],
    lang: Lang,
) -> Result<String, String> {
    let mut lets: Vec<Let> = Vec::new();
    lets.extend(sg.prep.iter().cloned());
    lets.extend(sg.pixel.iter().cloned());
    lets.extend(sg.kernel.iter().cloned());
    let params = frame_inputs
        .iter()
        .chain(pixel_inputs.iter())
        .map(|v| format!("float {}", v))
        .collect::<Vec<_>>()
        .join(", ");
    let lines = body(&lets, &sg.ret, lang, "    ", None)?;
    Ok(format!("float {}({}) {{\n{}\n}}\n", name, params, lines.join("\n")))
}
