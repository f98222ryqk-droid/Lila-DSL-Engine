//! Slice E10.3c probe: v21 default wire, lossless legacy lift, narrowed storage.
//!
//! The clean modes require `LILA_WIRE_V21=1` (v21 emission is opt-in).
//! Modes:
//!   (none)             clean v21 sample report (version, widths, fallback)
//!   bad-width          plant an 8-bit width on an unproven 64-bit slot; exits 1
//!   upgrade IN OUT     lossless v1..v20 -> v21 wrapper lift (always on)
//!   bad-lift IN OUT    deliberately naive version-byte bump (sabotage fixture)

use std::fs;
use std::process::ExitCode;

use lilac::gen_spec_registry::{
    SPEC_HASH_HEX, WIRE_VERSION_LATEST, WIRE_VERSION_LEGACY_MAX, WIRE_VERSION_LEGACY_MIN,
};
use lilac::libyte::{is_v21_legacy_wrapper, upgrade_to_v21};

const NARROW_SRC: &str = r#"
global { x: fixed = 0.25  r: fixed = 0.0 }
fn init() { }
fn update() { r = x * x * (3.0 - 2.0 * x) * 80.0; }
"#;

const FALLBACK_SRC: &str = r#"
global { x: fixed = 0.25  r: fixed = 0.0 }
math fn ease(t: fixed) { return t * t * (3.0 - 2.0 * t); }
fn init() { }
fn update() { r = ease(x) * 80.0; }
"#;

fn u16_at(b: &[u8], i: usize) -> u16 {
    u16::from_le_bytes([b[i], b[i + 1]])
}

/// Read the v21 storage trailer for the two-global samples (2 slots).
fn trailer2(b: &[u8]) -> Result<(u16, [u8; 2]), String> {
    if b.len() < 8 {
        return Err("cart too short".into());
    }
    let count = u16_at(b, b.len() - 8);
    if count != 2 {
        return Err(format!("sample trailer count {} != 2", count));
    }
    let w0 = b[b.len() - 4];
    let w1 = b[b.len() - 1];
    Ok((count, [w0, w1]))
}

fn bad_width() -> ExitCode {
    let (bytes, report) = match lilac::compile_to_libyte(FALLBACK_SRC, None, None) {
        Ok(v) => v,
        Err(e) => {
            println!("FAIL compile: {}", e);
            return ExitCode::from(2);
        }
    };
    if report.version != WIRE_VERSION_LATEST {
        println!("FAIL version {}", report.version);
        return ExitCode::from(2);
    }
    // Plant: rewrite both unproven 64-bit widths to an 8-bit unsigned width.
    let mut bad = bytes.clone();
    let n = bad.len();
    bad[n - 4] = 0x08;
    bad[n - 1] = 0x08;
    let mut mismatches = 0u32;
    for w in [bad[n - 4], bad[n - 1]] {
        let bits = w & 0x7f;
        if bits != 64 {
            mismatches += 1;
        }
    }
    println!(
        "SABOTAGE landed: bad-width mismatches={} widths=0x{:02x},0x{:02x}",
        mismatches, bad[n - 4], bad[n - 1]
    );
    ExitCode::from(1)
}

fn upgrade_cmd(args: &[String]) -> ExitCode {
    if args.len() < 4 {
        println!("usage: upgrade IN OUT");
        return ExitCode::from(2);
    }
    let input = match fs::read(&args[2]) {
        Ok(v) => v,
        Err(e) => {
            println!("FAIL read {}: {}", args[2], e);
            return ExitCode::from(2);
        }
    };
    let old_ver = if input.len() >= 6 { u16_at(&input, 4) } else { 0 };
    let out = match upgrade_to_v21(&input) {
        Ok(v) => v,
        Err(e) => {
            println!("FAIL upgrade: {}", e);
            return ExitCode::from(2);
        }
    };
    if let Err(e) = fs::write(&args[3], &out) {
        println!("FAIL write {}: {}", args[3], e);
        return ExitCode::from(2);
    }
    if !is_v21_legacy_wrapper(&out) || out.len() != input.len() + 8 {
        println!("FAIL wrapper shape");
        return ExitCode::from(2);
    }
    println!(
        "UPGRADED from=v{} to=v{} before={} after={} wrapper=1",
        old_ver,
        WIRE_VERSION_LATEST,
        input.len(),
        out.len()
    );
    ExitCode::SUCCESS
}

fn bad_lift_cmd(args: &[String]) -> ExitCode {
    if args.len() < 4 {
        println!("usage: bad-lift IN OUT");
        return ExitCode::from(2);
    }
    let mut input = match fs::read(&args[2]) {
        Ok(v) => v,
        Err(e) => {
            println!("FAIL read {}: {}", args[2], e);
            return ExitCode::from(2);
        }
    };
    if input.len() < 8 || &input[0..4] != b"LIBY" {
        println!("FAIL bad input");
        return ExitCode::from(2);
    }
    // Plant: naive header bump only. The v21 layout expects v21 blocks.
    input[4..6].copy_from_slice(&WIRE_VERSION_LATEST.to_le_bytes());
    if let Err(e) = fs::write(&args[3], &input) {
        println!("FAIL write {}: {}", args[3], e);
        return ExitCode::from(2);
    }
    println!("SABOTAGE planted: bad-lift wrote naive v21 version bump");
    ExitCode::SUCCESS
}

fn clean() -> ExitCode {
    println!(
        "SPEC wire={} legacy={}..{} spec_hash={}",
        WIRE_VERSION_LATEST, WIRE_VERSION_LEGACY_MIN, WIRE_VERSION_LEGACY_MAX, SPEC_HASH_HEX
    );
    let (narrow, rn) = match lilac::compile_to_libyte(NARROW_SRC, None, None) {
        Ok(v) => v,
        Err(e) => {
            println!("FAIL narrow compile: {}", e);
            return ExitCode::from(2);
        }
    };
    let (fallback, rf) = match lilac::compile_to_libyte(FALLBACK_SRC, None, None) {
        Ok(v) => v,
        Err(e) => {
            println!("FAIL fallback compile: {}", e);
            return ExitCode::from(2);
        }
    };
    if rn.version != 21 || rf.version != 21 || narrow.len() < 8 || fallback.len() < 8 {
        println!("FAIL default version is not 21");
        return ExitCode::from(2);
    }
    if &narrow[0..4] != b"LIBY" || &fallback[0..4] != b"LIBY" {
        println!("FAIL magic");
        return ExitCode::from(2);
    }
    let nflags = u16_at(&narrow, 6);
    let fflags = u16_at(&fallback, 6);
    if nflags & 1024 == 0 || fflags & 1024 == 0 {
        println!("FAIL v21 storage trailer flag missing");
        return ExitCode::from(2);
    }
    let (_, nw) = match trailer2(&narrow) {
        Ok(v) => v,
        Err(e) => {
            println!("FAIL narrow trailer: {}", e);
            return ExitCode::from(2);
        }
    };
    let (_, fw) = match trailer2(&fallback) {
        Ok(v) => v,
        Err(e) => {
            println!("FAIL fallback trailer: {}", e);
            return ExitCode::from(2);
        }
    };
    let narrow_bits = (nw[0] & 0x7f, nw[1] & 0x7f);
    let fallback_bits = (fw[0] & 0x7f, fw[1] & 0x7f);
    println!(
        "NARROW bytes={} version={} flags=0x{:04x} slots=2 widths=0x{:02x},0x{:02x}",
        narrow.len(), rn.version, nflags, nw[0], nw[1]
    );
    println!(
        "FALLBACK bytes={} version={} flags=0x{:04x} slots=2 widths=0x{:02x},0x{:02x} fallback={}",
        fallback.len(), rf.version, fflags, fw[0], fw[1],
        usize::from(fallback_bits.0 == 64) + usize::from(fallback_bits.1 == 64)
    );
    let narrow_ok = narrow_bits.0 < 64 && narrow_bits.1 < 64
        && [8u8, 16, 32].contains(&narrow_bits.0)
        && [8u8, 16, 32].contains(&narrow_bits.1);
    let fallback_ok = fallback_bits == (64, 64);
    if !narrow_ok || !fallback_ok {
        println!("FAIL width plan narrow={:?} fallback={:?}", narrow_bits, fallback_bits);
        return ExitCode::from(1);
    }
    // wrapper lift is 8 bytes over the original cart, on every legacy cart
    let lifted = match upgrade_to_v21(&narrow) {
        Ok(v) => v,
        Err(_) => Vec::new(),
    };
    if !lifted.is_empty() {
        println!("FAIL upgrade_to_v21 accepted a v21 native cart");
        return ExitCode::from(2);
    }
    println!("E10.3C_OK");
    ExitCode::SUCCESS
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        None => clean(),
        Some("bad-width") => bad_width(),
        Some("upgrade") => upgrade_cmd(&args),
        Some("bad-lift") => bad_lift_cmd(&args),
        Some(other) => {
            println!("unknown mode '{}'", other);
            ExitCode::from(2)
        }
    }
}
