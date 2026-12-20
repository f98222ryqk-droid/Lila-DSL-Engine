//! SOUL v2 — the hybrid superoptimizer of the OMNI cascade (library root).
//!
//!   Tier 1 · generic axiom e-graph (egglog saturation, ~30 axioms)
//!   Tier 4 · exhaustive enumeration for tiny blocks
//!   Tier 2b · CEGIS — counterexample-guided synthesis: the solver
//!             proposes from the grammar, the oracle's divergences feed
//!             back as constraints (the 2026 endgame move)
//!   Tier 2 · deterministic stochastic search (the beyond-grammar walk)
//!   Tier 3 · rule induction — validated learned rules feed back as axioms
//!   Phase 0 · divergence log — where the rules leave cost on the table
//!
//! Every rewrite leaves with a proof: a derivable axiom CHAIN (preferred)
//! or a WITNESS certificate (the fixed oracle tuple set), both re-validated
//! by the TS prover — the engine is never trusted.
//!
//! v2.35 — the LIBRARY root. The crate grew a second consumer (the wasm
//! web demo, `--features gpu` on wasm32): the module tree, the wasm
//! polling plane, the job parser and the human proof formatter moved
//! here from main.rs so the bin (the CLI) and the wasm demo share ONE
//! engine. The CLI surface is unchanged — same flags, same exits.

pub mod wasmtime;
pub mod affine;
pub mod axioms;
pub mod bits;
pub mod clean_synth;
pub mod spec_extract;
pub mod cegis;
pub mod divergence;
pub mod divrem;
pub mod eggcore;
pub mod engine;
pub mod fxhash;
pub mod genesis;
pub mod gpuoracle;
#[cfg(feature = "gpu")]
pub mod gpuimpl;
pub mod enumerate;
pub mod discover;
pub mod gfx;
pub mod tile_kernel;
pub mod ir_parse;
pub mod crosslane;
pub mod gfxgate;
pub mod gfxkernels;
pub mod gfxsynth;
pub mod gfxcache;
pub mod soulcascade;
pub mod cones;
pub mod ifconv;
pub mod sdfsur;
pub mod meshlet;
pub mod simdv;
pub mod aaastack;
pub mod wgsl_compute;
pub mod perceptual;
pub mod volume;
pub mod purefield;
pub mod universal;
pub mod target;
pub mod resynth;
pub mod slicer;
pub mod tile_lifter;
pub mod shader_bridge;
// v2.39 — OmniMath: the strict-IEEE-f32 source-to-source optimizer
// (the omnimath-v1 tool ported to Rust, zero-dependency, gate-verified)
pub mod omnimath;
// v2.40 — SPECFRONT: the from-scratch front door. A strict SemanticSpec
// JSON (what an untrusted tiny model is ALLOWED to emit) in; a
// synthesized + example-verified program out. Malformed/contradictory
// specs die at the boundary — zero synthesis cycles spent. Nothing
// statistical ever enters the trusted core.
pub mod specfront;
// v2.41 — IDIOMS: the recognized-idioms tier (popcount, parity,
// byteswap, bit-reverse, avg/min/max/absdiff as width-parameterized
// macro candidates, oracle-verified against the spec's examples)
pub mod idioms;
pub mod induce;
pub mod job;
pub mod json;
pub mod latency;
pub mod lift;
pub mod oracle;
pub mod proof;
pub mod stochastic;
pub mod synergy;
pub mod vdpterm;
pub mod zipin;
#[cfg(all(target_arch = "wasm32", feature = "gpu"))]
pub mod web;
#[cfg(all(target_arch = "wasm32", feature = "gpu"))]
pub mod workbench;

use job::{BlockInput, Job, Node, RootInput};

pub use cegis::CegisOutcome;
pub use engine::run_job;
pub use job::SoulOutput;

/* ------------------------------------------------------------------ */
/* v2.34 — the WASM plane (wasm32-unknown-unknown, no wasm-bindgen:    */
/* the crate is zero-dependency by contract)                           */
/* ------------------------------------------------------------------ */

/// v2.34 WASM plane — THE POLLING CONTRACT (no callbacks).
///
/// History: the first cut installed a JS callback (fn ptr stored in a
/// static), but the Rust fn-pointer round-trip through a table index
/// does not survive the toolchain (install stored it, probe read it
/// back, the transmuted call still trapped: "null function or
/// signature mismatch"). The polling plane removes the problem class
/// entirely: the engine writes the result into module-owned cells and
/// JS reads it out — no function references ever cross the boundary.
///
/// Contract (all exports wasm32-only):
///   soul_run_job(job_ptr, mode)  — run; the result lands in the cells
///   soul_result_ptr()/len()      — the NUL-terminated result JSON
///   soul_status_ptr()            — the NUL-terminated status string
///   soul_probe() -> 2            — protocol version (2 = polling)
///
/// The cells are static mut Vec<u8>s written once per run and read by
/// the accessors. Single-threaded wasm: no tearing, no atomics needed.
///
/// v2.35: the exports live in the LIBRARY (the crate root is what
/// wasm-bindgen/wasm-pack processes); the v2.34 bin-only plane moved
/// here byte-for-byte. Protocol 2 (polling) stays — the gpu demo's
/// Rust UI (web.rs) reads these cells through the same boundary, so
/// there is exactly ONE wasm contract, not two.
#[cfg(target_arch = "wasm32")]
pub static mut WASM_RESULT: Vec<u8> = Vec::new();

#[cfg(target_arch = "wasm32")]
pub static mut WASM_STATUS: Vec<u8> = Vec::new();

#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub unsafe extern "C" fn soul_result_ptr() -> *const u8 {
    WASM_RESULT.as_ptr()
}

#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub unsafe extern "C" fn soul_status_ptr() -> *const u8 {
    WASM_STATUS.as_ptr()
}

#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub unsafe extern "C" fn soul_probe() -> u32 {
    2 // protocol 2 = the polling plane
}

/// the browser demo's REAL entry — exported as `soul_run_job`. Takes a
/// NUL-terminated job JSON (the exact CLI contract, including the
/// pipelines/lift plane and the clean-synth flag pre-set via the mode
/// word), runs the FULL engine (all tiers, all gates), and returns the
/// result through the polling cells as two C strings (result JSON,
/// status). Determinism: the engine is seeded by the job itself — same
/// input, byte-identical output.
#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub unsafe extern "C" fn soul_run_job(job_ptr: *const u8, mode: u32) {
    // mode: 0 = classic, 1 = clean-synth, 2 = alien (implies clean-synth)
    match mode {
        1 => engine::set_clean_synth(true),
        2 => {
            engine::set_clean_synth(true);
            engine::set_alien_mode(true);
        }
        _ => {}
    }
    let text = if job_ptr.is_null() {
        String::new()
    } else {
        let mut len = 0usize;
        let mut p = job_ptr;
        while *p != 0 {
            len += 1;
            p = p.add(1);
        }
        String::from_utf8_lossy(std::slice::from_raw_parts(job_ptr, len)).into_owned()
    };
    let result = match std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        match parse_job(&text) {
            Ok(job) => {
                let out = engine::run_job(&job);
                let status = out.status.clone();
                (json::to_string_pretty(&out), status)
            }
            Err(e) => (format!("{{\"parseError\": \"{}\"}}", e.replace('"', "'")), "error".to_string()),
        }
    })) {
        Ok(r) => r,
        Err(_) => (
            "{\"panic\": \"engine panicked — see the browser console for the panic payload\"}".to_string(),
            "panic".to_string(),
        ),
    };
    // the polling cell: NUL-terminated JSON + status for the accessors.
    // len EXCLUDES the NUL (the JS side reads [ptr, ptr+len) then stops
    // at the NUL if it reads one extra byte)
    let mut jb = result.0.into_bytes();
    jb.push(0);
    WASM_RESULT = jb;
    let mut sb = result.1.into_bytes();
    sb.push(0);
    WASM_STATUS = sb;
}

/// protocol accessor — the result JSON's byte length, NUL excluded
#[cfg(target_arch = "wasm32")]
#[no_mangle]
pub unsafe extern "C" fn soul_result_len() -> u32 {
    WASM_RESULT.len().saturating_sub(1) as u32
}

/// OMNIJSON — parse + schema-decode the job document (json.rs scanner +
/// job.rs codecs). Errors carry the byte offset and the key path:
/// `blocks[2].roots[0].tree.op: unknown op 'sh1' (at byte 4023)`.
pub fn parse_job(text: &str) -> Result<Job, String> {
    let v = json::parse(text).map_err(|e| e.to_string())?;
    let mut p = json::Path::new();
    Job::decode(&v, &mut p).map_err(|e| e.to_string())
}

/// stdin-or-file read (the CLI's --job - contract)
pub fn read_input(path: &str) -> Result<String, String> {
    use std::io::Read;
    if path == "-" {
        let mut s = String::new();
        std::io::stdin()
            .read_to_string(&mut s)
            .map_err(|e| format!("stdin: {}", e))?;
        Ok(s)
    } else {
        std::fs::read_to_string(path).map_err(|e| format!("{}: {}", path, e))
    }
}

/// stdout-or-file write (the CLI's --out - contract)
pub fn write_output(path: &str, text: &str) -> Result<(), String> {
    if path == "-" {
        print!("{}", text);
        Ok(())
    } else {
        std::fs::write(path, text).map_err(|e| format!("{}: {}", path, e))
    }
}

/// the human proof trace — the CLI's --proof text and the web demo's
/// proof panel share this one formatter (one authority for the shape).
pub fn human_proof(out: &SoulOutput) -> String {
    let mut s = String::from("SOUL proof trace v2\n");
    for b in &out.blocks {
        if b.roots.is_empty() {
            continue;
        }
        s.push_str(&format!("\nblock {}:{} (w{})\n", b.function, b.label, b.width));
        for r in &b.roots {
            s.push_str(&format!(
                "  root {}  latency {} -> {}  [{}]\n",
                r.id, r.before_latency, r.after_latency, r.proof_kind
            ));
            s.push_str(&format!("  before {}\n", r.before));
            s.push_str(&format!("  after  {}\n", r.after));
            for st in &r.proof {
                s.push_str(&format!("    {}. {} : {} ≡ {}\n", st.step, st.axiom, st.a, st.b));
            }
            if let Some(w) = &r.witness {
                s.push_str(&format!(
                    "    witness: {} tuple(s), argc {}\n",
                    w.tuples.len(),
                    w.argc
                ));
            }
        }
    }
    if !out.divergence.is_empty() {
        s.push_str("\ndivergence log (top rule gaps):\n");
        for g in &out.divergence {
            let rule_gap = g.axiom_cost.saturating_sub(g.search_cost);
            if rule_gap > 0 {
                s.push_str(&format!(
                    "  {}:{} w{} — orig {} → rules {} → search {} (rule-gap {})\n",
                    g.function, g.label, g.width, g.original_cost, g.axiom_cost, g.search_cost, rule_gap
                ));
            }
        }
        // v2.32 — the FULL divergence ranking via the module's own
        // summary_lines (the ranked per-block line with the floor cost —
        // the human proof previously showed only the positive rule-gap
        // subset, never the search floor or the zero-gap blocks)
        let ranked = divergence::DivergenceLog::summary_of(&out.divergence);
        if !ranked.is_empty() {
            s.push_str("\ndivergence ranking (full, with floors):\n");
            for line in ranked {
                s.push_str(&format!("  {}\n", line));
            }
        }
    }
    if !out.learned.is_empty() {
        s.push_str(&format!("\nlearned rules: {}\n", out.learned.len()));
        for r in &out.learned {
            s.push_str(&format!(
                "  [{}] {} → {}  (origin {}, hits {})\n",
                r.id,
                vdpterm::to_vdp(&r.lhs, r.width),
                vdpterm::to_vdp(&r.rhs, r.width),
                r.origin,
                r.hits
            ));
        }
    }
    s
}

// keep the old import surface compiling (main.rs's builders use these)
#[allow(unused_imports)]
use std::rc::Rc;
#[allow(unused_imports)]
use job::LearnedRule;
