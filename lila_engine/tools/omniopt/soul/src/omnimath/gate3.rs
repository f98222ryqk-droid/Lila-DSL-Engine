//! OmniMath·gate3 — the emitted code is COMPILED and bit-compared against
//! the staged reference over a deterministic MT19937 ray stream (the Rust
//! port of `gate3_zig.py`).
//!
//! The strongest "same output" check in the tool: the actual code the
//! tool hands to the engine, compiled by a real compiler (strict float
//! semantics), must produce the exact IEEE-754 binary32 bit patterns the
//! verifier measured on the evaluator side.
//!
//! Port note: the Python gate compiled emitted ZIG (Zig 0.17 via the
//! ziglang wheel).  This environment has no Zig; it has gcc 14.  The
//! emitted C99 backend is exercised instead — same experiment, same
//! strictness contract (float ops, FP_CONTRACT OFF, no fast-math), same
//! seed (305419896) and the same 8000-ray-per-kernel stream.  The Python
//! harness computed the derived prep consts (oc2/rb2/t_base) with strict
//! f32 ops; the C harness does the identical thing (plain float ops).

use super::corpus::KernelSpec;
use super::eval::eval_staged;
use super::f32 as F;
use super::passes::optimize;

/// the Python/Zig harness's mulberry-style PRNG, exactly:
///   state += 0x6D2B79F5; t = state;
///   t = (t ^ (t>>15)) * (t|1);  t ^= t + ((t ^ (t>>7)) * (t|61));
///   t ^= t >> 14
pub struct Mb32 {
    pub state: u32,
}

impl Mb32 {
    pub fn new(seed: u32) -> Mb32 {
        Mb32 { state: seed }
    }

    /// the raw u32 (the harness maps u/2^32 through f32 ops afterwards)
    pub fn next_u32(&mut self) -> u32 {
        self.state = self.state.wrapping_add(0x6D2B_79F5);
        let mut t = self.state;
        t = (t ^ (t >> 15)).wrapping_mul(t | 1);
        t ^= t.wrapping_add((t ^ (t >> 7)).wrapping_mul(t | 61));
        t ^= t >> 14;
        t
    }
}

pub const SEED: u32 = 305419896;
pub const N: usize = 8000;
const GATE3_KERNELS: [&str; 5] = ["ellipsoid", "capsule", "glow", "cylinder", "reject"];

pub struct Gate3Report {
    pub lines: Vec<String>,
    pub pass: bool,
}

/// build the C harness: PRNG + the kernel source + a main() that draws
/// the same random stream the Rust reference draws, maps the inputs with
/// float ops, calls the emitted flat function, prints the bit pattern
fn build_harness(
    spec: &KernelSpec,
    inputs: &[String],
    derived_used: &[String],
    src: &str,
) -> String {
    let mut s = String::new();
    s.push_str("#include <stdio.h>\n#include <string.h>\n#include <math.h>\n");
    s.push_str("#pragma STDC FP_CONTRACT OFF\n\n");
    s.push_str("static unsigned int g_state;\n");
    s.push_str("static unsigned int mb32(void) {\n");
    s.push_str("    g_state += 0x6D2B79F5u;\n");
    s.push_str("    unsigned int t = g_state;\n");
    // single expressions — both t occurrences read the PRE-step value
    // (the Python/Zig harness computes exactly this)
    s.push_str("    t = (t ^ (t >> 15)) * (t | 1u);\n");
    s.push_str("    t ^= t + (t ^ (t >> 7)) * (t | 61u);\n");
    s.push_str("    t = t ^ (t >> 14);\n");
    s.push_str("    return t;\n}\n\n");
    s.push_str(src);
    s.push_str("\nint main(void) {\n");
    s.push_str(&format!("    g_state = {}u;\n", SEED));
    s.push_str(&format!("    for (int i = 0; i < {}; i++) {{\n", N));

    // frame vars: draw u when lo != hi, map with float ops
    for (name, lo, hi) in spec.frame_vars {
        // NOTE: drawn for ALL frame vars (incl _rb) — the reference draws
        // for _rb too; only the derived consts consume its value
        if *lo == *hi {
            s.push_str(&format!(
                "        float v_{} = {};\n",
                name,
                super::ast::py_repr(F::f32_round(*lo))
            ));
        } else {
            let span = F::f32_round(*hi - *lo);
            s.push_str(&format!(
                "        float sp_{} = {};\n",
                name,
                super::ast::py_repr(span)
            ));
            s.push_str(&format!(
                "        float v_{} = (mb32() / 4294967296.0f) * sp_{} + {};\n",
                name,
                name,
                super::ast::py_repr(F::f32_round(*lo))
            ));
        }
    }
    // derived prep consts — strict float ops, the C mirror of
    // corpus::derive_frame (only what the program references)
    for d in derived_used {
        match d.as_str() {
            "oc2" => s.push_str(
                "        float d_oc2 = (v_ocx * v_ocx + v_ocy * v_ocy) + v_ocz * v_ocz;\n",
            ),
            "rb2" => s.push_str("        float d_rb2 = v__rb * v__rb;\n"),
            "t_base" => s.push_str("        float d_t_base = sqrtf(d_oc2) - v__rb;\n"),
            _ => {}
        }
    }
    // pixel vars: sorted by name (the reference draws in that order too)
    let mut pix_sorted: Vec<(&str, f64, f64)> =
        spec.pixel_vars.iter().map(|(v, lo, hi)| (*v, *lo, *hi)).collect();
    pix_sorted.sort_by(|a, b| a.0.cmp(b.0));
    for (name, lo, hi) in &pix_sorted {
        if *lo == *hi {
            s.push_str(&format!(
                "        float v_{} = {};\n",
                name,
                super::ast::py_repr(F::f32_round(*lo))
            ));
        } else {
            let span = F::f32_round(*hi - *lo);
            s.push_str(&format!(
                "        float psp_{} = {};\n",
                name,
                super::ast::py_repr(span)
            ));
            s.push_str(&format!(
                "        float v_{} = (mb32() / 4294967296.0f) * psp_{} + {};\n",
                name,
                name,
                super::ast::py_repr(F::f32_round(*lo))
            ));
        }
    }
    // the call: every input, in the emitted parameter order
    let call_args: Vec<String> = inputs
        .iter()
        .map(|v| {
            if derived_used.contains(v) {
                format!("d_{}", v)
            } else {
                format!("v_{}", v)
            }
        })
        .collect();
    s.push_str(&format!(
        "        float r = {}({});\n",
        spec.name,
        call_args.join(", ")
    ));
    s.push_str("        unsigned int b; memcpy(&b, &r, 4);\n");
    s.push_str("        printf(\"%08x\\n\", b);\n");
    s.push_str("    }\n");
    s.push_str("    return 0;\n}\n");
    s
}

/// one f32-op input draw: w·span + lo in float arithmetic (the exact
/// two-rounding sequence the C harness performs)
fn draw(lo: f64, hi: f64, u: f64) -> f64 {
    let w = F::f32_round(u / 4294967296.0);
    let span = F::f32_round(hi - lo);
    F::f32_round(F::f32_round(F::mul(w, span)) + F::f32_round(lo))
}

/// run gate 3 across the kernel list
pub fn run() -> Result<Gate3Report, String> {
    let cc = ["cc", "gcc", "clang"]
        .iter()
        .find(|c| {
            std::process::Command::new(c)
                .arg("--version")
                .output()
                .map(|o| o.status.success())
                .unwrap_or(false)
        })
        .ok_or("no C compiler (cc/gcc/clang) found — gate 3 cannot run")?
        .to_string();

    let outdir = "/tmp/omnimath-gate3-c";
    std::fs::create_dir_all(outdir).map_err(|e| e.to_string())?;

    let mut report = Gate3Report { lines: Vec::new(), pass: true };
    for name in GATE3_KERNELS {
        let spec = super::corpus::kernel_by_name(name)
            .ok_or_else(|| format!("unknown kernel {name}"))?;
        let p = super::parser::parse_program(spec.source)?;
        let domains = super::corpus::domains_for(&spec);
        let stages = super::corpus::stage_map(spec.frame_vars, spec.pixel_vars);
        let sg = optimize(&p, &domains, &stages);

        // the flat C emission's parameters: frame inputs (minus _rb),
        // the derived consts the program references, the pixel inputs
        let free = p.free_vars();
        let frame_inputs: Vec<String> = spec
            .frame_vars
            .iter()
            .filter(|(v, _, _)| *v != "_rb")
            .map(|(v, _, _)| v.to_string())
            .collect();
        let derived_used: Vec<String> = ["oc2", "rb2", "t_base"]
            .iter()
            .filter(|d| free.contains(**d))
            .map(|d| d.to_string())
            .collect();
        let pixel_inputs: Vec<String> =
            spec.pixel_vars.iter().map(|(v, _, _)| v.to_string()).collect();
        let mut inputs = frame_inputs.clone();
        inputs.extend(derived_used.iter().cloned());
        inputs.extend(pixel_inputs.iter().cloned());
        let src = super::emit::emit_flat(&sg, spec.name, &inputs, &[], super::emit::Lang::C)?;
        let harness = build_harness(&spec, &inputs, &derived_used, &src);

        let cpath = format!("{}/harness_{}.c", outdir, name);
        std::fs::write(&cpath, &harness).map_err(|e| e.to_string())?;
        let epath = format!("{}/h_{}", outdir, name);
        let ccok = std::process::Command::new(&cc)
            .args(["-O2", "-std=c99", "-fno-fast-math", &cpath, "-lm", "-o", &epath])
            .output()
            .map_err(|e| e.to_string())?;
        if !ccok.status.success() {
            report.pass = false;
            report.lines.push(format!(
                "[{}] C COMPILE FAIL:\n{}",
                name,
                String::from_utf8_lossy(&ccok.stderr)
            ));
            continue;
        }
        let run = std::process::Command::new(&epath)
            .output()
            .map_err(|e| e.to_string())?;
        if !run.status.success() {
            report.pass = false;
            report.lines.push(format!(
                "[{}] C RUN FAIL: {}",
                name,
                String::from_utf8_lossy(&run.stderr)
            ));
            continue;
        }
        let c_bits = String::from_utf8_lossy(&run.stdout);
        let c_lines: Vec<&str> = c_bits.trim().lines().collect();
        if c_lines.len() != N {
            report.pass = false;
            report.lines.push(format!(
                "[{}] unexpected output length {} (want {})",
                name,
                c_lines.len(),
                N
            ));
            continue;
        }

        // the reference side: staged evaluator over the identical stream
        let mut prng = Mb32::new(SEED);
        let mut mism = 0usize;
        for i in 0..N {
            let mut fe = super::eval::Env::new();
            for (v, lo, hi) in spec.frame_vars {
                let val = if *lo == *hi {
                    *lo
                } else {
                    draw(*lo, *hi, prng.next_u32() as f64)
                };
                fe.insert(v.to_string(), val);
            }
            (spec.derived)(&mut fe);
            let mut pix_sorted: Vec<(&str, f64, f64)> =
                spec.pixel_vars.iter().map(|(v, lo, hi)| (*v, *lo, *hi)).collect();
            pix_sorted.sort_by(|a, b| a.0.cmp(b.0));
            let mut pe = super::eval::Env::new();
            for (v, lo, hi) in &pix_sorted {
                let val = if *lo == *hi {
                    *lo
                } else {
                    draw(*lo, *hi, prng.next_u32() as f64)
                };
                pe.insert(v.to_string(), val);
            }
            let want = eval_staged(&sg.prep, &sg.pixel, &sg.kernel, &sg.ret, &fe, &pe);
            let got = format!("{:08x}", F::bits(want));
            if c_lines[i] != got {
                mism += 1;
                if mism <= 3 {
                    report.lines.push(format!(
                        "[{}] MISMATCH at {}: c {} vs rust {}",
                        name, i, c_lines[i], got
                    ));
                }
            }
        }
        let ok = mism == 0;
        report.pass = report.pass && ok;
        report.lines.push(format!(
            "[{}] c99-vs-rust over {} rays: {}",
            name,
            N,
            if ok { "BIT-IDENTICAL".to_string() } else { format!("{} MISMATCHES", mism) }
        ));
    }
    Ok(report)
}
