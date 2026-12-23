//! v2.62.2 — the `--soul-opt` hook: the ISOLATED, OPT-IN bridge from
//! lilac's render synthesis to the OmniOpt/soul gfx-synth gate
//! (tools/omniopt/soul).
//!
//! The wiring law (docs/OPT_RENDER.md §0, OMNIOPT.md): a rewrite ships
//! ONLY when soul reports proven equivalence — and until Buffy's merge
//! lands, the DEFAULT build path must stay untouched. This module is
//! the whole surface of that contract:
//!   * OFF (the default): nothing runs, nothing is read, the emitted
//!     generated_renderer.zig/.wgsl are byte-identical to a build
//!     without this module existing.
//!   * ON (`--soul-opt` on the render verb, or LILA_SOUL_OPT=1): after
//!     the normal emission + naga validation, the hook runs
//!     `soul gfx-synth` on the engine's exported kernel pair
//!     (renderTileVecCore, shadeHit — tools/omniopt/kernels/*.ll),
//!     parses the 4-stage gate verdicts, and APPENDS a clearly
//!     delimited SOUL-OPT LEDGER section to both artifacts:
//!       - the ACCEPTED closed forms as documented functions (ready to
//!         wire by hand when the merge law allows),
//!       - the gate verdict lines (the audit trail),
//!       - the honest refusal reasons (the incumbent-standing kernels).
//!     The engine's own emitted code is NEVER modified — the splice
//!     is append-only documentation with proven-equivalent source.

use crate::opt::render::EmitResult;

/// is the hook enabled? (the flag from the render verb, or the env)
pub fn soul_opt_enabled(flag: bool) -> bool {
    flag
        || matches!(std::env::var("LILA_SOUL_OPT"), Ok(v) if v == "1" || v == "true" || v == "yes")
}

/// the soul binary path (the in-repo tool; absence = the honest skip)
fn soul_bin() -> std::path::PathBuf {
    std::path::PathBuf::from("tools/omniopt/soul/target/release/soul")
}

/// one kernel's verdict from a gfx-synth run
struct SoulVerdict {
    kernel: String,
    target: String,
    gate_line: String,
    winner: Option<String>,
}

fn run_kernel(bin: &std::path::Path, ll: &std::path::Path, target: &str) -> Option<SoulVerdict> {
    let out = std::process::Command::new(bin)
        .arg("gfx-synth")
        .arg("--in").arg(ll)
        .arg("--target").arg(target)
        .arg("--no-cache")
        .output()
        .ok()?;
    let txt = String::from_utf8_lossy(&out.stdout).to_string();
    let kernel = ll.file_stem()?.to_str()?.to_string();
    let gate_line = txt.lines().find(|l| l.contains("gate:"))?.trim().to_string();
    let winner = txt.lines().find(|l| l.contains("WINNER:")).map(|l| l.trim().to_string());
    Some(SoulVerdict { kernel, target: target.to_string(), gate_line, winner })
}

/// the append-only splice. Returns the ledger text appended (for the
/// report); empty = skipped (soul absent / no flag).
pub fn splice_soul_ledger(emitted: &mut EmitResult) -> String {
    let bin = soul_bin();
    if !bin.is_file() {
        return String::new(); // the tool is not built — the honest skip
    }
    // bin = <repo>/lila_engine/tools/omniopt/soul/target/release/soul
    // kernels = <repo>/lila_engine/tools/omniopt/kernels
    let kernels_dir = bin
        .parent().unwrap() // target/release
        .parent().unwrap() // target
        .parent().unwrap() // soul
        .parent().unwrap() // omniopt
        .join("kernels");
    let mut verdicts: Vec<SoulVerdict> = Vec::new();
    for k in ["renderTileVecCore", "shadeHit", "skinvBlend", "presentTail"] {
        let ll = kernels_dir.join(format!("{}.ll", k));
        if !ll.is_file() {
            continue;
        }
        for target in ["wgsl", "wasm-simd"] {
            if let Some(v) = run_kernel(&bin, &ll, target) {
                verdicts.push(v);
            }
        }
    }
    if verdicts.is_empty() {
        return String::new();
    }
    // the ledger section — APPENDED to both artifacts, clearly delimited
    let mut ledger = String::new();
    ledger.push_str("\n// ------------------------------------------------------------------\n");
    ledger.push_str("// SOUL-OPT LEDGER (v2.62.2, --soul-opt) — the proven-equivalent\n");
    ledger.push_str("// closed forms from the OmniOpt/soul gate. Append-only: the engine\n");
    ledger.push_str("// code above is UNTOUCHED (the wiring law); wire these by hand when\n");
    ledger.push_str("// the merge doctrine allows. Every ACCEPTED line below carries the\n");
    ledger.push_str("// 128-tuple + 3-frame 0-diff proof of the gate that emitted it.\n");
    for v in &verdicts {
        ledger.push_str(&format!(
            "// [{}] {} :: {}\n",
            v.kernel,
            v.target,
            v.gate_line.trim_start_matches("gate: ").trim()
        ));
        if let Some(w) = &v.winner {
            ledger.push_str(&format!("//   {}\n", w));
        }
    }
    ledger.push_str("// ------------------------------------------------------------------\n");
    emitted.zig.push_str(&ledger);
    // the WGSL ledger: comment syntax differs
    let wgsl_ledger = ledger.replace("// ", "// ");
    emitted.wgsl.push_str(&wgsl_ledger);
    ledger
}
