//! Slice 16: `lilac export` — one-command runnable bundles.
//!
//! The cart is compiled with the same release path as `lilac build`
//! (`front::load_source` -> `compile_source`, including SSA verify, optimizer
//! and dead-function elimination).  Web uses the checked-in `web/lila.wasm`;
//! Linux uses the checked-in `runtime/runner`.  Templates live under
//! `templates/export/<target>/` and use a tiny `{{NAME}}` substitution.
//!
//! O2: `--soul-opt` opts into the packed path.  The export runs the existing
//! FORGE (asset/audio mapping -> `game.lilapak`) and the existing soul-opt
//! render bridge on the same compiled cart, then ships the sealed pack and
//! the soul ledger renderer artifacts with the bundle.  With the flag off the
//! bundle keeps its Slice 16 file set and bytes.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

/// Run the existing FORGE packer and the existing soul-opt render bridge on
/// the cart being exported.  Returns (sealed .lilapak, renderer.zig, renderer.wgsl).
#[allow(clippy::too_many_arguments)]
fn forge_and_soul(
    cart_path: &Path,
    cart_display: &str,
    source: &crate::include::Source,
    libyte: &[u8],
    build: &crate::BuildReport,
    mapping_text: &str,
    out: &Path,
) -> Result<(Vec<u8>, Vec<u8>, Vec<u8>), String> {
    let (toks, atom_names0) = crate::lexer::Lexer::new(&source.text)
        .tokenize()
        .map_err(|e| format!("error[E_EXPORT_FORGE]: {}", e))?;
    let mut p = crate::parser::Parser::new(toks, atom_names0);
    let mut prog = p
        .parse_program()
        .map_err(|e| format!("error[E_EXPORT_FORGE]: {}", e))?;
    crate::drain_parse_errors(&p).map_err(|e| format!("error[E_EXPORT_FORGE]: {}", e))?;
    let atom_names = std::mem::take(&mut p.atom_names);
    let base_dir = cart_path.parent().unwrap_or_else(|| Path::new("."));
    let base_str = base_dir.to_string_lossy().into_owned();
    let prog_render = prog.clone();
    if !prog.entities.iter().any(|e| e.from.is_some()) || !prog.particles.is_empty() {
        crate::synth::expand(&mut prog, &atom_names, &base_str)
            .map_err(|e| format!("error[E_EXPORT_FORGE]: {}", e))?;
    }
    let card = crate::forge::PlatformCard::desktop();
    let forged = crate::forge::run(
        &prog,
        &atom_names,
        libyte,
        mapping_text,
        &[],
        base_dir,
        &card,
        &build.fn_table,
        build.ret128.clone(),
        None,
    )
    .map_err(|e| format!("error[E_EXPORT_FORGE]: {}", e))?;

    let tmp = out.join(".o2_soul_tmp");
    let _ = std::fs::remove_dir_all(&tmp);
    let tmp_str = tmp.to_string_lossy().into_owned();
    let rendered = crate::opt::render::render_verb_opts(
        &prog_render,
        cart_display,
        &tmp_str,
        &atom_names,
        false,
        true,
    );
    let zig_path = tmp.join("generated_renderer.zig");
    let wgsl_path = tmp.join("generated_renderer.wgsl");
    let result = match rendered {
        Ok(true) => {
            let zig = std::fs::read(&zig_path).map_err(|e| {
                format!("error[E_EXPORT_SOUL]: cannot read generated renderer: {}", e)
            });
            let wgsl = std::fs::read(&wgsl_path).map_err(|e| {
                format!("error[E_EXPORT_SOUL]: cannot read generated renderer: {}", e)
            });
            match (zig, wgsl) {
                (Ok(z), Ok(w))
                    if String::from_utf8_lossy(&z).contains("SOUL-OPT LEDGER")
                        && String::from_utf8_lossy(&w).contains("SOUL-OPT LEDGER") =>
                {
                    Ok((forged.lilapak, z, w))
                }
                (Ok(_), Ok(_)) => Err(
                    "error[E_EXPORT_SOUL]: soul-opt ledger missing (is tools/omniopt/soul built?)"
                        .to_string(),
                ),
                (Err(e), _) | (_, Err(e)) => Err(e),
            }
        }
        Ok(false) => Err(
            "error[E_EXPORT_SOUL]: cart has no render block or drawq declaration for soul-opt"
                .to_string(),
        ),
        Err(e) => Err(format!("error[E_EXPORT_SOUL]: {}", e)),
    };
    let _ = std::fs::remove_dir_all(&tmp);
    result
}

pub struct ExportSummary {
    pub target: String,
    pub out_dir: String,
    pub zip_path: Option<String>,
    pub files: Vec<(String, u64)>,
}

pub fn export(
    cart: &str,
    target: &str,
    out_dir: &str,
    zip: bool,
    title: Option<&str>,
) -> Result<ExportSummary, String> {
    export_with_options(cart, target, out_dir, zip, title, false, None)
}

pub fn export_with_options(
    cart: &str,
    target: &str,
    out_dir: &str,
    zip: bool,
    title: Option<&str>,
    soul_opt: bool,
    assets: Option<&str>,
) -> Result<ExportSummary, String> {
    if target != "web" && target != "linux" {
        return Err(format!(
            "error[E_EXPORT_UNSUPPORTED_TARGET]: target '{}' is not supported (want web | linux)",
            target
        ));
    }
    let cart_path = Path::new(cart);
    if !cart_path.is_file() {
        return Err(format!(
            "error[E_EXPORT_NO_CART]: cart '{}' does not exist",
            cart
        ));
    }
    let root = find_repo_root().unwrap_or_else(|| PathBuf::from("."));
    let source_epoch = source_date_epoch()?;

    let source_bytes = std::fs::read(cart_path)
        .map_err(|e| format!("error[E_EXPORT_IO]: cannot read cart '{}': {}", cart, e))?;
    let cart_sha = crate::forge::sha256(&source_bytes);
    let cart_name = cart_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("game")
        .to_string();
    let title_plain = title
        .filter(|s| !s.is_empty())
        .unwrap_or(cart_name.as_str())
        .to_string();

    // Same release build door as `lilac build` (not the dev watcher).
    let source = crate::front::load_source(cart_path).map_err(|e| format!("error: {}", e))?;
    let base_dir = cart_path
        .parent()
        .map(|p| p.to_string_lossy().into_owned());
    let (libyte, report) = crate::compile_source(&source, None, base_dir.as_deref(), None, None)
        .map_err(|e| format!("error: {}", e))?;

    let out = Path::new(out_dir);
    let mut packed: Vec<(String, Vec<u8>)> = Vec::new();
    if soul_opt {
        let mapping_path = match assets {
            Some(p) => PathBuf::from(p),
            None => cart_path
                .parent()
                .unwrap_or_else(|| Path::new("."))
                .join("assets.lilaforge"),
        };
        let mapping_text = std::fs::read_to_string(&mapping_path).map_err(|e| {
            format!(
                "error[E_EXPORT_ASSETS]: cannot read asset mapping '{}': {}",
                mapping_path.display(),
                e
            )
        })?;
        std::fs::create_dir_all(out).map_err(|e| {
            format!("error[E_EXPORT_IO]: cannot create '{}': {}", out_dir, e)
        })?;
        let (pak, zig, wgsl) = forge_and_soul(
            cart_path,
            cart,
            &source,
            &libyte,
            &report,
            &mapping_text,
            out,
        )?;
        packed.push(("game.lilapak".to_string(), pak));
        packed.push(("game.renderer.zig".to_string(), zig));
        packed.push(("game.renderer.wgsl".to_string(), wgsl));
    } else if assets.is_some() {
        return Err(
            "error[E_EXPORT_OPTION]: --assets needs --soul-opt (the packed path is opt-in)"
                .to_string(),
        );
    }

    let engine_version = env!("CARGO_PKG_VERSION").to_string();
    let git_commit = git_commit(&root);
    let build_id = build_id(
        target,
        &cart_name,
        &title_plain,
        &cart_sha,
        &crate::forge::sha256(&libyte),
        &engine_version,
        &git_commit,
        source_epoch,
    );

    let mut map: BTreeMap<&str, String> = BTreeMap::new();
    map.insert("TARGET", target.to_string());
    map.insert("CART_NAME", cart_name.clone());
    map.insert("CART_SHA256", cart_sha.clone());
    map.insert("ENGINE_VERSION", engine_version.clone());
    map.insert("GIT_COMMIT", git_commit.clone());
    map.insert("BUILD_ID", build_id.clone());
    map.insert("SOURCE_DATE_EPOCH", source_epoch.to_string());
    map.insert("TITLE", html_escape(&title_plain));
    map.insert("WASM_FILE", "game.wasm".to_string());
    map.insert("LOADER_FILE", "loader.js".to_string());
    map.insert("BINARY_FILE", "lila-runner".to_string());
    map.insert("CART_FILE", "game.libyte".to_string());
    map.insert("CART_B64", base64(&libyte));
    map.insert("PACK_ENABLED", if soul_opt { "true" } else { "false" }.to_string());
    map.insert("PACK_FILE", "game.lilapak".to_string());

    let templates = root.join("templates/export").join(target);
    let display_dir = format!("templates/export/{}", target);

    let mut files: Vec<(String, Vec<u8>, bool)> = Vec::new();
    let read_checked = |rel: &str, what: &str| -> Result<Vec<u8>, String> {
        let p = root.join(rel);
        std::fs::read(&p).map_err(|e| {
            format!(
                "error[E_EXPORT_IO]: cannot read {} '{}': {}",
                what, rel, e
            )
        })
    };
    match target {
        "web" => {
            files.push((
                "index.html".into(),
                render_template(&templates, &display_dir, "index.html", &map)?.into_bytes(),
                false,
            ));
            files.push(("game.wasm".into(), read_checked("web/lila.wasm", "engine Wasm")?, false));
            files.push((
                "loader.js".into(),
                render_template(&templates, &display_dir, "loader.js", &map)?.into_bytes(),
                false,
            ));
            files.push((
                "manifest.json".into(),
                render_template(&templates, &display_dir, "manifest.json", &map)?.into_bytes(),
                false,
            ));
            files.push((
                "README.txt".into(),
                render_template(&templates, &display_dir, "README.txt", &map)?.into_bytes(),
                false,
            ));
        }
        "linux" => {
            files.push((
                "run.sh".into(),
                render_template(&templates, &display_dir, "run.sh", &map)?.into_bytes(),
                true,
            ));
            files.push(("lila-runner".into(), read_checked("runtime/runner", "native runner")?, true));
            files.push(("game.libyte".into(), libyte.clone(), false));
            for (name, bytes) in &packed {
                files.push((name.clone(), bytes.clone(), false));
            }
            files.push((
                "manifest.json".into(),
                render_template(&templates, &display_dir, "manifest.json", &map)?.into_bytes(),
                false,
            ));
            files.push((
                "README.txt".into(),
                render_template(&templates, &display_dir, "README.txt", &map)?.into_bytes(),
                false,
            ));
        }
        _ => unreachable!(),
    }
    if target == "web" {
        for (name, bytes) in &packed {
            files.push((name.clone(), bytes.clone(), false));
        }
    }

    std::fs::create_dir_all(out)
        .map_err(|e| format!("error[E_EXPORT_IO]: cannot create '{}': {}", out_dir, e))?;
    let mut sizes = Vec::new();
    for (name, bytes, exec) in &files {
        let dst = out.join(name);
        std::fs::write(&dst, bytes).map_err(|e| {
            format!(
                "error[E_EXPORT_IO]: cannot write '{}': {}",
                dst.display(),
                e
            )
        })?;
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = if *exec { 0o755 } else { 0o644 };
            std::fs::set_permissions(&dst, std::fs::Permissions::from_mode(mode)).map_err(|e| {
                format!(
                    "error[E_EXPORT_IO]: cannot set permissions on '{}': {}",
                    dst.display(),
                    e
                )
            })?;
        }
        sizes.push((name.clone(), bytes.len() as u64));
    }

    let zip_path = if zip {
        let zp = format!("{}.zip", out_dir.trim_end_matches('/'));
        let zbytes = build_zip(&files, source_epoch);
        std::fs::write(&zp, zbytes)
            .map_err(|e| format!("error[E_EXPORT_IO]: cannot write '{}': {}", zp, e))?;
        Some(zp)
    } else {
        None
    };

    Ok(ExportSummary {
        target: target.to_string(),
        out_dir: out_dir.to_string(),
        zip_path,
        files: sizes,
    })
}

fn source_date_epoch() -> Result<u64, String> {
    match std::env::var("SOURCE_DATE_EPOCH") {
        Err(_) => Ok(0),
        Ok(s) => s.trim().parse::<u64>().map_err(|_| {
            format!(
                "error[E_EXPORT_IO]: SOURCE_DATE_EPOCH='{}' is not a non-negative integer",
                s
            )
        }),
    }
}

fn find_repo_root() -> Option<PathBuf> {
    let mut dirs: Vec<PathBuf> = Vec::new();
    if let Ok(cwd) = std::env::current_dir() {
        dirs.push(cwd);
    }
    if let Ok(exe) = std::env::current_exe() {
        let mut p = exe;
        for _ in 0..8 {
            p.pop();
            dirs.push(p.clone());
        }
    }
    for d in dirs {
        if d.join("templates/export").is_dir() {
            return Some(d);
        }
    }
    None
}

fn git_commit(root: &Path) -> String {
    let out = std::process::Command::new("git")
        .arg("-C")
        .arg(root)
        .args(["rev-parse", "--verify", "HEAD"])
        .output();
    match out {
        Ok(o) if o.status.success() => {
            let s = String::from_utf8_lossy(&o.stdout).trim().to_string();
            if s.len() >= 7 && s.chars().all(|c| c.is_ascii_hexdigit()) {
                s
            } else {
                "unknown".to_string()
            }
        }
        _ => "unknown".to_string(),
    }
}

#[allow(clippy::too_many_arguments)]
fn build_id(
    target: &str,
    cart_name: &str,
    title: &str,
    source_sha: &str,
    libyte_sha: &str,
    engine: &str,
    git: &str,
    epoch: u64,
) -> String {
    let material = format!(
        "target={}\0cart={}\0title={}\0source={}\0libyte={}\0engine={}\0git={}\0epoch={}",
        target, cart_name, title, source_sha, libyte_sha, engine, git, epoch
    );
    crate::forge::sha256(material.as_bytes())[..16].to_string()
}

fn html_escape(s: &str) -> String {
    let mut o = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => o.push_str("&amp;"),
            '<' => o.push_str("&lt;"),
            '>' => o.push_str("&gt;"),
            '"' => o.push_str("&quot;"),
            '\'' => o.push_str("&#39;"),
            _ => o.push(c),
        }
    }
    o
}

fn base64(data: &[u8]) -> String {
    const AB: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity((data.len() + 2) / 3 * 4);
    let mut i = 0;
    while i < data.len() {
        let a = data[i] as u32;
        let b = if i + 1 < data.len() { data[i + 1] as u32 } else { 0 };
        let c = if i + 2 < data.len() { data[i + 2] as u32 } else { 0 };
        let n = (a << 16) | (b << 8) | c;
        out.push(AB[((n >> 18) & 63) as usize] as char);
        out.push(AB[((n >> 12) & 63) as usize] as char);
        out.push(if i + 1 < data.len() { AB[((n >> 6) & 63) as usize] as char } else { '=' });
        out.push(if i + 2 < data.len() { AB[(n & 63) as usize] as char } else { '=' });
        i += 3;
    }
    out
}

fn find_placeholder(s: &str) -> Option<String> {
    let p = s.find("{{")?;
    if let Some(q) = s[p + 2..].find("}}") {
        Some(s[p..p + 2 + q + 2].to_string())
    } else {
        Some(s[p..].chars().take(32).collect())
    }
}

fn template_error(display: &str, why: &str) -> String {
    format!("error[E_EXPORT_TEMPLATE]: {}: {}", display, why)
}

fn render_template(
    dir: &Path,
    display_dir: &str,
    file: &str,
    map: &BTreeMap<&str, String>,
) -> Result<String, String> {
    let display = format!("{}/{}", display_dir, file);
    let path = dir.join(file);
    let tpl = match std::fs::read_to_string(&path) {
        Ok(s) => s,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            return Err(template_error(
                &display,
                "missing template file (expected under templates/export/<target>/)",
            ));
        }
        Err(e) => {
            return Err(format!(
                "error[E_EXPORT_IO]: cannot read template '{}': {}",
                display, e
            ));
        }
    };
    let mut out = String::with_capacity(tpl.len());
    let mut i = 0;
    while i < tpl.len() {
        if tpl[i..].starts_with("{{") {
            let rest = &tpl[i + 2..];
            let Some(end) = rest.find("}}") else {
                return Err(template_error(
                    &display,
                    &format!("malformed placeholder '{}'", find_placeholder(&tpl[i..]).unwrap_or_default()),
                ));
            };
            let name = &rest[..end];
            if name.is_empty()
                || !name
                    .chars()
                    .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit() || c == '_')
            {
                return Err(template_error(
                    &display,
                    &format!("malformed placeholder '{{{{{}}}}}'", name),
                ));
            }
            match map.get(name) {
                Some(v) => out.push_str(v),
                None => {
                    return Err(template_error(
                        &display,
                        &format!("unknown placeholder '{{{{{}}}}}'", name),
                    ));
                }
            }
            i += 2 + end + 2;
        } else {
            let ch = tpl[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
        }
    }
    if let Some(bad) = find_placeholder(&out) {
        return Err(template_error(
            &display,
            &format!("unsubstituted placeholder '{}' left in output", bad),
        ));
    }
    Ok(out)
}

fn crc32_ieee(data: &[u8]) -> u32 {
    let mut c: u32 = 0xFFFF_FFFF;
    for &b in data {
        c ^= b as u32;
        for _ in 0..8 {
            c = if (c & 1) != 0 { (c >> 1) ^ 0xEDB8_8320 } else { c >> 1 };
        }
    }
    !c
}

fn civil_from_unix(epoch: u64) -> (i64, u32, u32, u32, u32, u32) {
    let secs = epoch.min(253_402_300_799) as i64;
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    let hh = (rem / 3600) as u32;
    let mm = ((rem % 3600) / 60) as u32;
    let ss = (rem % 60) as u32;
    let z = days + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let mut y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = mp + if mp < 10 { 3 } else { -9 };
    y += if m <= 2 { 1 } else { 0 };
    (y, m as u32, d as u32, hh, mm, ss)
}

fn zip_dos_time(epoch: u64) -> (u16, u16) {
    let (y, m, d, hh, mm, ss) = civil_from_unix(epoch);
    if y < 1980 {
        return (0, (1 << 5) | 1);
    }
    let year = (y - 1980).min(127) as u16;
    let date = (year << 9) | ((m as u16) << 5) | (d as u16);
    let time = ((hh as u16) << 11) | ((mm as u16) << 5) | ((ss as u16) / 2);
    (time, date)
}

fn build_zip(files: &[(String, Vec<u8>, bool)], epoch: u64) -> Vec<u8> {
    let mut entries: Vec<&(String, Vec<u8>, bool)> = files.iter().collect();
    entries.sort_by(|a, b| a.0.as_bytes().cmp(b.0.as_bytes()));
    let (dos_time, dos_date) = zip_dos_time(epoch);
    let mut out: Vec<u8> = Vec::new();
    let mut central: Vec<u8> = Vec::new();
    let mut offset: u32 = 0;
    let count = entries.len() as u16;
    for (name, data, exec) in entries {
        let name_b = name.as_bytes();
        let crc = crc32_ieee(data);
        let size = data.len() as u32;
        let flags: u16 = 0x0800;
        let method: u16 = 0;
        let local_off = offset;
        out.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&flags.to_le_bytes());
        out.extend_from_slice(&method.to_le_bytes());
        out.extend_from_slice(&dos_time.to_le_bytes());
        out.extend_from_slice(&dos_date.to_le_bytes());
        out.extend_from_slice(&crc.to_le_bytes());
        out.extend_from_slice(&size.to_le_bytes());
        out.extend_from_slice(&size.to_le_bytes());
        out.extend_from_slice(&(name_b.len() as u16).to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(name_b);
        out.extend_from_slice(data);
        offset = out.len() as u32;

        central.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        central.extend_from_slice(&((3u16 << 8) | 20).to_le_bytes());
        central.extend_from_slice(&20u16.to_le_bytes());
        central.extend_from_slice(&flags.to_le_bytes());
        central.extend_from_slice(&method.to_le_bytes());
        central.extend_from_slice(&dos_time.to_le_bytes());
        central.extend_from_slice(&dos_date.to_le_bytes());
        central.extend_from_slice(&crc.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&size.to_le_bytes());
        central.extend_from_slice(&(name_b.len() as u16).to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        central.extend_from_slice(&0u16.to_le_bytes());
        let ext_attr: u32 = if *exec { 0o100755 << 16 } else { 0o100644 << 16 };
        central.extend_from_slice(&ext_attr.to_le_bytes());
        central.extend_from_slice(&local_off.to_le_bytes());
        central.extend_from_slice(name_b);
    }
    let cd_offset = out.len() as u32;
    let cd_size = central.len() as u32;
    out.extend_from_slice(&central);
    out.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&count.to_le_bytes());
    out.extend_from_slice(&cd_size.to_le_bytes());
    out.extend_from_slice(&cd_offset.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn base64_and_crc_and_dos_time_are_fixed() {
        assert_eq!(base64(b"abc"), "YWJj");
        assert_eq!(crc32_ieee(b"123456789"), 0xCBF4_3926);
        assert_eq!(zip_dos_time(0), (0, (1 << 5) | 1));
        let (t, d) = zip_dos_time(1_700_000_000);
        assert_eq!((t, d) != (0, 0), true);
    }

    #[test]
    fn template_unknown_and_leftover_are_named() {
        let dir = std::env::temp_dir().join(format!("lila_export_unit_{}", std::process::id()));
        let _ = std::fs::create_dir_all(&dir);
        std::fs::write(dir.join("bad.txt"), "x {{NOPE}}\n").unwrap();
        let mut m = BTreeMap::new();
        m.insert("TITLE", "{{TITLE}}".to_string());
        let e = render_template(&dir, "templates/export/web", "bad.txt", &m).unwrap_err();
        assert!(e.contains("E_EXPORT_TEMPLATE") && e.contains("NOPE") && e.contains("bad.txt"));
        std::fs::write(dir.join("left.txt"), "{{TITLE}}\n").unwrap();
        let e = render_template(&dir, "templates/export/web", "left.txt", &m).unwrap_err();
        assert!(e.contains("E_EXPORT_TEMPLATE") && e.contains("{{TITLE}}") && e.contains("left.txt"));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
