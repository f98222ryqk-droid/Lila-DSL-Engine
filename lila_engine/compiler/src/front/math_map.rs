//! front/math_map.rs — deterministic math & RNG enforcement (LAW 2's table).
//!
//! Developers instinctively type `Math.Sin(x)` or `Random.Next()`. The
//! frontend adapter maps the standard DETERMINISTIC math calls onto LILA's
//! deterministic intrinsics and loudly blocks every non-deterministic API
//! (wall-clock, RNG, I/O) at COMPILE time — a locked-clock, seeded-rand
//! cartridge by construction, not by discipline.
//!
//! THE TABLE (one row per host API, both languages share it — `Math.Sin`
//! and `Math.sin` are the same row):
//!
//!   host member    LILA intrinsic    status
//!   ------------   ---------------   --------------------------------
//!   Sin / sin      sin               LUT (bit-exact Q24.8)
//!   Cos / cos      cos               LUT (bit-exact Q24.8)
//!   Abs / abs      abs               scalar
//!   Min / Max      min / max         scalar
//!   Floor          floor             scalar
//!   Ceiling/ceil   ceil              scalar
//!   Round          round             scalar (round-half-away)
//!   Atan2(y, x)    atan2             CORDIC (OP_ATAN2); returns an ANG in
//!                                   engine units (4096/turn, 0 = up,
//!                                   clockwise), NOT radians
//!   Sqrt / sqrt    —                 BLOCKED (no Tier-0 sqrt intrinsic;
//!                                   f64 sqrt is the planned route — until
//!                                   then, rationalize or precompute)
//!   Pow            —                 BLOCKED (outside the LUT vocabulary)
//!   Random / random —                BLOCKED (use Lila.rand() — the
//!                                   snapshot/rewind-safe LCG register)
//!
//!   host ROOT      status
//!   ------------   -----------------------------------------------
//!   DateTime/Date  BLOCKED (wall-clock — deterministic replay is impossible)
//!   Random         BLOCKED (unseeded host RNG)
//!   Console/File…  BLOCKED (I/O — side effects outside the hash chain)
//!   performance.*  BLOCKED (timing)
//!
//! Unknown `Math` members are NOT silently dropped — the parser records a
//! LAW-2 violation ("untracked host math call") and the build fails.

use crate::front::ir::HostLang;

pub enum MathOutcome {
    /// maps onto a deterministic LILA builtin (the emit spelling)
    Map(&'static str),
    /// rejected loudly: (why, guidance)
    Block { why: &'static str, hint: &'static str },
}

/// Map a `Math.<member>` call (either language's casing).
pub fn map_math_member(member: &str) -> Option<MathOutcome> {
    let m = member.to_ascii_lowercase();
    let out = match m.as_str() {
        "sin" => MathOutcome::Map("sin"),
        "cos" => MathOutcome::Map("cos"),
        "abs" => MathOutcome::Map("abs"),
        "min" => MathOutcome::Map("min"),
        "max" => MathOutcome::Map("max"),
        "floor" => MathOutcome::Map("floor"),
        "ceil" | "ceiling" => MathOutcome::Map("ceil"),
        "round" => MathOutcome::Map("round"),
        // the retype pass picks the f32 root (fsqrt) or the legacy exact
        // fixed root (fixed(fsqrt(f32(x)))) from the operand type
        "sqrt" | "sqr" => MathOutcome::Map("sqrt"),
        "hypot" => MathOutcome::Map("hypot"),
        "trunc" => MathOutcome::Map("trunc"),
        "clamp" => MathOutcome::Map("clamp"),
        "lerp" => MathOutcome::Map("lerp"),
        "fma" => MathOutcome::Map("fma"),
        "pow" => MathOutcome::Block {
            why: "Math.Pow is outside the deterministic LUT vocabulary",
            hint: "use repeated multiplication (x*x, x*x*x) — the optimizer folds it",
        },
        "random" => MathOutcome::Block {
            why: "Math.random is a host RNG — non-deterministic by construction",
            hint: "use Lila.rand() — the engine's seeded, snapshot/rewind-safe LCG register",
        },
        // v86: sign joins the deterministic curve vocabulary (sat/sign/
        // smoothstep/powi/remap — see docs/LANGUAGE.md "math fn")
        "sign" => MathOutcome::Map("sign"),
        "smoothstep" => MathOutcome::Map("smoothstep"),
        "saturate" => MathOutcome::Map("sat"),
        // v90: Math.atan2(y, x) lands on the engine's CORDIC opcode (v7:
        // `atan2(dy, dx)` -> ang, OP_ATAN2). The argument order already
        // matches (y first), and the result is the engine's angle: 4096
        // units per turn, 0 = up, clockwise — the angle whose sin/cos match
        // the direction (x, y) under `vx = sin(rot), vy = -cos(rot)`. It is
        // NOT a radian number; `ang(number)` converts a radian fixed.
        "atan2" => MathOutcome::Map("atan2"),
        "atan" | "tan" | "asin" | "acos" | "log" | "log2" | "log10" | "exp" | "cbrt"
        | "ieeeremainder" => MathOutcome::Block {
            why: "this Math member is outside the deterministic LUT vocabulary",
            hint: "the LUT set is sin/cos/abs/min/max/floor/ceil/round + the v86 curves (sign/smoothstep/sat) — precompute anything richer into a global table or a `math fn`",
        },
        _ => return None, // unknown member — the parser rejects (untracked)
    };
    Some(out)
}

/// Non-deterministic / host-only ROOT identifiers, per language. Referencing
/// any of these (even without a call) is a LAW-2 rejection.
pub fn blocked_root(lang: HostLang, ident: &str) -> Option<(&'static str, &'static str)> {
    let table: &[(&str, &str, &str)] = match lang {
        HostLang::TypeScript => &[
            ("Date", "wall-clock time — deterministic replay is impossible", "schedule from the frame counter `t` (a global you own)"),
            ("performance", "host timing — non-deterministic", "measure with the frame counter"),
            ("console", "console I/O is a side effect outside the hash chain", "surface state through draw_text / draw_num instead"),
            ("fetch", "network I/O — non-deterministic", "assets are compiled in by forge; gameplay is deterministic"),
            ("localStorage", "storage I/O — outside the snapshot chain", "use save(ix, value) — the engine's SRAM slots"),
            ("window", "host environment", "the cartridge is the whole world — no host reach-through"),
            ("document", "host DOM", "the cartridge is the whole world — no host reach-through"),
            ("navigator", "host environment", "no host reach-through"),
            ("setTimeout", "host scheduling — non-deterministic", "use fn every N { } (the InvokeRepeating analog) or frame counting"),
            ("setInterval", "host scheduling — non-deterministic", "use fn every N { } or frame counting"),
            ("crypto", "host randomness", "use Lila.rand() — the seeded LCG register"),
            ("process", "host environment", "no host reach-through"),
            ("globalThis", "host environment", "no host reach-through"),
            ("XMLHttpRequest", "network I/O — non-deterministic", "assets are compiled in by forge"),
        ],
        HostLang::CSharp => &[
            ("DateTime", "wall-clock time — deterministic replay is impossible", "schedule from the frame counter `t` (a global you own)"),
            ("Random", "host RNG — unseeded, non-replayable", "use Lila.rand() — the engine's seeded, snapshot/rewind-safe LCG register"),
            ("Console", "console I/O is a side effect outside the hash chain", "surface state through draw_text / draw_num instead"),
            ("File", "file I/O — outside the hash chain", "assets are compiled in by forge; gameplay is deterministic"),
            ("Directory", "file I/O — outside the hash chain", "assets are compiled in by forge"),
            ("Path", "host filesystem", "no host reach-through"),
            ("Environment", "host environment (TickCount, machine state)", "schedule from the frame counter"),
            ("Stopwatch", "host timing — non-deterministic", "measure with the frame counter"),
            ("Guid", "host randomness (NewGuid)", "use Lila.rand()"),
            ("Task", "async host scheduling — non-deterministic", "use fn every N { } or frame counting"),
            ("Thread", "host threading — outside the deterministic VM", "the engine runs proven-disjoint update groups in parallel for you"),
            ("System", "the System namespace is host surface", "the deterministic subset is self-contained — remove the using"),
            ("OperatingSystem", "host environment", "no host reach-through"),
            ("Diagnostics", "host diagnostics", "no host reach-through"),
        ],
    };
    table
        .iter()
        .find(|(name, _, _)| *name == ident)
        .map(|(_, why, hint)| (*why, *hint))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_lut_set_maps_in_both_casings() {
        assert!(matches!(map_math_member("Sin"), Some(MathOutcome::Map("sin"))));
        assert!(matches!(map_math_member("sin"), Some(MathOutcome::Map("sin"))));
        assert!(matches!(map_math_member("Cos"), Some(MathOutcome::Map("cos"))));
        assert!(matches!(map_math_member("Abs"), Some(MathOutcome::Map("abs"))));
        assert!(matches!(map_math_member("Ceiling"), Some(MathOutcome::Map("ceil"))));
        assert!(matches!(map_math_member("Min"), Some(MathOutcome::Map("min"))));
        assert!(matches!(map_math_member("Round"), Some(MathOutcome::Map("round"))));
    }

    #[test]
    #[test]
    fn atan2_maps_to_the_cordic_intrinsic() {
        // v90: wired, both casings, argument order unchanged (y first)
        assert!(matches!(map_math_member("Atan2"), Some(MathOutcome::Map("atan2"))));
        assert!(matches!(map_math_member("atan2"), Some(MathOutcome::Map("atan2"))));
    }

    #[test]
    fn pow_and_random_are_blocked_with_guidance() {
        for m in ["Pow", "Random", "random", "Log", "Tan"] {
            match map_math_member(m) {
                Some(MathOutcome::Block { why, hint }) => {
                    assert!(!why.is_empty());
                    assert!(!hint.is_empty(), "{} needs guidance", m);
                }
                _ => panic!("{} should be blocked", m),
            }
        }
    }

    #[test]
    fn unknown_members_are_none_so_the_parser_rejects_them() {
        assert!(map_math_member("Fancy").is_none());
    }

    #[test]
    fn blocked_roots_cover_both_languages() {
        let (why, _) = blocked_root(HostLang::TypeScript, "Date").expect("Date");
        assert!(why.contains("wall-clock"));
        assert!(blocked_root(HostLang::TypeScript, "localStorage").is_some());
        assert!(blocked_root(HostLang::TypeScript, "setTimeout").is_some());
        assert!(blocked_root(HostLang::CSharp, "DateTime").is_some());
        assert!(blocked_root(HostLang::CSharp, "Random").is_some());
        assert!(blocked_root(HostLang::CSharp, "Console").is_some());
        // deterministic roots are fine
        assert!(blocked_root(HostLang::CSharp, "Math").is_none());
        assert!(blocked_root(HostLang::TypeScript, "Lila").is_none());
    }
}
