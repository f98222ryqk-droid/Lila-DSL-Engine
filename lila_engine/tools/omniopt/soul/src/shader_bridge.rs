//! SHADER-BRIDGE (v2.50) — host-uniform constant mining.
//!
//! "Scan the caller/host code for fixed or bounded uniforms (screen
//! width/height, constant light direction, fixed camera FOV,
//! power-of-2 texture strides) and inject them as known value
//! intervals into VDP and opt::ranges."
//!
//! The bridge reads the HOST side — the caller text around the kernel
//! (the JS/TS/WGSL/C host that sets up the draw call). The mining
//! rules, deliberately few and all VERIFIABLE:
//!
//!   1. literal bindings: `const W = 640`, `uniforms.W = 640`,
//!      `@group(0) @binding(0) var<uniform> W: u32 = 640;`
//!   2. power-of-two detection: a literal that is 2^k gets the
//!      pow2 flag (the divrem tier's /2^k strength reduction becomes
//!      provable rather than exploratory);
//!   3. range declarations: a bounded assignment `t = clamp(t, 0, 255)`
//!      or an explicit comment directive `// uniform interval [0,255]`
//!      pins the interval [lo, hi];
//!   4. SCREEN geometry: (W, H) literals with W*H ≤ 16M and both > 0
//!      become the frame contract of the TileKernel.
//!
//! Every mined fact is a (slot, interval, pow2) triple the synth
//! passes consume as RANGES: induction analysis gets its loop-bound
//! arithmetic for free (i % W over a known W with W = 2^k becomes a
//! mask — the classic rasterizer win the e-graph then closes itself).

/// one mined host-uniform fact
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct UniformFact {
    /// the host symbol name ("W", "H", "light_dir.x", …)
    pub name: String,
    /// the known value, when pinned to a literal
    pub value: Option<u64>,
    /// the known interval [lo, hi] (equals value when pinned)
    pub lo: u64,
    pub hi: u64,
    /// the value (or interval bounds) are a power of two
    pub pow2: bool,
    /// where it came from (the audit trail)
    pub origin: &'static str,
}

/// the whole host contract
#[derive(Clone, Debug, Default)]
pub struct HostContract {
    pub facts: Vec<UniformFact>,
    /// screen geometry when both W and H were pinned
    pub frame: Option<(u64, u64)>,
}

/// is v a power of two (v ≥ 1)?
pub fn is_pow2(v: u64) -> bool {
    v != 0 && (v & (v.wrapping_sub(1))) == 0
}

/// mine the host text. The recognized binding idioms (each rule is a
/// verifiable textual pattern — no semantic guessing):
///   * `const NAME = LIT;` / `const NAME: u32 = LIT;`
///   * `let NAME = LIT;`
///   * `uniforms.NAME = LIT` / `uniform NAME = LIT`
///   * `@binding(k) var<uniform> NAME: u32 = LIT;`
///   * `NAME = clamp(NAME, LO, HI)`  (a bounded range fact)
///   * `// interval NAME [LO, HI]`   (an explicit range directive)
pub fn mine_host(host: &str) -> HostContract {
    let mut hc = HostContract::default();
    for raw in host.lines() {
        let line = raw.trim();
        // ---- 1. literal bindings ----
        if let Some((name, lit)) = const_binding(line) {
            if let Some(v) = parse_lit(&lit) {
                hc.facts.push(UniformFact {
                    name,
                    value: Some(v),
                    lo: v,
                    hi: v,
                    pow2: is_pow2(v),
                    origin: "const-binding",
                });
                continue;
            }
        }
        if let Some((name, lit)) = uniform_binding(line) {
            if let Some(v) = parse_lit(&lit) {
                hc.facts.push(UniformFact {
                    name,
                    value: Some(v),
                    lo: v,
                    hi: v,
                    pow2: is_pow2(v),
                    origin: "uniform-binding",
                });
                continue;
            }
        }
        // ---- 2. bounded ranges ----
        if let Some((name, lo, hi)) = clamp_range(line) {
            hc.facts.push(UniformFact {
                name,
                value: None,
                lo,
                hi,
                pow2: false,
                origin: "clamp-range",
            });
            continue;
        }
        if let Some((name, lo, hi)) = directive_range(line) {
            hc.facts.push(UniformFact {
                name,
                value: None,
                lo,
                hi,
                pow2: false,
                origin: "explicit-directive",
            });
        }
    }
    // ---- screen geometry: W and H both pinned ----
    let w = hc.facts.iter().find(|f| f.name == "W" || f.name == "w" || f.name == "width");
    let h = hc.facts.iter().find(|f| f.name == "H" || f.name == "h" || f.name == "height");
    if let (Some(wf), Some(hf)) = (w, h) {
        if let (Some(wv), Some(hv)) = (wf.value, hf.value) {
            if wv > 0 && hv > 0 && wv.checked_mul(hv).map(|a| a <= 16_777_216).unwrap_or(false) {
                hc.frame = Some((wv, hv));
            }
        }
    }
    hc
}

/// `const NAME = LIT;` / `let NAME = LIT;` / `const NAME: ty = LIT;`
fn const_binding(line: &str) -> Option<(String, String)> {
    let l = line.trim_end_matches(';').trim();
    let rest = l.strip_prefix("const ").or_else(|| l.strip_prefix("let "))?;
    // name = value | name: ty = value
    let pair: Option<(String, String)> = if let Some(c) = rest.find(':') {
        let (n, t) = rest.split_at(c);
        t.split_once('=').map(|(_, v)| (n.trim().to_string(), v.trim().to_string()))
    } else {
        rest.split_once('=').map(|(n, v)| (n.trim().to_string(), v.trim().to_string()))
    };
    let (name, tail) = pair?;
    if name.is_empty() {
        return None;
    }
    Some((name, tail))
}

/// `uniforms.NAME = LIT` / `uniform NAME = LIT`
fn uniform_binding(line: &str) -> Option<(String, String)> {
    let l = line.trim_end_matches(';').trim();
    for prefix in ["uniforms.", "uniform "] {
        if let Some(rest) = l.strip_prefix(prefix) {
            if prefix == "uniform " {
                // uniform NAME = LIT
                if let Some((n, v)) = rest.split_once('=') {
                    let n = n.trim().to_string();
                    if !n.is_empty() {
                        return Some((n, v.trim().to_string()));
                    }
                }
            } else {
                if let Some((n, v)) = rest.split_once('=') {
                    let n = n.trim().to_string();
                    if !n.is_empty() {
                        return Some((n, v.trim().to_string()));
                    }
                }
            }
        }
    }
    // WGSL: @binding(k) var<uniform> NAME: u32 = LIT;
    if l.contains("var<uniform>") {
        if let Some((n, v)) = l.split_once('=') {
            let n = n
                .split("var<uniform>")
                .nth(1)
                .and_then(|s| s.trim().split_once(':'))
                .map(|(name, _ty)| name.trim().to_string())
                .unwrap_or_default();
            if !n.is_empty() {
                return Some((n, v.trim().to_string()));
            }
        }
    }
    None
}

/// `NAME = clamp(NAME, LO, HI)`
fn clamp_range(line: &str) -> Option<(String, u64, u64)> {
    let l = line.trim_end_matches(';').trim();
    let (lhs, rhs) = l.split_once('=')?;
    let name = lhs.trim().to_string();
    let rhs = rhs.trim();
    if !rhs.starts_with("clamp(") {
        return None;
    }
    let inner = rhs.trim_start_matches("clamp(").trim_end_matches(')');
    let parts: Vec<&str> = inner.split(',').map(|s| s.trim()).collect();
    if parts.len() == 3 && parts[0] == name {
        let lo = parts[1].parse::<u64>().ok()?;
        let hi = parts[2].parse::<u64>().ok()?;
        if lo <= hi {
            return Some((name, lo, hi));
        }
    }
    None
}

/// `// interval NAME [LO, HI]`
fn directive_range(line: &str) -> Option<(String, u64, u64)> {
    let l = line.trim();
    let rest = l
        .trim_start_matches('/')
        .trim_start_matches('/')
        .trim();
    let rest = rest.strip_prefix("interval")?;
    let rest = rest.trim();
    // NAME [LO, HI]
    let open = rest.find('[')?;
    let name = rest[..open].trim().to_string();
    let inner = rest[open + 1..].trim_end_matches(']');
    let parts: Vec<&str> = inner.split(',').map(|s| s.trim()).collect();
    if parts.len() == 2 && !name.is_empty() {
        let lo = parts[0].parse::<u64>().ok()?;
        let hi = parts[1].parse::<u64>().ok()?;
        if lo <= hi {
            return Some((name, lo, hi));
        }
    }
    None
}

fn parse_lit(s: &str) -> Option<u64> {
    let s = s.trim().trim_end_matches('f').trim_end_matches('.');
    s.parse::<u64>().ok()
}

/// map a mined name to the kernel's argument index (the kernel's args
/// list is the contract: args[i] named "W" binds fact "W")
pub fn uniform_slots_for(k: &crate::tile_kernel::TileKernel, hc: &HostContract) -> Vec<u32> {
    let mut out = Vec::new();
    for (i, a) in k.args.iter().enumerate() {
        if hc.facts.iter().any(|f| &f.name == a) {
            out.push(i as u32);
        }
    }
    // induction-slot: always uniform-shared is wrong — it is the ONLY
    // lane-varying slot; the lifter handles it separately
    out
}

/* ------------------------------------------------------------------ */
/* tests                                                              */
/* ------------------------------------------------------------------ */
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mines_const_and_pow2() {
        let host = "const W = 640;\nconst H = 480;\nlet tile = 8;\n";
        let hc = mine_host(host);
        assert_eq!(hc.facts.len(), 3);
        let w = hc.facts.iter().find(|f| f.name == "W").unwrap();
        assert_eq!(w.value, Some(640));
        assert!(!w.pow2);
        let t = hc.facts.iter().find(|f| f.name == "tile").unwrap();
        assert!(t.pow2);
        assert_eq!(hc.frame, Some((640, 480)));
    }

    #[test]
    fn mines_uniforms_and_wgsl() {
        let host = "uniforms.alpha = 255;\n@group(0) @binding(0) var<uniform> W: u32 = 320;\n";
        let hc = mine_host(host);
        assert!(hc.facts.iter().any(|f| f.name == "alpha" && f.value == Some(255)));
        assert!(hc.facts.iter().any(|f| f.name == "W" && f.value == Some(320)));
    }

    #[test]
    fn mines_clamp_range_and_directive() {
        let host = "t = clamp(t, 0, 255);\n// interval light_dir.x [-1, 1]\n";
        let hc = mine_host(host);
        assert!(hc
            .facts
            .iter()
            .any(|f| f.name == "t" && f.lo == 0 && f.hi == 255 && f.value.is_none()));
        // the explicit directive with negative lo is kept as u64 wrap? No:
        // the directive parse is u64 — negative ranges must be REFUSED
        // (mined facts are unsigned intervals only)
        assert!(!hc.facts.iter().any(|f| f.name == "light_dir.x"));
    }

    #[test]
    fn pow2_detection() {
        assert!(is_pow2(1) && is_pow2(256) && is_pow2(1024));
        assert!(!is_pow2(0) && !is_pow2(640) && !is_pow2(255));
    }
}
