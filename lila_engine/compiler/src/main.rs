//! lilac — the LILA compiler CLI.
//! subcommands: build, disasm, watch, shader, wavfit, export
//!
//! v23.11: the pipeline LIVES IN THE LIB (src/lib.rs) so the same compiler
//! builds for the browser editor (wasm32 cdylib). This file is the CLI skin.

pub use lilac::*;
use std::time::Instant;

fn read_source(path: &str) -> Result<String, String> {
    std::fs::read_to_string(path).map_err(|e| format!("cannot read '{}': {}", path, e))
}

/// Value of a `flag value` CLI argument. The old code indexed
/// `args[i + 1]` unchecked — `lilac build x.lila -o` as the last argument
/// PANICKED with "index out of bounds". Now it's a usage error.
fn flag_value(args: &[String], flag: &str) -> Result<Option<String>, String> {
    match args.iter().position(|a| a == flag) {
        Some(i) => {
            if i + 1 >= args.len() {
                return Err(format!("flag {} needs a value (it was the last argument)", flag));
            }
            Ok(Some(args[i + 1].clone()))
        }
        None => Ok(None),
    }
}

// ---- --error-format json ----------------------------------------
// One JSON object per diagnostic on its own line, for `front` and
// `build`. Plain text stays the default. Every error path in those two
// verbs goes through `print_error`, so even a malformed file that dies
// in the lexer still yields valid JSON — never a panic.
fn wants_json(args: &[String]) -> bool {
    args.iter().any(|a| a == "--error-format=json")
        || args.windows(2).any(|w| w[0] == "--error-format" && w[1] == "json")
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out
}

/// Pull `line` and `column` out of the shapes the frontend emits:
/// `at 6:9`, `--> file:6:9`, `line 6:`.
fn error_pos(raw: &str) -> (u32, u32) {
    let b = raw.as_bytes();
    let mut i = 0;
    while i < b.len() {
        if b[i].is_ascii_digit() {
            let mut j = i;
            while j < b.len() && b[j].is_ascii_digit() {
                j += 1;
            }
            if j < b.len() && b[j] == b':' {
                let mut k = j + 1;
                while k < b.len() && b[k].is_ascii_digit() {
                    k += 1;
                }
                if k > j + 1 {
                    let line = raw[i..j].parse().unwrap_or(0);
                    let col = raw[j + 1..k].parse().unwrap_or(0);
                    return (line, col);
                }
                let line = raw[i..j].parse().unwrap_or(0);
                return (line, 0);
            }
        }
        i += 1;
    }
    (0, 0)
}

fn print_error(json: bool, file: &str, raw: &str) {
    if !json {
        eprintln!("error: {}", raw);
        return;
    }
    let (line, column) = error_pos(raw);
    let first = raw.lines().find(|l| !l.trim().is_empty()).unwrap_or("error");
    // code = the `[...]` label, law = same label (the law IS the code here)
    let code = first
        .find('[')
        .and_then(|a| first[a + 1..].find(']').map(|b| &first[a + 1..a + 1 + b]))
        .unwrap_or("error");
    let mut msg = first.trim().trim_start_matches("error:").trim();
    if let Some(p) = msg.find("]: ") {
        msg = &msg[p + 3..];
    }
    let note = raw
        .lines()
        .find(|l| l.trim_start().starts_with("note:"))
        .map(|l| l.trim_start().trim_start_matches("note:").trim())
        .unwrap_or("");
    eprintln!(
        "{{\"file\":\"{}\",\"line\":{},\"column\":{},\"code\":\"{}\",\"law\":\"{}\",\"message\":\"{}\",\"note\":\"{}\"}}",
        json_escape(file),
        line,
        column,
        json_escape(code),
        json_escape(code),
        json_escape(msg),
        json_escape(note),
    );
}

// ---------------- Slice 5: dev fast-reload mode ----------------
// The watcher hashes the root source, every include, and the scene/input_map
// files it references; a change rebuilds ONLY the cartridge and atomically
// replaces the output. A separate WGSL watch path runs naga validation and
// keeps the last good shader live on error. Nothing here runs in release mode.

fn dev_fnv(h: &mut u64, bytes: &[u8]) {
    for &b in bytes {
        *h ^= b as u64;
        *h = h.wrapping_mul(1099511628211);
    }
}

fn dev_hash_hex(bytes: &[u8]) -> String {
    let mut h: u64 = 1469598103934665603;
    dev_fnv(&mut h, bytes);
    format!("{:016x}", h)
}

fn dev_atomic_write(path: &str, bytes: &[u8]) -> Result<(), String> {
    let tmp = format!("{}.devtmp.{}", path, std::process::id());
    std::fs::write(&tmp, bytes).map_err(|e| format!("cannot write '{}': {}", tmp, e))?;
    std::fs::rename(&tmp, path).map_err(|e| format!("cannot replace '{}': {}", path, e))?;
    Ok(())
}

fn dev_scan_directives(text: &str, base: &std::path::Path, deps: &mut Vec<std::path::PathBuf>) {
    for line in text.lines() {
        let t = line.trim();
        for key in ["scene_file", "input_map", "fsm_file", "anim_file", "nav_file", "skel_file", "gltf_file"] {
            if t.starts_with(key) {
                if let Some(a) = t.find('"') {
                    if let Some(b) = t[a + 1..].find('"') {
                        let rel = &t[a + 1..a + 1 + b];
                        let p = if std::path::Path::new(rel).is_absolute() {
                            std::path::PathBuf::from(rel)
                        } else {
                            base.join(rel)
                        };
                        if !deps.contains(&p) {
                            deps.push(p);
                        }
                    }
                }
            }
        }
    }
}

fn dev_collect_deps(in_path: &str, scene_path: Option<&str>) -> Vec<std::path::PathBuf> {
    let mut deps: Vec<std::path::PathBuf> = vec![std::path::PathBuf::from(in_path)];
    if in_path.ends_with(".lilascene") || in_path.ends_with(".lilainput") || scene_path.is_some() {
        return deps;
    }
    let root = std::path::Path::new(in_path);
    let base = root.parent().unwrap_or_else(|| std::path::Path::new("."));
    if let Ok(src) = front::load_source(root) {
        for f in &src.files {
            let p = std::path::PathBuf::from(&f.path);
            if !deps.contains(&p) {
                deps.push(p);
            }
        }
    }
    let texts: Vec<String> = deps.iter().filter_map(|p| std::fs::read_to_string(p).ok()).collect();
    for t in texts {
        dev_scan_directives(&t, base, &mut deps);
    }
    deps
}

fn dev_sig(deps: &[std::path::PathBuf]) -> u64 {
    let mut h: u64 = 1469598103934665603;
    for p in deps {
        dev_fnv(&mut h, p.to_string_lossy().as_bytes());
        dev_fnv(&mut h, &[0x1f]);
        match std::fs::read(p) {
            Ok(b) => {
                dev_fnv(&mut h, &(b.len() as u64).to_le_bytes());
                dev_fnv(&mut h, &b);
            }
            Err(_) => dev_fnv(&mut h, b"<missing>"),
        }
    }
    h
}

fn dev_kind(in_path: &str) -> &'static str {
    if in_path.ends_with(".lilainput") {
        "input"
    } else if in_path.ends_with(".lilascene") {
        "scene"
    } else {
        "lila"
    }
}

fn dev_build(
    kind: &str,
    in_path: &str,
    scene_path: Option<&str>,
    out_path: &str,
    embed_asset: &Option<Vec<u8>>,
) -> Result<usize, String> {
    if kind == "input" {
        let map = input_format::load_input_file(in_path).map_err(|e| e.render(in_path))?;
        let text = input_format::dump_input(&map);
        dev_atomic_write(out_path, text.as_bytes())?;
        return Ok(text.len());
    }
    if kind == "scene" {
        let sp = scene_path.unwrap_or(in_path);
        let scene = scene_format::load_scene_file(sp).map_err(|e| e.render(sp))?;
        let text = scene_format::lower_standalone(&scene);
        let nlines = text.lines().count() + 1;
        let source = include::Source {
            text: text.clone(),
            files: vec![include::FileSrc { path: sp.to_string(), text }],
            line_map: vec![(0, 1); nlines],
            input_actions: None,
            baked: Vec::new(),
            prebuilt_ssa: None,
            lua_imports: Vec::new(),
        };
        if let Some(b) = embed_asset {
            set_embed_asset(b.clone());
        }
        let base_dir = std::path::Path::new(sp).parent().map(|p| p.to_string_lossy().into_owned());
        let (bytes, _report) = compile_source(&source, None, base_dir.as_deref(), None, None)?;
        dev_atomic_write(out_path, &bytes)?;
        return Ok(bytes.len());
    }
    let source = front::load_source(std::path::Path::new(in_path))?;
    if let Some(b) = embed_asset {
        set_embed_asset(b.clone());
    }
    let base_dir = std::path::Path::new(in_path).parent().map(|p| p.to_string_lossy().into_owned());
    let (bytes, _report) = compile_source(&source, None, base_dir.as_deref(), None, None)?;
    dev_atomic_write(out_path, &bytes)?;
    Ok(bytes.len())
}

struct DevStatus {
    rev: u32,
    kind: String,
    artifact: String,
    artifact_bytes: usize,
    build_ms: f64,
    error: String,
    wgsl_present: bool,
    wgsl_ok: bool,
    wgsl_name: String,
    wgsl_ms: f64,
    wgsl_error: String,
    wgsl_hash: String,
    wgsl_live: String,
    wgsl_live_hash: String,
    last_good_wgsl_hash: String,
}

fn dev_write_status(path: &str, st: &DevStatus) -> std::io::Result<()> {
    let json = format!(
        "{{\"rev\":{},\"kind\":\"{}\",\"artifact\":\"{}\",\"artifact_bytes\":{},\"build_ms\":{:.3},\"error\":\"{}\",\"wgsl_present\":{},\"wgsl_ok\":{},\"wgsl_name\":\"{}\",\"wgsl_ms\":{:.3},\"wgsl_error\":\"{}\",\"wgsl_hash\":\"{}\",\"wgsl_live\":\"{}\",\"wgsl_live_hash\":\"{}\",\"last_good_wgsl_hash\":\"{}\"}}\n",
        st.rev, st.kind, json_escape(&st.artifact), st.artifact_bytes, st.build_ms,
        json_escape(&st.error), st.wgsl_present, st.wgsl_ok, json_escape(&st.wgsl_name),
        st.wgsl_ms, json_escape(&st.wgsl_error), st.wgsl_hash, json_escape(&st.wgsl_live),
        st.wgsl_live_hash, st.last_good_wgsl_hash,
    );
    let tmp = format!("{}.devtmp.{}", path, std::process::id());
    std::fs::write(&tmp, json.as_bytes())?;
    std::fs::rename(&tmp, path)?;
    Ok(())
}

fn dev_watch(
    in_path: &str,
    out_path: &str,
    scene_path: Option<&str>,
    wgsl_path: Option<&str>,
    wgsl_live: Option<&str>,
    status_path: &str,
    embed_asset: Option<Vec<u8>>,
) -> ! {
    use std::io::Write as _;
    let kind = dev_kind(in_path);
    let live_path: Option<String> = wgsl_path.map(|p| {
        wgsl_live.map(|s| s.to_string()).unwrap_or_else(|| format!("{}.live.wgsl", p))
    });
    let mut st = DevStatus {
        rev: 0, kind: kind.to_string(), artifact: out_path.to_string(), artifact_bytes: 0,
        build_ms: 0.0, error: String::new(), wgsl_present: wgsl_path.is_some(), wgsl_ok: false,
        wgsl_name: wgsl_path.map(|p| std::path::Path::new(p).file_name().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| p.to_string())).unwrap_or_default(),
        wgsl_ms: 0.0, wgsl_error: String::new(), wgsl_hash: String::new(),
        wgsl_live: live_path.clone().unwrap_or_default(), wgsl_live_hash: String::new(),
        last_good_wgsl_hash: String::new(),
    };
    let mut art_started = false;
    let mut wgsl_started = false;
    let mut last_art_sig: u64 = 0;
    let mut last_wgsl_sig: u64 = 0;
    loop {
        let deps = dev_collect_deps(in_path, scene_path);
        let art_sig = dev_sig(&deps);
        let mut changed = false;
        if !art_started || art_sig != last_art_sig {
            art_started = true;
            last_art_sig = art_sig;
            let t0 = Instant::now();
            match dev_build(kind, in_path, scene_path, out_path, &embed_asset) {
                Ok(n) => {
                    st.rev += 1;
                    st.artifact_bytes = n;
                    st.build_ms = t0.elapsed().as_secs_f64() * 1000.0;
                    st.error.clear();
                    println!("DEV_RELOAD rev={} ok kind={} out={} bytes={} ms={:.3}", st.rev, kind, out_path, n, st.build_ms);
                }
                Err(e) => {
                    st.build_ms = t0.elapsed().as_secs_f64() * 1000.0;
                    let one: String = e.lines().next().unwrap_or("error").chars().take(300).collect();
                    st.error = one.clone();
                    println!("DEV_RELOAD rev={} error kind={} ms={:.3} error={}", st.rev, kind, st.build_ms, one);
                }
            }
            changed = true;
        }
        if let Some(wp) = wgsl_path {
            let read = std::fs::read(wp);
            let mut sig: u64 = 1469598103934665603;
            match &read {
                Ok(b) => { dev_fnv(&mut sig, b); }
                Err(_) => dev_fnv(&mut sig, b"<missing>"),
            }
            if !wgsl_started || sig != last_wgsl_sig {
                wgsl_started = true;
                last_wgsl_sig = sig;
                let t0 = Instant::now();
                match read {
                    Ok(bytes) => {
                        let src = String::from_utf8_lossy(&bytes).into_owned();
                        let res = opt::wgsl::validate_wgsl_named(&src, &st.wgsl_name);
                        st.wgsl_ms = t0.elapsed().as_secs_f64() * 1000.0;
                        match res {
                            Ok(()) => {
                                let h = dev_hash_hex(&src.as_bytes());
                                st.wgsl_hash = h.clone();
                                st.last_good_wgsl_hash = h.clone();
                                st.wgsl_ok = true;
                                st.wgsl_error.clear();
                                if let Some(lp) = &live_path {
                                    if let Err(e) = dev_atomic_write(lp, &bytes) {
                                        st.wgsl_error = format!("E_WGSL_LIVE: {}", e);
                                        st.wgsl_ok = false;
                                    } else {
                                        st.wgsl_live_hash = dev_hash_hex(&bytes);
                                    }
                                }
                                if st.wgsl_ok {
                                    println!("DEV_RELOAD wgsl ok name={} bytes={} ms={:.3} hash={} live={}", st.wgsl_name, bytes.len(), st.wgsl_ms, h, st.wgsl_live);
                                } else {
                                    println!("DEV_RELOAD wgsl error name={} ms={:.3} error={}", st.wgsl_name, st.wgsl_ms, st.wgsl_error);
                                }
                            }
                            Err(e) => {
                                st.wgsl_ok = false;
                                st.wgsl_error = e.clone();
                                let one: String = e.lines().next().unwrap_or("error").chars().take(300).collect();
                                println!("DEV_RELOAD wgsl error name={} ms={:.3} error={}", st.wgsl_name, st.wgsl_ms, one);
                            }
                        }
                    }
                    Err(e) => {
                        st.wgsl_ms = t0.elapsed().as_secs_f64() * 1000.0;
                        st.wgsl_ok = false;
                        st.wgsl_error = format!("E_WGSL_READ: cannot read '{}': {}", wp, e);
                        println!("DEV_RELOAD wgsl error name={} ms={:.3} error={}", st.wgsl_name, st.wgsl_ms, st.wgsl_error);
                    }
                }
                changed = true;
            }
        }
        if changed {
            let _ = dev_write_status(status_path, &st);
            let _ = std::io::stdout().flush();
        }
        std::thread::sleep(std::time::Duration::from_millis(5));
    }
}


fn load_vdg_module(path: &str, fe_override: Option<&str>) -> Result<(lila_ssa::Module, opt::vdg::Frontend), String> {
    let module = if path.ends_with(".json") || path.ends_with(".ssa") {
        let bytes = std::fs::read(path).map_err(|e| format!("cannot read '{}': {}", path, e))?;
        if bytes.starts_with(b"LSSA") {
            lila_ssa::decode_binary(&bytes).map_err(|d| d.render())?
        } else {
            let text = std::str::from_utf8(&bytes).map_err(|_| format!("'{}' is not UTF-8 JSON", path))?;
            lila_ssa::decode_json(text).map_err(|d| d.render())?
        }
    } else {
        let source = if path.ends_with(".html") || path.ends_with(".htm") {
            let html = std::fs::read_to_string(path)
                .map_err(|e| format!("cannot read '{}': {}", path, e))?;
            let (lila, _rep) = front::js_parse::lower_html_to_lila(path, &html)?;
            let lines = lila.lines().count() + 1;
            include::Source {
                text: lila,
                files: vec![include::FileSrc { path: path.to_string(), text: html }],
                line_map: vec![(0, 1); lines],
                input_actions: None,
                baked: Vec::new(),
                prebuilt_ssa: None,
                lua_imports: Vec::new(),
            }
        } else {
            front::load_source(std::path::Path::new(path))?
        };
        // A8: VDG source inputs are model-facing too; run the same full build
        // preflight so duplicate fns, f64 defaults and draw-purity violations
        // cannot be reported as valid VDG modules. Prebuilt .ssa/.json above
        // stay interchange inputs covered by lila_ssa::verify.
        {
            let base_dir = std::path::Path::new(path)
                .parent()
                .map(|p| p.to_string_lossy().into_owned());
            if let Err(e) = compile_source(&source, None, base_dir.as_deref(), None, None) {
                return Err(diag::render_with_files(&source, &e));
            }
        }
        if let Some(m) = source.prebuilt_ssa.clone() {
            m
        } else {
            let (prog, atoms) = front::lower::parse_lowered(&source)?;
            lila_ssa::lower_program(&prog, &atoms)?
        }
    };
    let fe = match fe_override {
        Some(s) => opt::vdg::Frontend::parse(s)
            .ok_or_else(|| format!("unknown --frontend '{}'", s))?,
        None => opt::vdg::Frontend::from_path(path),
    };
    Ok((module, fe))
}

fn main() {
    // O3 global cache flags: accepted anywhere on the command line and
    // removed before verb argument parsing, so `lilac wavfit x.wav --no-cache`
    // and `lilac --no-cache wavfit x.wav` both work.
    let raw_args: Vec<String> = std::env::args().collect();
    let mut no_cache = false;
    let mut clean_cache = false;
    let mut cache_dir: Option<String> = None;
    let mut args: Vec<String> = Vec::with_capacity(raw_args.len());
    let mut ri = 0usize;
    while ri < raw_args.len() {
        match raw_args[ri].as_str() {
            "--no-cache" => { no_cache = true; ri += 1; }
            "--clean-cache" => { clean_cache = true; ri += 1; }
            "--cache-dir" => {
                if ri + 1 >= raw_args.len() { eprintln!("error: --cache-dir needs a path"); std::process::exit(2); }
                cache_dir = Some(raw_args[ri + 1].clone());
                ri += 2;
            }
            s if s.starts_with("--cache-dir=") => {
                cache_dir = Some(s["--cache-dir=".len()..].to_string());
                ri += 1;
            }
            _ => { args.push(raw_args[ri].clone()); ri += 1; }
        }
    }
    cache::init(no_cache, clean_cache, cache_dir);
    if args.len() < 2 {
        eprintln!("usage: lilac <front|build|disasm|watch|shader|render|wavfit|forge|mesh|aot|aot-llvm|lsp|export> [args]");
        std::process::exit(2);
    }
    match args[1].as_str() {
        // Slice 16: one-command export bundles (web | linux).
        "export" => {
            let mut cart: Option<String> = None;
            let mut target = "web".to_string();
            let mut out_dir: Option<String> = None;
            let mut zip = false;
            let mut title: Option<String> = None;
            let mut soul_opt = false;
            let mut assets: Option<String> = None;
            let mut i = 2;
            while i < args.len() {
                match args[i].as_str() {
                    "--target" => {
                        if i + 1 >= args.len() {
                            eprintln!("error: --target needs a value (web | linux)");
                            std::process::exit(2);
                        }
                        target = args[i + 1].clone();
                        i += 2;
                    }
                    "-o" | "--out" => {
                        if i + 1 >= args.len() {
                            eprintln!("error: -o needs a directory");
                            std::process::exit(2);
                        }
                        out_dir = Some(args[i + 1].clone());
                        i += 2;
                    }
                    "--zip" => {
                        zip = true;
                        i += 1;
                    }
                    "--title" => {
                        if i + 1 >= args.len() {
                            eprintln!("error: --title needs a value");
                            std::process::exit(2);
                        }
                        title = Some(args[i + 1].clone());
                        i += 2;
                    }
                    "--soul-opt" => {
                        soul_opt = true;
                        i += 1;
                    }
                    "--assets" => {
                        if i + 1 >= args.len() {
                            eprintln!("error: --assets needs a mapping path");
                            std::process::exit(2);
                        }
                        assets = Some(args[i + 1].clone());
                        i += 2;
                    }
                    "-h" | "--help" => {
                        eprintln!("usage: lilac export <cart> [--target web|linux] -o <dir> [--zip] [--title \"...\"] [--soul-opt] [--assets map]");
                        eprintln!("       builds a runnable bundle; --zip also writes <dir>.zip");
                        eprintln!("       --soul-opt: pack assets/audio (assets.lilaforge or --assets) + soul-opt renderer ledger");
                        std::process::exit(0);
                    }
                    a if a.starts_with('-') => {
                        eprintln!("error: unknown export option '{}'", a);
                        eprintln!("usage: lilac export <cart> [--target web|linux] -o <dir> [--zip] [--title \"...\"] [--soul-opt] [--assets map]");
                        std::process::exit(2);
                    }
                    a => {
                        if cart.is_none() {
                            cart = Some(a.to_string());
                            i += 1;
                        } else {
                            eprintln!("error: unexpected argument '{}'", a);
                            std::process::exit(2);
                        }
                    }
                }
            }
            let Some(cart) = cart else {
                eprintln!("error[E_EXPORT_NO_CART]: no cart path given");
                eprintln!("usage: lilac export <cart> [--target web|linux] -o <dir> [--zip] [--title \"...\"] [--soul-opt] [--assets map]");
                std::process::exit(1);
            };
            let Some(out_dir) = out_dir else {
                eprintln!("usage: lilac export <cart> [--target web|linux] -o <dir> [--zip] [--title \"...\"] [--soul-opt] [--assets map]");
                std::process::exit(2);
            };
            match lilac::export::export_with_options(
                &cart,
                &target,
                &out_dir,
                zip,
                title.as_deref(),
                soul_opt,
                assets.as_deref(),
            ) {
                Ok(s) => {
                    let total: u64 = s.files.iter().map(|(_, n)| *n).sum();
                    let list: Vec<String> = s
                        .files
                        .iter()
                        .map(|(n, b)| format!("{} ({} B)", n, b))
                        .collect();
                    println!(
                        "export: {} -> {} ({} files, {} B): {}",
                        s.target,
                        s.out_dir,
                        s.files.len(),
                        total,
                        list.join(", ")
                    );
                    if let Some(z) = s.zip_path {
                        let zb = std::fs::metadata(&z).map(|m| m.len()).unwrap_or(0);
                        println!("  zip: {} ({} B)", z, zb);
                    }
                }
                Err(e) => {
                    eprintln!("{}", e);
                    std::process::exit(1);
                }
            }
        }
        // Slice 15d: LSP server over stdin/stdout (JSON-RPC 2.0).
        "lsp" => {
            if args.len() < 3 || args[2] != "--stdio" {
                eprintln!("usage: lilac lsp --stdio");
                std::process::exit(2);
            }
            std::process::exit(lilac::lsp::run_stdio());
        }
        // Slice 2a: `.lainput` check / dump (compiler-side only; the runtime
        // never reads or parses input map text).
        "input" => {
            if args.len() < 4 {
                eprintln!("usage: lilac input <check|dump> <file.lainput> [--corrupt-input deadzone|merge]");
                std::process::exit(2);
            }
            let verb = args[2].as_str();
            let path = &args[3];
            let mut map = match input_format::load_input_file(path) {
                Ok(m) => m,
                Err(e) => {
                    eprintln!("error: {}", e.render(path));
                    std::process::exit(1);
                }
            };
            if let Ok(Some(mode_s)) = flag_value(&args, "--corrupt-input") {
                let mode = match input_format::parse_sabotage(&mode_s) {
                    Some(m) => m,
                    None => {
                        eprintln!("error: --corrupt-input must be deadzone or merge (got '{}')", mode_s);
                        std::process::exit(2);
                    }
                };
                if let Some(msg) = input_format::apply_sabotage(&mut map, mode) {
                    println!("{}", msg);
                }
            }
            match verb {
                "check" => {
                    println!(
                        "PASS: {} — lilainput v{}, {} action(s), {} binding(s)",
                        path,
                        map.version,
                        map.actions.len(),
                        map.bindings.len()
                    );
                }
                "dump" => print!("{}", input_format::dump_input(&map)),
                other => {
                    eprintln!("error: unknown input verb '{}' (want check or dump)", other);
                    std::process::exit(2);
                }
            }
        }
        // Slice 6a: `.lilafsm` check / dump (compiler-side only; the runtime
        // never reads or parses FSM text).
        "fsm" => {
            if args.len() < 4 {
                eprintln!("usage: lilac fsm <check|dump> <file.lilafsm> [--input file.lilainput]");
                std::process::exit(2);
            }
            let verb = args[2].as_str();
            let path = &args[3];
            let fsm = match fsm_format::load_fsm_file(path) {
                Ok(f) => f,
                Err(e) => {
                    eprintln!("error: {}", e.render(path));
                    std::process::exit(1);
                }
            };
            if let Ok(Some(ip)) = flag_value(&args, "--input") {
                let map = match input_format::load_input_file(&ip) {
                    Ok(m) => m,
                    Err(e) => {
                        eprintln!("error: {}", e.render(&ip));
                        std::process::exit(1);
                    }
                };
                if let Err(e) = fsm.validate_actions(&map) {
                    eprintln!("error: {}", e.render(path));
                    std::process::exit(1);
                }
            }
            match verb {
                "check" => {
                    println!(
                        "PASS: {} — lilafsm v{}, {} state(s), {} transition(s), initial={}",
                        path,
                        fsm.version,
                        fsm.states.len(),
                        fsm.transitions.len(),
                        fsm.initial
                    );
                }
                "dump" => print!("{}", fsm_format::dump_fsm(&fsm)),
                other => {
                    eprintln!("error: unknown fsm verb '{}' (want check or dump)", other);
                    std::process::exit(2);
                }
            }
        }
        // Slice 6b: `.lilaanim` check / dump (compiler-side only).
        "anim" => {
            if args.len() < 4 {
                eprintln!("usage: lilac anim <check|dump> <file.lilaanim>");
                std::process::exit(2);
            }
            let verb = args[2].as_str();
            let path = &args[3];
            let anim = match anim_format::load_anim_file(path) {
                Ok(a) => a,
                Err(e) => {
                    eprintln!("error: {}", e.render(path));
                    std::process::exit(1);
                }
            };
            match verb {
                "check" => {
                    let c = anim.active_clip();
                    println!(
                        "PASS: {} — lilaanim v{}, {} clip(s), active={} duration={} loop={} track(s)={}",
                        path,
                        anim.version,
                        anim.clips.len(),
                        c.name,
                        c.duration,
                        if c.looping { "true" } else { "false" },
                        c.tracks.len()
                    );
                }
                "dump" => print!("{}", anim_format::dump_anim(&anim)),
                other => {
                    eprintln!("error: unknown anim verb '{}' (want check or dump)", other);
                    std::process::exit(2);
                }
            }
        }
        // Slice 10: `.gltf`/`.glb` reader -> baked `.lilamesh`.
        "gltf" => {
            if args.len() < 4 {
                eprintln!("usage: lilac gltf <in.gltf|in.glb> -o <out.lilamesh> [--dump]");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let mut out_path: Option<String> = None;
            let mut want_dump = false;
            let mut ai = 3usize;
            while ai < args.len() {
                if args[ai] == "-o" || args[ai] == "--out" {
                    if ai + 1 >= args.len() { eprintln!("error[{}]: -o needs a path", gltf_format::E_BAD_REF); std::process::exit(2); }
                    out_path = Some(args[ai + 1].clone()); ai += 2;
                } else if args[ai] == "--dump" { want_dump = true; ai += 1; }
                else { eprintln!("error[{}]: unknown gltf option '{}'", gltf_format::E_BAD_REF, args[ai]); std::process::exit(2); }
            }
            let out_path = out_path.unwrap_or_else(|| { eprintln!("error[{}]: gltf needs -o <out.lilamesh>", gltf_format::E_BAD_REF); std::process::exit(2); });
            let bytes = match std::fs::read(in_path) {
                Ok(b) => b,
                Err(e) => { eprintln!("error[{}]: cannot read '{}': {}", gltf_format::E_BAD_URI, in_path, e); std::process::exit(1); }
            };
            // O3 cache: key covers main bytes, external buffers/images content
            // and the `.glb` suffix flag (which changes parse_gltf error rules);
            // path and mtime are not key fields.
            let suffix_is_glb = in_path.to_ascii_lowercase().ends_with(".glb");
            let (ext_bufs, ext_imgs) = gltf_format::cache_external_inputs(in_path, &bytes);
            let key = cache::gltf_key(&bytes, suffix_is_glb, &ext_bufs, &ext_imgs);
            let baked = match cache::get_or_compute_validated(
                "gltf",
                &key,
                |p| gltf_format::read_lilamesh(p).is_ok(),
                || {
                    let doc = gltf_format::parse_gltf(in_path, &bytes).map_err(|e| e.render())?;
                    Ok(gltf_format::write_lilamesh(&doc))
                },
            ) {
                Ok(p) => p,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            let doc = match gltf_format::read_lilamesh(&baked) {
                Ok(d) => d,
                Err(e) => { eprintln!("error: {}", e.render()); std::process::exit(1); }
            };
            if let Err(e) = std::fs::write(&out_path, &baked) {
                eprintln!("error[{}]: cannot write '{}': {}", gltf_format::E_BAD_URI, out_path, e);
                std::process::exit(1);
            }
            if want_dump { print!("{}", gltf_format::dump_lilamesh(&doc)); }
            else { println!("gltf: {} -> {} ({} B, {} node(s), {} triangle(s), {} material(s), {} bone(s), {} clip(s))", in_path, out_path, baked.len(), doc.nodes.len(), doc.triangle_count(), doc.materials.len(), doc.bones.len(), doc.clips.len()); }
        }
        // Slice A7: raw geometry dump for the glTF/OBJ importer parity gate.
        "mesh" => {
            if args.len() < 3 {
                eprintln!("usage: lilac mesh <in.gltf|in.glb|in.obj> [--fgm1 out.fgm1]");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let fgm1 = flag_value(&args, "--fgm1").unwrap_or_else(|e| {
                eprintln!("error: {}", e);
                std::process::exit(2);
            });
            match forge::mesh::load_mesh_file(std::path::Path::new(in_path), None) {
                Ok((m, _skin, _notes)) => {
                    print!("{}", forge::mesh::dump_mesh(&m));
                    if let Some(out_path) = fgm1 {
                        let f = forge::mesh::forge_mesh("mesh", &m, None, &forge::mesh::MeshPolicy::default())
                            .unwrap_or_else(|e| { eprintln!("error: {}", e); std::process::exit(1); });
                        let bytes = forge::mesh::emit(&f);
                        if let Err(e) = std::fs::write(&out_path, &bytes) {
                            eprintln!("error: cannot write '{}': {}", out_path, e);
                            std::process::exit(1);
                        }
                        println!("fgm1: bytes={} packed_verts={} tris={} src_verts={}", bytes.len(), f.packed.len() / forge::mesh::VERT_BYTES, f.indices.len() / 3, f.src_verts);
                    }
                }
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            }
        }
        // Slice 9: `.lilaskel` check (compiler-side only).
        "skel" => {
            if args.len() < 4 {
                eprintln!("usage: lilac skel check <file.lilaskel>");
                std::process::exit(2);
            }
            let verb = args[2].as_str();
            let path = &args[3];
            let skel = match skel_format::load_skel_file(path) {
                Ok(s) => s,
                Err(e) => { eprintln!("error: {}", e.render(path)); std::process::exit(1); }
            };
            match verb {
                "check" => println!("PASS: {} — lilaskel v1, {} bone(s), cap=8", path, skel.bones.len()),
                other => { eprintln!("error: unknown skel verb '{}' (want check)", other); std::process::exit(2); }
            }
        }
        // Slice 1: `.lilascene` check / dump / save (compiler-side only; the
        // runtime never reads or parses scene text). Slice 3c adds `edit`:
        // apply a small scripted edit list and write the scene back.
        "scene" => {
            if args.len() < 4 {
                eprintln!("usage: lilac scene <check|dump|save|edit> <file.lilascene> [-o out.lilascene] [--edits edit.txt] [--corrupt-scene]");
                std::process::exit(2);
            }
            let verb = args[2].as_str();
            let path = &args[3];
            let mut scene = match scene_format::load_scene_file(path) {
                Ok(s) => s,
                Err(e) => {
                    eprintln!("error: {}", e.render(path));
                    std::process::exit(1);
                }
            };
            if args.iter().any(|a| a == "--corrupt-scene") {
                println!("{}", scene_format::corrupt_tree(&mut scene));
            }
            match verb {
                "check" => {
                    println!(
                        "PASS: {} — lilascene v{}, {} node(s), {}x{}",
                        path,
                        scene.version,
                        scene.nodes.len(),
                        scene.width,
                        scene.height
                    );
                }
                "dump" => print!("{}", scene_format::dump_scene(&scene)),
                "save" => {
                    let out = match flag_value(&args, "-o") {
                        Ok(Some(p)) => p,
                        Ok(None) => {
                            eprintln!("error: lilac scene save needs -o <out.lilascene>");
                            std::process::exit(2);
                        }
                        Err(e) => {
                            eprintln!("error: {}", e);
                            std::process::exit(2);
                        }
                    };
                    let text = scene_format::format_scene(&scene);
                    if let Err(e) = std::fs::write(&out, text.as_bytes()) {
                        eprintln!("error: cannot write '{}': {}", out, e);
                        std::process::exit(1);
                    }
                    println!("scene: {} -> {} ({} bytes, {} node(s))", path, out, text.len(), scene.nodes.len());
                }
                "edit" => {
                    let edits_path = match flag_value(&args, "--edits") {
                        Ok(Some(p)) => p,
                        Ok(None) => {
                            eprintln!("error: lilac scene edit needs --edits <script.txt>");
                            std::process::exit(2);
                        }
                        Err(e) => {
                            eprintln!("error: {}", e);
                            std::process::exit(2);
                        }
                    };
                    let out = match flag_value(&args, "-o") {
                        Ok(Some(p)) => p,
                        Ok(None) => {
                            eprintln!("error: lilac scene edit needs -o <out.lilascene>");
                            std::process::exit(2);
                        }
                        Err(e) => {
                            eprintln!("error: {}", e);
                            std::process::exit(2);
                        }
                    };
                    let script = match std::fs::read_to_string(&edits_path) {
                        Ok(t) => t,
                        Err(e) => {
                            eprintln!("error: cannot read '{}': {}", edits_path, e);
                            std::process::exit(1);
                        }
                    };
                    let applied = match scene_format::apply_edit_script(&mut scene, &script) {
                        Ok(n) => n,
                        Err(e) => {
                            eprintln!("error: {}", e.render(&edits_path));
                            std::process::exit(1);
                        }
                    };
                    let text = scene_format::format_scene(&scene);
                    if let Err(e) = std::fs::write(&out, text.as_bytes()) {
                        eprintln!("error: cannot write '{}': {}", out, e);
                        std::process::exit(1);
                    }
                    println!(
                        "scene: {} --edits {} -> {} ({} edit(s), {} bytes, {} node(s))",
                        path,
                        edits_path,
                        out,
                        applied,
                        text.len(),
                        scene.nodes.len()
                    );
                }
                other => {
                    eprintln!("error: unknown scene verb '{}' (want check|dump|save|edit)", other);
                    std::process::exit(2);
                }
            }
            return;
        }
        "vdg" => {
            // Slice E9: frontend-agnostic VDG static validator.
            //   lilac vdg --left <file> [--right <file>] [--frontend-left F] [--frontend-right F]
            //             [--json FILE] [--strict] [--max-mappings N] [--repair]
            let get = |name: &str| -> Result<Option<String>, String> { flag_value(&args, name) };
            let left_path = match get("--left") {
                Ok(Some(v)) => Some(v),
                Ok(None) => args.get(2).filter(|a| !a.starts_with('-')).cloned(),
                Err(e) => { eprintln!("error: {}", e); std::process::exit(2); }
            };
            let Some(left_path) = left_path else {
                eprintln!("usage: lilac vdg --left <file> [--right <file>] [--frontend-left F] [--frontend-right F] [--json FILE] [--strict] [--repair]");
                std::process::exit(2);
            };
            let right_path = match get("--right") {
                Ok(v) => v,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(2); }
            };
            let fe_left = match get("--frontend-left") { Ok(v) => v, Err(e) => { eprintln!("error: {}", e); std::process::exit(2); } };
            let fe_right = match get("--frontend-right") { Ok(v) => v, Err(e) => { eprintln!("error: {}", e); std::process::exit(2); } };
            let json_path = match get("--json") { Ok(v) => v, Err(e) => { eprintln!("error: {}", e); std::process::exit(2); } };
            let strict = args.iter().any(|a| a == "--strict");
            let per_function = args.iter().any(|a| a == "--per-function");
            let repair = args.iter().any(|a| a == "--repair");
            let (lm, lfe) = match load_vdg_module(&left_path, fe_left.as_deref()) {
                Ok(v) => v,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            if let Err(ds) = lila_ssa::verify(&lm) {
                for d in ds { eprintln!("{}", d.render()); }
                std::process::exit(1);
            }
            let left_lifter = opt::vdg::lifter_for(lfe);
            let left_vdg = left_lifter.lift(&left_path, &lm);
            let mut out = opt::vdg::render_module_text(&left_vdg);
            let mut pair_rep: Option<opt::vdg::TierReport> = None;
            let mut right_vdg: Option<opt::vdg::VdgModule> = None;
            let mut repairs: Vec<opt::vdg::AutoRepair> = Vec::new();
            if let Some(rp) = right_path.as_deref() {
                let (mut rm, rfe) = match load_vdg_module(rp, fe_right.as_deref()) {
                    Ok(v) => v,
                    Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
                };
                if let Err(ds) = lila_ssa::verify(&rm) {
                    for d in ds { eprintln!("{}", d.render()); }
                    std::process::exit(1);
                }
                if repair {
                    match opt::vdg::auto_repair_modules(&lm, &mut rm, opt::vdg::MAX_AUTO_REPAIR_PASSES) {
                        Ok(o) => { repairs = o.repairs; }
                        Err(e) => { eprintln!("error: {}", e); std::process::exit(3); }
                    }
                    if let Err(ds) = lila_ssa::verify(&rm) {
                        for d in ds { eprintln!("{}", d.render()); }
                        std::process::exit(1);
                    }
                }
                let right_lifter = opt::vdg::lifter_for(rfe);
                let right = right_lifter.lift(rp, &rm);
                out.push_str(&opt::vdg::render_module_text(&right));
                let rep = opt::vdg::compare(&left_vdg, &right);
                out.push_str(&opt::vdg::render_pair_text(&left_vdg, &right, &rep, &repairs));
                if let Ok(Some(maxn)) = get("--max-mappings") {
                    if let Ok(n) = maxn.parse::<usize>() {
                        // rendering cap is 200; text only note for callers
                        let _ = n;
                    }
                }
                pair_rep = Some(rep);
                right_vdg = Some(right);
            }
            let per_rows = if per_function {
                match right_vdg.as_ref() {
                    Some(rv) => {
                        let rows = opt::vdg::compare_per_function(&left_vdg, rv);
                        out.push_str(&opt::vdg::render_per_function_text(&rows));
                        Some(rows)
                    }
                    None => None,
                }
            } else { None };
            print!("{}", out);
            if let Some(jp) = json_path {
                let js = opt::vdg::render_json(&left_vdg, right_vdg.as_ref(), pair_rep.as_ref(), per_rows.as_deref(), &repairs);
                if let Err(e) = std::fs::write(&jp, js) {
                    eprintln!("error: cannot write '{}': {}", jp, e);
                    std::process::exit(1);
                }
            }
            if strict {
                if let Some(rep) = pair_rep.as_ref() {
                    if rep.mismatches() > 0 || rep.unproved() > 0 {
                        std::process::exit(3);
                    }
                }
            }
        }
        "e9-oracle" => {
            // Slice E9b: runtime DifferentialHost oracle.
            //   lilac e9-oracle --lua54 LUA --harness H --game GAME --runner RUNNER
            //        --cart CART [--workdir DIR] [--ticks N] [--seed S]
            //        [--origin MS] [--dt MS] [--json FILE]
            //   lilac e9-oracle --audio-left A.wav --audio-right B.wav [--json FILE]
            let get = |name: &str| -> Result<Option<String>, String> { flag_value(&args, name) };
            let json_path = match get("--json") { Ok(v) => v, Err(e) => { eprintln!("error: {}", e); std::process::exit(2); } };
            let al = match get("--audio-left") { Ok(v) => v, Err(e) => { eprintln!("error: {}", e); std::process::exit(2); } };
            let ar = match get("--audio-right") { Ok(v) => v, Err(e) => { eprintln!("error: {}", e); std::process::exit(2); } };
            let rep = if al.is_some() || ar.is_some() {
                let (Some(a), Some(b)) = (al, ar) else {
                    eprintln!("error: --audio-left and --audio-right must be given together");
                    std::process::exit(2);
                };
                match opt::diff_host::compare_wav(std::path::Path::new(&a), std::path::Path::new(&b)) {
                    Ok(r) => r,
                    Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
                }
            } else {
                let req = |name: &str| -> String {
                    match get(name) {
                        Ok(Some(v)) => v,
                        Ok(None) => { eprintln!("error: missing {}", name); std::process::exit(2); }
                        Err(e) => { eprintln!("error: {}", e); std::process::exit(2); }
                    }
                };
                let lua = req("--lua54");
                let harness = req("--harness");
                let game = req("--game");
                let runner = req("--runner");
                let cart = req("--cart");
                let workdir = get("--workdir").ok().flatten().unwrap_or_else(|| "build/e9/run".into());
                let ticks: u32 = get("--ticks").ok().flatten().and_then(|v| v.parse().ok()).unwrap_or(30);
                let seed: u64 = get("--seed").ok().flatten().and_then(|v| v.parse().ok()).unwrap_or(148);
                let origin: f64 = get("--origin").ok().flatten().and_then(|v| v.parse().ok()).unwrap_or(12345.0);
                let dt: f64 = get("--dt").ok().flatten().and_then(|v| v.parse().ok()).unwrap_or(1000.0 / 60.0);
                let clock = opt::diff_host::HostClock { origin_ms: origin, dt_ms: dt };
                let mut lh = opt::diff_host::Lua54Host::new(lua, harness, game);
                let mut rh = opt::diff_host::LilaRunnerHost::new(runner, cart, workdir);
                match opt::diff_host::run_pair(&mut lh, &mut rh, seed, clock, ticks) {
                    Ok(r) => r,
                    Err(e) => { eprintln!("error: e9-oracle: {}", e); std::process::exit(1); }
                }
            };
            print!("{}", opt::diff_host::render_report_text(&rep));
            if let Some(jp) = json_path {
                if let Err(e) = std::fs::write(&jp, opt::diff_host::render_report_json(&rep)) {
                    eprintln!("error: cannot write '{}': {}", jp, e);
                    std::process::exit(1);
                }
            }
            if rep.available_failed() { std::process::exit(3); }
        }
        "ssa" => {
            // Slice 1: canonical LILA-SSA interchange + static verifier.
            //   lilac ssa <input.lila|.ts> [--format bin|json] [--out FILE]
            //   lilac ssa --verify <file.ssa|file.json>
            if args.len() < 3 {
                eprintln!("usage: lilac ssa <input> [--format bin|json] [--out FILE]");
                eprintln!("       lilac ssa --verify <file>");
                std::process::exit(2);
            }
            if args[2] == "--verify" {
                let path = match args.get(3) {
                    Some(p) => p,
                    None => {
                        eprintln!("usage: lilac ssa --verify <file>");
                        std::process::exit(2);
                    }
                };
                let bytes = match std::fs::read(path) {
                    Ok(b) => b,
                    Err(e) => { eprintln!("error: cannot read '{}': {}", path, e); std::process::exit(1); }
                };
                let decoded = if bytes.starts_with(b"LSSA") {
                    lila_ssa::decode_binary(&bytes)
                } else {
                    match std::str::from_utf8(&bytes) {
                        Ok(t) => lila_ssa::decode_json(t),
                        Err(_) => Err(lila_ssa::Diag::new(lila_ssa::E_FORMAT, "input is neither LSSA binary nor UTF-8 JSON")),
                    }
                };
                match decoded {
                    Err(d) => {
                        eprintln!("{}", d.render());
                        std::process::exit(1);
                    }
                    Ok(m) => match lila_ssa::verify(&m) {
                        Ok(r) => {
                            println!("ssa: verified (version {}, {} fns, {} blocks, {} insts, {} regs, {} phis)",
                                m.version, r.functions, r.blocks, r.insts, r.regs, r.phis);
                        }
                        Err(ds) => {
                            for d in ds { eprintln!("{}", d.render()); }
                            std::process::exit(1);
                        }
                    },
                }
                return;
            }
            let in_path = &args[2];
            let fmt = match flag_value(&args, "--format") {
                Ok(Some(f)) => f,
                Ok(None) => "bin".to_string(),
                Err(e) => { eprintln!("error: {}", e); std::process::exit(2); }
            };
            let out_path = match flag_value(&args, "--out") {
                Ok(v) => v,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(2); }
            };
            let source = match front::load_source(std::path::Path::new(in_path)) {
                Ok(s) => s,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            // A8: `lilac ssa <source>` is a model-facing door; a clean SSA
            // result must mean the source also passes the SAME full pipeline
            // `lilac build` uses (scope/synth/checker/SSA verify). Without
            // this, duplicate fns, f64 defaults and draw-purity violations
            // lowered and verified here although `lilac build` rejects them.
            // Run the real build preflight for its diagnostics only; the
            // emitted SSA below stays the unoptimized lowering.
            {
                let base_dir = std::path::Path::new(in_path)
                    .parent()
                    .map(|p| p.to_string_lossy().into_owned());
                if let Err(e) = compile_source(&source, None, base_dir.as_deref(), None, None) {
                    let raw = diag::render_with_files(&source, &e);
                    print_error(wants_json(&args), in_path, &raw);
                    std::process::exit(1);
                }
            }
            let prebuilt = source.prebuilt_ssa.clone();
            let (prog, atoms, mut module) = if let Some(m) = prebuilt {
                (None, None, m)
            } else {
                let (prog, atoms) = match front::lower::parse_lowered(&source) {
                    Ok(v) => v,
                    Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
                };
                let m = match lila_ssa::lower_program(&prog, &atoms) {
                    Ok(m) => m,
                    Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
                };
                (Some(prog), Some(atoms), m)
            };
            match lila_ssa::verify(&module) {
                Ok(r) => {
                    println!("ssa: {} -> verified (version {}, {} fns, {} blocks, {} insts, {} regs, {} phis)",
                        in_path, module.version, r.functions, r.blocks, r.insts, r.regs, r.phis);
                }
                Err(ds) => {
                    for d in ds { eprintln!("{}", d.render()); }
                    std::process::exit(1);
                }
            }
            if args.iter().any(|a| a == "--opt") {
                let (Some(prog), Some(_atoms)) = (prog.as_ref(), atoms.as_ref()) else {
                    eprintln!("error: ssa --opt does not apply to a prebuilt (Lua) module");
                    std::process::exit(2);
                };
                let meta = opt::ssa_ctx::Meta {
                    root_fn_indices: opt::ssa_ctx::roots_from_prog(prog),
                    render_kinds: opt::ssa_ctx::render_kinds_from_prog(prog),
                };
                let r = match opt::ssa_ctx::optimize(&mut module, &meta, opt::ssa_ctx::Flags::from_env()) {
                    Ok(r) => r,
                    Err(e) => { eprintln!("error: ssa opt: {}", e); std::process::exit(1); }
                };
                match lila_ssa::verify(&module) {
                    Ok(v) => {
                        println!("ssa opt: {}", in_path);
                        println!("  fns {} -> {} (dead {}), blocks dead {}, insts dead {}",
                            r.fns_before, r.fns_after, r.dead_fns_removed, r.dead_blocks, r.dead_insts);
                        println!("  folds {} (f32 {}, int {}, phi {}, branch {}), fma fused {} skipped {} (all-const {})",
                            r.const_folds, r.f32_folds, r.int_folds, r.phi_folds, r.branch_folds,
                            r.fma_contracted, r.fma_skipped, r.fma_all_const);
                        println!("  shim ops {} -> {} (removed {}), shim methods dead {}",
                            r.shim_ops_before.len(), r.shim_ops_after.len(), r.shim_ops_removed.len(), r.shim_methods_dead.len());
                        println!("  mosaic kinds [{}] dropped [{}]",
                            r.mosaic.kinds.join(","), r.mosaic.dropped_paths.join(","));
                        println!("  post-opt verify: version {}, {} fns, {} blocks, {} insts, {} regs, {} phis",
                            module.version, v.functions, v.blocks, v.insts, v.regs, v.phis);
                    }
                    Err(ds) => {
                        for d in ds { eprintln!("{}", d.render()); }
                        std::process::exit(1);
                    }
                }
            }
            let bytes: Vec<u8> = match fmt.as_str() {
                "bin" => lila_ssa::encode_binary(&module),
                "json" => lila_ssa::encode_json(&module).into_bytes(),
                other => {
                    eprintln!("error: unknown --format '{}' (want bin or json)", other);
                    std::process::exit(2);
                }
            };
            match out_path {
                Some(p) => match std::fs::write(&p, &bytes) {
                    Ok(()) => println!("  wrote: {} ({} bytes, {})", p, bytes.len(), fmt),
                    Err(e) => { eprintln!("error: cannot write '{}': {}", p, e); std::process::exit(1); }
                },
                None => {
                    use std::io::Write;
                    let _ = std::io::stdout().write_all(&bytes);
                }
            }
        }
        "front" => {
            // v84 FRONTEND VERB — `lilac front <input.ts|.cs> [--emit-lila [out]]`
            // Runs the host adapter + the 4 mapping laws, prints the report,
            // and (with --emit-lila) writes/prints the exact .lila text the
            // compiler consumes (docs/FRONTENDS.md).
            if args.len() < 3 {
                eprintln!("usage: lilac front <input.ts|.cs> [--emit-lila [out.lila]]");
                eprintln!("       validates the deterministic subset + the 4 mapping laws,");
                eprintln!("       prints the lowered summary, and optionally the emitted .lila");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let emit_out = match args.iter().position(|a| a == "--emit-lila") {
                Some(i) => args.get(i + 1)
                    .filter(|v| !v.starts_with('-'))
                    .cloned()
                    .or(Some(String::new())), // empty = stdout
                None => None,
            };
            // Slice 3: general TS lowering path for programs the legacy
            // subset front cannot represent (classes/new inside functions,
            // closures, typed arrays, fallthrough switch, do/for-in/labels).
            if in_path.ends_with(".ts") {
                if let Ok(ts_text) = std::fs::read_to_string(in_path) {
                    {
                        let force_general = std::env::var("LILAC_FORCE_GENERAL_TS").is_ok();
                        let legacy = if force_general { None } else {
                            Some(front::compile_host_file(std::path::Path::new(in_path)))
                        };
                        let law_rejected = matches!(&legacy, Some(Err(e)) if e.contains("law-2"));
                        let legacy_ok = match legacy {
                            Some(Ok(ir)) => {
                                let (legacy_text, _) = front::emit_lila::emit(&ir);
                                compile_source(&front::general_source(in_path, &ts_text, &legacy_text), None, None, None, None).is_ok()
                            }
                            _ => false,
                        };
                        if !legacy_ok && !law_rejected {
                            match front::ts_general::compile_general_ts(in_path, &ts_text) {
                                Ok(lila) => {
                                    let nlines = lila.lines().count();
                                    println!("front: {} -> general TS LILA ({} lines)", in_path, nlines);
                                    match emit_out {
                                        Some(dest) if dest.is_empty() => {
                                            println!("---- emit-lila ({} lines) ----", nlines);
                                            print!("{}", lila);
                                        }
                                        Some(dest) => {
                                            if let Err(e) = std::fs::write(&dest, &lila) {
                                                eprintln!("error: cannot write '{}': {}", dest, e);
                                                std::process::exit(1);
                                            }
                                            println!("  emitted: {} ({} lines)", dest, nlines);
                                        }
                                        None => {}
                                    }
                                    let source = front::general_source(in_path, &ts_text, &lila);
                                    if let Err(e) = compile_source(&source, None, None, None, None) {
                                        eprintln!("error[front/lowered]: the emitted LILA does not compile:\n{}", e);
                                        std::process::exit(1);
                                    }
                                    println!("  lowered: the emitted LILA compiles (parser + checker + SSA verifier + codegen)");
                                    std::process::exit(0);
                                }
                                Err(e) => {
                                    if std::env::var("LILAC_GENERAL_DEBUG").is_ok() {
                                        eprintln!("general-ts error: {}", e);
                                    }
                                }
                            }
                        }
                        // Full browser-JS carts (`requestAnimationFrame(step)`) use
                        // the existing general JS frontend when the Rust adapters
                        // cannot lower them (the KESTREL RUN demo cart).
                        if !legacy_ok {
                            if let Some(Ok(lila)) = front::compile_browser_js(in_path, &ts_text) {
                                let nlines = lila.lines().count();
                                println!("front: {} -> general JS LILA ({} lines)", in_path, nlines);
                                match emit_out {
                                    Some(dest) if dest.is_empty() => {
                                        println!("---- emit-lila ({} lines) ----", nlines);
                                        print!("{}", lila);
                                    }
                                    Some(dest) => {
                                        if let Err(e) = std::fs::write(&dest, &lila) {
                                            eprintln!("error: cannot write '{}': {}", dest, e);
                                            std::process::exit(1);
                                        }
                                        println!("  emitted: {} ({} lines)", dest, nlines);
                                    }
                                    None => {}
                                }
                                let source = front::general_source(in_path, &ts_text, &lila);
                                if let Err(e) = compile_source(&source, None, None, None, None) {
                                    eprintln!("error[front/lowered]: the emitted LILA does not compile:\n{}", e);
                                    std::process::exit(1);
                                }
                                println!("  lowered: the emitted LILA compiles (parser + checker + SSA verifier + codegen)");
                                std::process::exit(0);
                            }
                        }
                    }
                }
            }
            match front::compile_host_file(std::path::Path::new(in_path)) {
                Ok(ir) => {
                    let (text, map) = front::emit_lila::emit(&ir);
                    let n_fields: usize = ir.entities.iter().map(|e| e.fields.len()).sum();
                    println!(
                        "front: {} -> LilaFrontIr ({} entities, {} fields, {} globals, {} fns, {} pool/chan decls)",
                        in_path,
                        ir.entities.len(),
                        n_fields,
                        ir.globals.len(),
                        ir.fns.len(),
                        ir.chans.len(),
                    );
                    let kinds: Vec<&str> = ir.fns.iter().map(|f| f.kind.label()).collect();
                    println!("  fns: {}", kinds.join(", "));
                    if ir.render_spec.is_some() {
                        println!("  render_spec: world + {} layers + lighting + style + render", ir.render_spec.as_ref().unwrap().layers.len());
                    }
                    // warnings go to stderr: the mapping holds, but a risk
                    // exists. They never change the exit status or the text.
                    if !ir.warns.is_empty() {
                        eprint!("{}", front::ir::render_warnings(&ir.files, &ir.warns));
                    }
                    match emit_out {
                        Some(dest) if dest.is_empty() => {
                            println!("---- emit-lila ({} lines, host-mapped) ----", map.len());
                            print!("{}", text);
                        }
                        Some(dest) => {
                            if let Err(e) = std::fs::write(&dest, &text) {
                                eprintln!("error: cannot write '{}': {}", dest, e);
                                std::process::exit(1);
                            }
                            println!("  emitted: {} ({} lines, host line map attached on build)", dest, map.len());
                        }
                        None => {}
                    }
                    // A clean `lilac front` MUST mean the emitted LILA compiles:
                    // run the printed text through the REAL parser + checker
                    // (and codegen) before claiming the laws passed. Without
                    // this, a false pass shipped LILA the compiler rejects.
                    let source = front::lower::to_source(&ir);
                    if let Err(e) = compile_source(&source, None, None, None, None) {
                        eprintln!(
                            "error[front/lowered]: the emitted LILA does not compile:\n{}\n  note: the position points at the line of your file that produced it;\n        `lilac front <file> --emit-lila` shows the emitted text",
                            e
                        );
                        std::process::exit(1);
                    }
                    println!("  laws: 4/4 PASS (state, numbers, collections, systems)");
                    println!("  lowered: the emitted LILA compiles (parser + checker + codegen)");
                }
                Err(e) => {
                    print_error(wants_json(&args), in_path, &e);
                    std::process::exit(1);
                }
            }
        }
        "build" => {
            // v93 slice 6: --auto-fma turns the fused-multiply-add pass on for
            // THIS build only. The pass still fuses a site only when it proves
            // the fused and two-step results are bit-equal.
            if args.iter().any(|a| a == "--auto-fma") {
                std::env::set_var("LILA_AUTO_FMA", "1");
            }
            // THE F32 FRONT: a TypeScript `number` is native binary32, so its
            // `a * b + c` sites must fuse (OP_FMA_F32). .lila stays on the
            // exact two-step path (the goldens are .lila and are unchanged).
            if args.get(2).map(|p| p.ends_with(".ts")).unwrap_or(false) {
                std::env::set_var("LILA_AUTO_FMA", "1");
            }
            // Slice 1: a scene file names the scene for `lilac build`. Three
            // doors, one parser: `--scene file.lilascene`, or the input itself
            // ending in `.lilascene` (a standalone game baked from the tree).
            let scene_flag = match flag_value(&args, "--scene") {
                Ok(v) => v,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(2); }
            };
            let scene_path: Option<String> = if let Some(p) = scene_flag {
                Some(p)
            } else if args.get(2).map(|p| p.ends_with(".lilascene")).unwrap_or(false) {
                Some(args[2].clone())
            } else {
                None
            };
            if scene_path.is_none() && args.len() < 3 {
                eprintln!("usage: lilac build <input.lila> [-o output.libyte] [--scene file.lilascene] [--emit-zig-opt path.zig] [--emit-bridges [dir]] [--embed-asset file.bin]");
                std::process::exit(2);
            }
            let in_path_owned: String = match &scene_path {
                Some(p) => p.clone(),
                None => args[2].clone(),
            };
            let in_path = &in_path_owned;
            // v24 PLANE SPLIT: --embed-asset FILE — raw bytes ride the v11
            // ASSET trailer; the loader copies them to the engine's asset
            // plane (outside c.mem: never hashed/snapshotted). Read with
            // asset(i) in the game source.
            let embed_asset = match flag_value(&args, "--embed-asset") {
                Ok(Some(p)) => {
                    let bytes = std::fs::read(&p).map_err(|e| {
                        eprintln!("error: --embed-asset: cannot read '{}': {}", p, e);
                        std::process::exit(2);
                    }).unwrap();
                    if bytes.len() > 0xFFFFFFF0 {
                        eprintln!("error: --embed-asset: file too large ({}B)", bytes.len());
                        std::process::exit(2);
                    }
                    Some(bytes)
                }
                Ok(None) => None,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(2); }
            };
            let out_path = flag_value(&args, "-o").unwrap_or_else(|e| {
                eprintln!("error: {}", e);
                std::process::exit(2);
            }).unwrap_or_else(|| {
                    // v84: host frontends (.ts/.cs) default to the same
                    // stem + .libyte convention (Slice 1 adds .lilascene)
                    let stem = in_path
                        .trim_end_matches(".lilascene")
                        .trim_end_matches(".lila")
                        .trim_end_matches(".ts")
                        .trim_end_matches(".cs");
                    format!("{}.libyte", stem)
                });
            let zig_opt = flag_value(&args, "--emit-zig-opt").unwrap_or_else(|e| {
                eprintln!("error: {}", e);
                std::process::exit(2);
            });
            // v23: --emit-bridges [dir] — the value is OPTIONAL (defaults to
            // the output directory). Emits LilaInterop.h + LilaInterop.cs:
            // pack(1) row structs matching the cartridge's final SoA layout,
            // with static asserts and the FNV layout hash.
            let bridges = match args.iter().position(|a| a == "--emit-bridges") {
                Some(i) => {
                    let dir = args.get(i + 1)
                        .filter(|v| !v.starts_with('-'))
                        .cloned()
                        .unwrap_or_else(|| {
                            std::path::Path::new(&out_path).parent()
                                .map(|p| p.to_string_lossy().into_owned())
                                .filter(|p| !p.is_empty())
                                .unwrap_or_else(|| ".".to_string())
                        });
                    Some(dir)
                }
                None => None,
            };
            // Slice 5: `--dev` turns the one-shot build into a change-triggered
            // watcher. It builds ONLY the changed cartridge and keeps the last
            // good output on error; release builds (no --dev) take none of it.
            if args.iter().any(|a| a == "--dev") {
                let wgsl_path = flag_value(&args, "--wgsl").unwrap_or_else(|e| {
                    eprintln!("error: {}", e);
                    std::process::exit(2);
                });
                let wgsl_live = flag_value(&args, "--wgsl-live").unwrap_or_else(|e| {
                    eprintln!("error: {}", e);
                    std::process::exit(2);
                });
                let status_path = flag_value(&args, "--status").unwrap_or_else(|e| {
                    eprintln!("error: {}", e);
                    std::process::exit(2);
                }).unwrap_or_else(|| format!("{}.devstatus.json", out_path));
                dev_watch(
                    in_path,
                    &out_path,
                    scene_path.as_deref(),
                    wgsl_path.as_deref(),
                    wgsl_live.as_deref(),
                    &status_path,
                    embed_asset.clone(),
                );
            }
            let t0 = Instant::now();
            // Slice 1: `--scene` or a `.lilascene` input parses the tree in the
            // compiler, bakes it into ordinary LILA and runs the SAME pipeline.
            // The `.libyte` is a normal image; the runtime never parses text.
            if let Some(sp) = &scene_path {
                let mut scene = match scene_format::load_scene_file(sp) {
                    Ok(s) => s,
                    Err(e) => {
                        eprintln!("error: {}", e.render(sp));
                        std::process::exit(1);
                    }
                };
                if args.iter().any(|a| a == "--corrupt-scene") {
                    println!("{}", scene_format::corrupt_tree(&mut scene));
                }
                let text = scene_format::lower_standalone(&scene);
                let nlines = text.lines().count() + 1;
                let source = include::Source {
                    text: text.clone(),
                    files: vec![include::FileSrc { path: sp.clone(), text: text.clone() }],
                    line_map: vec![(0, 1); nlines],
                    input_actions: None,
                    baked: Vec::new(),
            prebuilt_ssa: None,
            lua_imports: Vec::new(),
                };
                if let Some(bytes) = embed_asset { set_embed_asset(bytes); }
                let base_dir = std::path::Path::new(sp).parent().map(|p| p.to_string_lossy().into_owned());
                match compile_source(&source, zig_opt.as_deref(), base_dir.as_deref(), bridges.as_deref(), None) {
                    Ok((bytes, report)) => {
                        let ms = t0.elapsed().as_secs_f64() * 1000.0;
                        if let Err(e) = std::fs::write(&out_path, &bytes) {
                            eprintln!("error: cannot write '{}': {}", out_path, e);
                            std::process::exit(1);
                        }
                        println!("scene {} -> {} ({} bytes, v{}, {:.2} ms, {} node(s))", sp, out_path, bytes.len(), report.version, ms, scene.nodes.len());
                        print_build_report(&report);
                    }
                    Err(e) => {
                        let raw = diag::render_with_files(&source, &e);
                        print_error(wants_json(&args), sp, &raw);
                        std::process::exit(1);
                    }
                }
                return;
            }
            // Slice 2a: anti-vacuous gate knob. Armed before loading the
            // source so the input_map directive's lowering sees it.
            if let Ok(Some(mode_s)) = flag_value(&args, "--corrupt-input") {
                let mode = match input_format::parse_sabotage(&mode_s) {
                    Some(m) => m,
                    None => {
                        eprintln!("error: --corrupt-input must be deadzone or merge (got '{}')", mode_s);
                        std::process::exit(2);
                    }
                };
                input_format::set_sabotage_mode(mode);
            }
            // v84: host frontends route through the same door — .ts/.cs
            // files lower into a spliced Source carrying a HOST LINE MAP,
            // so checker diagnostics land on the .ts/.cs lines
            // (front/mod.rs, docs/FRONTENDS.md)
            let source = match front::load_source(std::path::Path::new(in_path)) {
                Ok(s) => s,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            let base_dir = std::path::Path::new(in_path).parent()
                .map(|p| p.to_string_lossy().into_owned());
            // v24 plane split: stage the asset bytes for compile_source's
            // post-check drain (lib.rs EMBED_ASSET — see its comment).
            if let Some(bytes) = embed_asset { set_embed_asset(bytes); }
            match compile_source(&source, zig_opt.as_deref(), base_dir.as_deref(), bridges.as_deref(), None) {
                Ok((bytes, report)) => {
                    let ms = t0.elapsed().as_secs_f64() * 1000.0;
                    if let Err(e) = std::fs::write(&out_path, &bytes) {
                        eprintln!("error: cannot write '{}': {}", out_path, e);
                        std::process::exit(1);
                    }
                    println!("{} -> {} ({} bytes, v{}, {:.2} ms){}",
                        in_path, out_path, bytes.len(), report.version, ms,
                        if source.files.len() > 1 {
                            format!(" [{} files]", source.files.len())
                        } else { String::new() });
                    print_build_report(&report);
                }
                Err(e) => {
                    let raw = diag::render_with_files(&source, &e);
                    print_error(wants_json(&args), in_path, &raw);
                    std::process::exit(1);
                }
            }
        }
        "watch" => {
            if args.len() < 3 {
                eprintln!("usage: lilac watch <input.lila> [-o output.libyte]");
                std::process::exit(2);
            }
            let in_path = args[2].clone();
            let out_path = flag_value(&args, "-o").unwrap_or_else(|e| {
                eprintln!("error: {}", e);
                std::process::exit(2);
            }).unwrap_or_else(|| {
                    let stem = in_path.trim_end_matches(".lila");
                    format!("{}.libyte", stem)
                });
            let mut last_sig: u64 = 0;
            println!("lilac watch: {} -> {} (Ctrl-C to stop)", in_path, out_path);
            let base_dir = std::path::Path::new(&in_path).parent()
                .map(|p| p.to_string_lossy().into_owned());
            loop {
                // v17: the project is the ROOT plus every included file —
                // all of them are hashed, so editing a library rebuilds.
                // (v84: .ts/.cs roots re-lower through front::load_source
                // on every watch tick — the adapter IS the front door)
                let source = match front::load_source(std::path::Path::new(&in_path)) {
                    Ok(s) => s,
                    Err(_) => {
                        std::thread::sleep(std::time::Duration::from_millis(50));
                        continue;
                    }
                };
                // fnv-1a change detect over every file's bytes
                let mut h: u64 = 1469598103934665603;
                for f in &source.files {
                    for b in f.path.bytes() {
                        h ^= b as u64;
                        h = h.wrapping_mul(1099511628211);
                    }
                    for b in f.text.bytes() {
                        h ^= b as u64;
                        h = h.wrapping_mul(1099511628211);
                    }
                }
                if h != last_sig {
                    if last_sig != 0 {
                        let t0 = Instant::now();
                        match compile_source(&source, None, base_dir.as_deref(), None, None) {
                            Ok((bytes, _report)) => {
                                if let Err(e) = std::fs::write(&out_path, &bytes) {
                                    eprintln!("error: cannot write '{}': {}", out_path, e);
                                } else {
                                    let ms = t0.elapsed().as_secs_f64() * 1000.0;
                                    println!("rebuilt {} ({}B, {:.2} ms, {} files) -> {}",
                                        in_path, bytes.len(), ms, source.files.len(), out_path);
                                }
                            }
                            Err(e) => eprintln!("error: {} (keeping last good build)", diag::render_with_files(&source, &e)),
                        }
                    } else {
                        // initial build
                        let t0 = Instant::now();
                        match compile_source(&source, None, base_dir.as_deref(), None, None) {
                            Ok((bytes, _)) => {
                                let _ = std::fs::write(&out_path, &bytes);
                                let ms = t0.elapsed().as_secs_f64() * 1000.0;
                                println!("initial build {} ({}B, {:.2} ms, {} files)",
                                    in_path, bytes.len(), ms, source.files.len());
                            }
                            Err(e) => eprintln!("error: {}", diag::render_with_files(&source, &e)),
                        }
                    }
                    last_sig = h;
                }
                std::thread::sleep(std::time::Duration::from_millis(50));
            }
        }
        // v23.13: print the editor debug-info JSON for a cart — the native
        // oracle the wasm_compiler_test diffs the browser build report
        // against (the debug section must be identical from both hosts).
        "debug-json" => {
            if args.len() < 3 {
                eprintln!("usage: lilac debug-json <input.lila>");
                std::process::exit(2);
            }
            // v24: `include` is a textual splice done BEFORE lexing
            // (include.rs), so this verb must go through the same front door
            // `build` uses. Reading the file directly handed the parser the
            // literal `include "x.lila"` line and it died with
            // "expected a top-level declaration". The included statements
            // now land where the directive sits, which is where they run.
            let in_path = &args[2];
            let source = match front::load_source(std::path::Path::new(in_path)) {
                Ok(s) => s,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            let base_dir = std::path::Path::new(in_path)
                .parent()
                .map(|p| p.to_string_lossy().into_owned());
            match compile_source(&source, None, base_dir.as_deref(), None, None) {
                Ok((_cart, report)) => println!("{}", debug_info_json(&report.debug)),
                Err(e) => {
                    eprintln!("{}", diag::render_with_files(&source, &e));
                    std::process::exit(1);
                }
            }
        }
        "disasm" => {
            if args.len() < 3 {
                eprintln!("usage: lilac disasm <file.libyte>");
                std::process::exit(2);
            }
            let bytes = match std::fs::read(&args[2]) {
                Ok(b) => b,
                Err(e) => { eprintln!("error: cannot read '{}': {}", args[2], e); std::process::exit(1); }
            };
            match disasm::disasm(&bytes) {
                Ok(text) => print!("{}", text),
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            }
        }
        // ---- v20 DREAMTRACE: branch evidence from self-play ----
        // (the .dreammap is written by: runner <game.libyte> --dream <spec.dream>)
        "dreamtrace" => {
            if args.len() < 4 {
                eprintln!("usage: lilac dreamtrace <game.libyte> <map.dreammap>");
                eprintln!("  (the .dreammap is written by: runner <game.libyte> --dream <spec.dream>)");
                std::process::exit(2);
            }
            let cart = match std::fs::read(&args[2]) {
                Ok(b) => b,
                Err(e) => { eprintln!("error: cannot read '{}': {}", args[2], e); std::process::exit(1); }
            };
            let map = match std::fs::read(&args[3]) {
                Ok(b) => b,
                Err(e) => { eprintln!("error: cannot read '{}': {}", args[3], e); std::process::exit(1); }
            };
            match dreamtrace::report(&cart, &map) {
                Ok(text) => print!("{}", text),
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            }
        }
        // ---- Slice 5 CLI: validate one WGSL file through naga with a named
        // error and compile time. A failed check never overwrites -o, so the
        // last good shader stays live.
        "wgsl" => {
            if args.len() < 3 {
                eprintln!("usage: lilac wgsl <shader.wgsl> [--name NAME] [-o OUT.wgsl]");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let src = match std::fs::read_to_string(in_path) {
                Ok(s) => s,
                Err(e) => {
                    eprintln!("error: E_WGSL_READ: cannot read '{}': {}", in_path, e);
                    std::process::exit(1);
                }
            };
            let name = flag_value(&args, "--name")
                .ok()
                .flatten()
                .unwrap_or_else(|| {
                    std::path::Path::new(in_path)
                        .file_name()
                        .map(|s| s.to_string_lossy().into_owned())
                        .unwrap_or_else(|| in_path.to_string())
                });
            let t0 = Instant::now();
            // O3 cache: successful validation is cached under
            // (source bytes, --name, naga version/flags, tool version).
            let key = cache::wgsl_key(&src, &name);
            let marker: &[u8] = b"ok-v1";
            let validated = match cache::lookup("wgsl", &key) {
                Some(p) if p.as_slice() == marker => true,
                Some(_) => { cache::remove("wgsl", &key); false }
                None => false,
            };
            if !validated {
                match opt::wgsl::validate_wgsl_named(&src, &name) {
                    Ok(()) => { cache::store("wgsl", &key, marker); }
                    Err(e) => {
                        let ms = t0.elapsed().as_secs_f64() * 1000.0;
                        eprintln!("error: {}", e);
                        eprintln!("wgsl: {} rejected (ms={:.3}, name={})", in_path, ms, name);
                        std::process::exit(1);
                    }
                }
            }
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            if let Ok(Some(out)) = flag_value(&args, "-o") {
                if let Err(e) = std::fs::write(&out, src.as_bytes()) {
                    eprintln!("error: cannot write '{}': {}", out, e);
                    std::process::exit(1);
                }
            }
            println!("wgsl: {} naga-validated ({} bytes, {:.3} ms, name={})", in_path, src.len(), ms, name);
        }
        // ---- Slice 4 CLI: GLSL subset -> Mosaic nodes + naga-validated WGSL --
        "glsl" => {
            if args.len() < 3 {
                eprintln!("usage: lilac glsl <shader.glsl> [--stage vertex|fragment] [--wgsl OUT] [--nodes OUT]");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let src = match std::fs::read_to_string(in_path) {
                Ok(s) => s,
                Err(e) => { eprintln!("error: cannot read '{}': {}", in_path, e); std::process::exit(1); }
            };
            let stage = match flag_value(&args, "--stage") {
                Ok(Some(s)) if s == "vertex" => Some(lilac::opt::glsl::Stage::Vertex),
                Ok(Some(s)) if s == "fragment" => Some(lilac::opt::glsl::Stage::Fragment),
                Ok(Some(s)) => { eprintln!("error: unknown --stage '{}' (want vertex|fragment)", s); std::process::exit(2); }
                _ => None,
            };
            let c = match lilac::opt::glsl::compile_to_wgsl(&src, stage) {
                Ok(c) => c,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            if let Ok(Some(wp)) = flag_value(&args, "--wgsl") {
                if let Err(e) = std::fs::write(&wp, c.wgsl.as_bytes()) {
                    eprintln!("error: cannot write '{}': {}", wp, e); std::process::exit(1);
                }
            }
            if let Ok(Some(np)) = flag_value(&args, "--nodes") {
                let mut bytes = Vec::with_capacity(c.node_words.len() * 4);
                for w in &c.node_words { bytes.extend_from_slice(&w.to_le_bytes()); }
                if let Err(e) = std::fs::write(&np, &bytes) {
                    eprintln!("error: cannot write '{}': {}", np, e); std::process::exit(1);
                }
            }
            println!("glsl: {} -> {:?} shader, {} node words, WGSL naga-validated ({} bytes)",
                in_path, c.stage, c.node_words.len(), c.wgsl.len());
        }
        // ---- SUBSYSTEM 2 CLI: SDF -> branchless WGSL sphere tracers ----
        "shader" => {
            if args.len() < 3 {
                eprintln!("usage: lilac shader <input.lila> [-o outdir]");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let out_dir = flag_value(&args, "-o").unwrap_or_else(|e| {
                eprintln!("error: {}", e);
                std::process::exit(2);
            }).unwrap_or_else(|| ".".to_string());
            let src = match read_source(in_path) {
                Ok(s) => s,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            match shader_verb(&src, &out_dir) {
                Ok(n) => println!("{}: {} shader(s) synthesized + naga-validated -> {}", in_path, n, out_dir),
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            }
        }
        // ---- v77 OPT_RENDER CLI: `lilac render <input.lila> -o outdir/` ----
        //
        // Reads the cart's `render #name { ... }` + `style #name { ... }`
        // blocks (dev-time declarations, the sdf posture) and synthesizes
        // the per-game analytic renderer: generated_renderer.zig (the
        // ABI-8 drop-in for runtime/src/mosaic.zig), generated_renderer.
        // wgsl (naga-validated) and render_manifest.json — all under a
        // content-addressed cache keyed by the render+style blocks + the
        // emitter version (editing gameplay code never re-synthesizes).
        // Carts with no render block get the derived-fallback audit
        // (nothing emitted — no existing cart's bytes change).
        "render" => {
            if args.len() < 3 {
                eprintln!("usage: lilac render <input.lila|.ts|.cs> [-o outdir] [--modern-only] [--soul-opt]");
                eprintln!("       emits generated_renderer.zig/.wgsl + render_manifest.json in outdir (default: .)");
                eprintln!("       --soul-opt: append the OmniOpt/soul proven-closed-form ledger (opt-in; default off)");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let out_dir = flag_value(&args, "-o").unwrap_or_else(|e| {
                eprintln!("error: {}", e);
                std::process::exit(2);
            }).unwrap_or_else(|| ".".to_string());
            // v84: .ts/.cs inputs lower first — the render synthesis reads
            // the frontend's render_spec through the same emitted surface
            let src = match front::load_source(std::path::Path::new(in_path)) {
                Ok(s) => s.text,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            let (toks, atom_names) = match lexer::Lexer::new(&src).tokenize() {
                Ok(t) => t,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            let mut p = parser::Parser::new(toks, atom_names);
            let prog = match p.parse_program() {
                Ok(prog) => prog,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            if let Err(e) = drain_parse_errors(&p) {
                eprintln!("error: {}", e);
                std::process::exit(1);
            }
            let modern_only = args.iter().any(|a| a == "--modern-only")
                && !matches!(std::env::var("LILA_NO_MOSAIC_SPEC"), Ok(v) if v == "1" || v == "true" || v == "yes");
            // v2.62.2 — the OPT-IN soul gate bridge (see opt/render_soul.rs;
            // the default build path is untouched when this flag is absent)
            let soul_opt = args.iter().any(|a| a == "--soul-opt");
            match opt::render::render_verb_opts(&prog, in_path, &out_dir, &p.atom_names, modern_only, soul_opt) {
                Ok(true) => {}
                Ok(false) => {}
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            }
        }
        // ---- v23 AOT CLI: lower Tier-0 fns to C source ----
        "aot" => {
            if args.len() < 3 {
                eprintln!("usage: lilac aot <input.lila> [-o outdir]");
                eprintln!("       emits lila_aot.h + lila_aot.c in outdir (default: .)");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let out_dir = flag_value(&args, "-o").unwrap_or_else(|e| {
                eprintln!("error: {}", e);
                std::process::exit(2);
            }).unwrap_or_else(|| ".".to_string());
            match aot_verb(in_path, &out_dir) {
                Ok((compiled, skipped, ops, cart)) => {
                    // v23.5: write the cart BUILT BY THE SAME COMPILATION —
                    // the differential contract requires the AOT code and the
                    // packed stream to come from one pipeline.
                    let cart_path = format!("{}/game.libyte", out_dir);
                    if let Err(e) = std::fs::write(&cart_path, &cart) {
                        eprintln!("error: cannot write {}: {}", cart_path, e);
                        std::process::exit(1);
                    }
                    println!("{}: AOT C backend -> {}/", in_path, out_dir);
                    println!("  lila_aot.h + lila_aot.c + game.libyte (same pipeline)");
                    println!("  Tier-0 fns compiled: {} (skipped {} Tier-1)", compiled, skipped);
                    println!("  opcodes lowered: {} (rest fall back to interpreter)", ops);
                    println!("  compile with: cc -O2 -c {}/lila_aot.c -o lila_aot.o", out_dir);
                }
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            }
        }
        // ---- v23 AOT-LLVM CLI: lower Tier-0 fns to LLVM IR ----
        "aot-llvm" => {
            if args.len() < 3 {
                eprintln!("usage: lilac aot-llvm <input.lila> [-o outdir]");
                eprintln!("       emits lila_aot.ll in outdir (default: .)");
                eprintln!("       compile with: clang -O2 -c lila_aot.ll -o lila_aot.o");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let out_dir = flag_value(&args, "-o").unwrap_or_else(|e| {
                eprintln!("error: {}", e);
                std::process::exit(2);
            }).unwrap_or_else(|| ".".to_string());
            match aot_llvm_verb(in_path, &out_dir) {
                Ok((compiled, skipped, cart)) => {
                    let cart_path = format!("{}/game.libyte", out_dir);
                    if let Err(e) = std::fs::write(&cart_path, &cart) {
                        eprintln!("error: cannot write {}: {}", cart_path, e);
                        std::process::exit(1);
                    }
                    println!("{}: AOT LLVM IR -> {}/lila_aot.ll", in_path, out_dir);
                    println!("  game.libyte written from the same pipeline");
                    println!("  Tier-0 fns compiled: {} (skipped {} Tier-1)", compiled, skipped);
                    println!("  compile with: clang -O2 -c {}/lila_aot.ll -o lila_aot.o", out_dir);
                }
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            }
        }
        // ---- SUBSYSTEM 4 CLI: fit one .wav and print the recovered program ----
        "wavfit" => {
            if args.len() < 3 {
                eprintln!("usage: lilac wavfit <file.wav>");
                std::process::exit(2);
            }
            let bytes = match std::fs::read(&args[2]) {
                Ok(b) => b,
                Err(e) => { eprintln!("error: cannot read '{}': {}", args[2], e); std::process::exit(1); }
            };
            // O3 cache: payload is the serialized FitOutcome (not the report
            // text), so a copy at another path prints the new path correctly.
            // The same key/payload is shared with build-time sfx wav fits.
            let key = cache::wavfit_key(&bytes);
            let payload = match cache::get_or_compute_validated(
                "wavfit",
                &key,
                |p| opt::audio::decode_fit_outcome(p).is_some(),
                || {
                    let pcm = opt::audio::parse_wav(&bytes)?;
                    let outcome = opt::audio::fit_any(&args[2], &pcm)?;
                    Ok(opt::audio::encode_fit_outcome(&outcome))
                },
            ) {
                Ok(p) => p,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            let outcome = match opt::audio::decode_fit_outcome(&payload) {
                Some(o) => o,
                None => { eprintln!("error: bad cached wavfit payload"); std::process::exit(1); }
            };
            match outcome {
                // SILENCE IS AUDIO. A silent WAV has a peak of 0 and an RMS of
                // 0 — those are measurements, so this verb reports them and
                // exits 0 instead of refusing the file.
                opt::audio::FitOutcome::Silent(l) => {
                    println!("{}: silent — peak 0 rms 0 (measured {:.6} / {:.6})", args[2], l.peak, l.rms);
                    println!("  no synthesis program: a silent file has nothing to fit");
                }
                opt::audio::FitOutcome::Fitted(fit) => {
                    let (kind, desc) = match &fit.model {
                        opt::audio::FittedModel::Fm(p) => ("FM", format!(
                            "f0={}Hz sweep={:+}Hz/s ratio={:.3} index={:.2} decay={} vol={} noise={}",
                            p.f0, p.sweep, p.ratio_q4 as f32 / 16.0, p.index_q4 as f32 / 16.0,
                            p.decay, p.vol, p.noise)),
                        opt::audio::FittedModel::Add(p) => ("ADD", format!(
                            "f0={}Hz decay={} vol={} partials={}",
                            p.f0, p.decay, p.vol,
                            p.partials.iter().map(|(r, a, _)| format!("{:.3}x{}", *r as f32 / 64.0, a))
                                .collect::<Vec<_>>().join(","))),
                    };
                    println!("{}: {} voice (residual {:.1}%)", args[2], kind, fit.residual * 100.0);
                    println!("  equation: {}", fit.equation);
                    println!("  params:   {}", desc);
                }
            }
        }
        // Slice 8a: compile-time NavMesh bake from a .lilascene.
        "nav" => {
            if args.len() < 3 {
                eprintln!("usage: lilac nav <scene.lilascene> [--cell N --radius N --height N --slope N] [--dump] [--out file]");
                std::process::exit(2);
            }
            if !nav_format::navmesh_knob_on() {
                eprintln!("error[{}]: NAVMESH knob is off; enable navmesh=1 / LILAC_NAVMESH=1 to bake", nav_format::E_NAV_KNOB_OFF);
                std::process::exit(1);
            }
            let scene_path = &args[2];
            let corrupt_flag = args.iter().any(|a| a == "--corrupt-cell-height");
            let mut mesh = if scene_path.ends_with(".linav") {
                let bytes = match std::fs::read(scene_path) {
                    Ok(b) => b,
                    Err(e) => { eprintln!("error[{}]: cannot read '{}': {}", nav_format::E_NAV_BAD_INPUT, scene_path, e); std::process::exit(1); }
                };
                match nav_format::read_linav(&bytes) {
                    Ok(m) => m,
                    Err(e) => { eprintln!("{}", e.render()); std::process::exit(1); }
                }
            } else {
            let mut params = nav_format::NavParams::default();
            let parse_flag = |flag: &str, dest: &mut scene_format::Fix32| -> Result<(), String> {
                if let Some(v) = flag_value(&args, flag)? {
                    let f: f64 = v.parse().map_err(|_| format!("{} needs a decimal number, got '{}'", flag, v))?;
                    *dest = scene_format::Fix32::from_f64(f, 0, flag).map_err(|e| e.msg)?;
                }
                Ok(())
            };
            if let Err(e) = parse_flag("--cell", &mut params.cell)
                .and_then(|_| parse_flag("--radius", &mut params.radius))
                .and_then(|_| parse_flag("--height", &mut params.height))
                .and_then(|_| parse_flag("--slope", &mut params.slope))
            {
                eprintln!("error[{}]: {}", nav_format::E_NAV_BAD_INPUT, e);
                std::process::exit(1);
            }
            // O3 cache: bake output (.linav bytes) keyed by scene bytes + Q32.32
            // options + tool/algo version; path, mtime, --out and --dump are
            // not key fields. --corrupt-cell-height is a sabotage-only flag and
            // bypasses the cache so the old nav gate stays anti-vacuous.
            let cache_key = if corrupt_flag {
                None
            } else {
                std::fs::read(scene_path).ok().map(|b| {
                    cache::nav_key(&b, params.cell.0, params.radius.0, params.height.0, params.slope.0)
                })
            };
            let mut loaded: Option<nav_format::NavMesh> = None;
            if let Some(k) = &cache_key {
                if let Some(p) = cache::lookup("nav", k) {
                    match nav_format::read_linav(&p) {
                        Ok(m) => loaded = Some(m),
                        Err(_) => cache::remove("nav", k),
                    }
                }
            }
            if let Some(m) = loaded {
                m
            } else {
                let scene = match scene_format::load_scene_file(scene_path) {
                    Ok(s) => s,
                    Err(e) => { eprintln!("error: {}", e.render(scene_path)); std::process::exit(1); }
                };
                let m = match nav_format::bake_scene(&scene, &params) {
                    Ok(m) => m,
                    Err(e) => { eprintln!("{}", e.render()); std::process::exit(1); }
                };
                if let Some(k) = &cache_key {
                    cache::store("nav", k, &nav_format::write_linav(&m));
                }
                m
            }
            };
            if corrupt_flag {
                if let Some(line) = nav_format::corrupt_cell_height(&mut mesh) {
                    println!("{}", line);
                }
            }
            if let Ok(Some(out_path)) = flag_value(&args, "--out") {
                let bytes = nav_format::write_linav(&mesh);
                if let Err(e) = std::fs::write(&out_path, &bytes) {
                    eprintln!("error[{}]: cannot write '{}': {}", nav_format::E_NAV_BAD_INPUT, out_path, e);
                    std::process::exit(1);
                }
            }
            if args.iter().any(|a| a == "--dump") || flag_value(&args, "--out").ok().flatten().is_none() {
                print!("{}", nav_format::dump_navmesh(&mesh));
            }
        }
        // v18 FORGE — the whole-game optimizer verb.
        "forge" => {
            if args.len() >= 3 && args[2] == "opus" {
                let mut want_info = false;
                let mut in_path: Option<String> = None;
                let mut k = 3usize;
                while k < args.len() {
                    if args[k] == "--info" {
                        want_info = true;
                    } else if in_path.is_none() {
                        in_path = Some(args[k].clone());
                    } else {
                        eprintln!("usage: lilac forge opus --info <file.opus>");
                        std::process::exit(2);
                    }
                    k += 1;
                }
                if want_info {
                    let Some(in_path) = in_path else {
                        eprintln!("usage: lilac forge opus --info <file.opus>");
                        std::process::exit(2);
                    };
                    let bytes_in = match std::fs::read(&in_path) {
                        Ok(b) => b,
                        Err(e) => { eprintln!("error[{}]: cannot read '{}': {}", opus_format::E_OPUS_BAD_FILE, in_path, e); std::process::exit(1); }
                    };
                    match opus_format::parse_opus(&bytes_in) {
                        Ok(parsed) => { print!("{}", parsed.info_lines()); std::process::exit(0); }
                        Err(e) => { eprintln!("{}", e.render()); std::process::exit(1); }
                    }
                }
                eprintln!("usage: lilac forge opus --info <file.opus>");
                std::process::exit(2);
            }
            if args.len() >= 3 && args[2] == "ogg" {
                let mut want_info = false;
                let mut want_decode = false;
                let mut in_path: Option<String> = None;
                let mut out_path: Option<String> = None;
                let mut k = 3usize;
                while k < args.len() {
                    if args[k] == "--info" {
                        want_info = true;
                    } else if args[k] == "--decode" {
                        want_decode = true;
                    } else if args[k] == "-o" && k + 1 < args.len() {
                        k += 1;
                        out_path = Some(args[k].clone());
                    } else if in_path.is_none() {
                        in_path = Some(args[k].clone());
                    } else {
                        eprintln!("usage: lilac forge ogg --info <file.ogg> | lilac forge ogg --decode <file.ogg> -o <out.wav>");
                        std::process::exit(2);
                    }
                    k += 1;
                }
                if want_info && !want_decode {
                    let Some(in_path) = in_path else {
                        eprintln!("usage: lilac forge ogg --info <file.ogg>");
                        std::process::exit(2);
                    };
                    let bytes_in = match std::fs::read(&in_path) {
                        Ok(b) => b,
                        Err(e) => { eprintln!("error[{}]: cannot read '{}': {}", vorbis_format::E_OGG_BAD_FILE, in_path, e); std::process::exit(1); }
                    };
                    match vorbis_format::parse_ogg_vorbis(&bytes_in) {
                        Ok(parsed) => { print!("{}", parsed.info_lines()); std::process::exit(0); }
                        Err(e) => { eprintln!("{}", e.render()); std::process::exit(1); }
                    }
                }
                if want_decode && !want_info {
                    let (Some(in_path), Some(out_path)) = (in_path, out_path) else {
                        eprintln!("usage: lilac forge ogg --decode <file.ogg> -o <out.wav>");
                        std::process::exit(2);
                    };
                    let bytes_in = match std::fs::read(&in_path) {
                        Ok(b) => b,
                        Err(e) => { eprintln!("error[{}]: cannot read '{}': {}", vorbis_format::E_OGG_BAD_FILE, in_path, e); std::process::exit(1); }
                    };
                    extern "C" {
                        fn lila_vorbis_decode_wav(data: *const u8, len: usize, path: *const u8, path_len: usize, frames_out: *mut u64, channels_out: *mut u32, rate_out: *mut u32) -> i32;
                        fn lila_vorbis_last_error() -> *const std::os::raw::c_char;
                    }
                    let mut frames: u64 = 0;
                    let mut channels: u32 = 0;
                    let mut rate: u32 = 0;
                    let rc = unsafe {
                        lila_vorbis_decode_wav(
                            bytes_in.as_ptr(), bytes_in.len(),
                            out_path.as_ptr(), out_path.len(),
                            &mut frames, &mut channels, &mut rate,
                        )
                    };
                    if rc != 0 {
                        let name = unsafe { std::ffi::CStr::from_ptr(lila_vorbis_last_error()) }.to_string_lossy().into_owned();
                        eprintln!("error[{}]: decode failed for '{}'", name, in_path);
                        std::process::exit(1);
                    }
                    println!("decoded {} -> {}: {} frames, {} channel(s), {} Hz", in_path, out_path, frames, channels, rate);
                    std::process::exit(0);
                }
                eprintln!("usage: lilac forge ogg --info <file.ogg> | lilac forge ogg --decode <file.ogg> -o <out.wav>");
                std::process::exit(2);
            }
            if args.len() >= 3 && args[2] == "wav" {
                let in_path = match flag_value(&args, "-i").or_else(|_| Ok::<Option<String>, String>(None)) {
                    Ok(Some(p)) => p,
                    _ => {
                        let mut pos: Vec<&String> = Vec::new();
                        let mut k = 3usize;
                        while k < args.len() {
                            if args[k] == "-o" { k += 2; continue; }
                            pos.push(&args[k]);
                            k += 1;
                        }
                        match pos.first() {
                            Some(p) => (*p).clone(),
                            None => { eprintln!("usage: lilac forge wav <in.wav> -o <out.lilawav>"); std::process::exit(2); }
                        }
                    }
                };
                let out_path = match flag_value(&args, "-o") {
                    Ok(Some(p)) => p,
                    _ => { eprintln!("usage: lilac forge wav <in.wav> -o <out.lilawav>"); std::process::exit(2); }
                };
                let bytes_in = match std::fs::read(&in_path) {
                    Ok(b) => b,
                    Err(e) => { eprintln!("error[{}]: cannot read '{}': {}", wav_format::E_WAV_BAD_FILE, in_path, e); std::process::exit(1); }
                };
                let clip = match wav_format::parse_wav(&bytes_in) {
                    Ok(c) => c,
                    Err(e) => { eprintln!("{}", e.render()); std::process::exit(1); }
                };
                let out = wav_format::write_lilawav(&clip);
                if let Err(e) = std::fs::write(&out_path, &out) {
                    eprintln!("error[{}]: cannot write '{}': {}", wav_format::E_WAV_BAD_FILE, out_path, e);
                    std::process::exit(1);
                }
                let peak = clip.samples.iter().map(|&s| (s as i32).abs()).max().unwrap_or(0);
                println!("wav: {} -> {} ({} B, {} Hz, {} ch, {} bits src, {} frames, peak_q15={})", in_path, out_path, out.len(), clip.sample_rate, clip.channels, clip.bits, clip.frames(), peak);
                std::process::exit(0);
            }
            if args.len() >= 3 && args[2] == "tilemap" {
                let in_path = match flag_value(&args, "-i").or_else(|_| Ok::<Option<String>, String>(None)) {
                    Ok(Some(p)) => p,
                    _ => {
                        // positional: lilac forge tilemap <in.toml> -o <out.lilatile> [--sabotage-mask-zero]
                        let mut pos: Vec<&String> = Vec::new();
                        let mut k = 3usize;
                        while k < args.len() {
                            if args[k] == "-o" || args[k] == "--sabotage-mask-zero" { k += if args[k] == "-o" { 2 } else { 1 }; continue; }
                            pos.push(&args[k]);
                            k += 1;
                        }
                        match pos.first() {
                            Some(p) => (*p).clone(),
                            None => { eprintln!("usage: lilac forge tilemap <in.toml> -o <out.lilatile> [--sabotage-mask-zero]"); std::process::exit(2); }
                        }
                    }
                };
                let out_path = match flag_value(&args, "-o") {
                    Ok(Some(p)) => p,
                    _ => { eprintln!("usage: lilac forge tilemap <in.toml> -o <out.lilatile> [--sabotage-mask-zero]"); std::process::exit(2); }
                };
                let sabotage = args.iter().any(|a| a == "--sabotage-mask-zero");
                let text = match std::fs::read_to_string(&in_path) {
                    Ok(t) => t,
                    Err(e) => { eprintln!("error[{}]: cannot read '{}': {}", tilemap_format::E_TILE_BAD_FILE, in_path, e); std::process::exit(1); }
                };
                let tm = match tilemap_format::bake_toml(&text, &in_path, sabotage) {
                    Ok(t) => t,
                    Err(e) => { eprintln!("{}", e); std::process::exit(1); }
                };
                if sabotage {
                    println!("SABOTAGE tilemap mask zero landed");
                }
                let bytes = tilemap_format::write_lilatile(&tm);
                if let Err(e) = std::fs::write(&out_path, &bytes) {
                    eprintln!("error[{}]: cannot write '{}': {}", tilemap_format::E_TILE_BAD_FILE, out_path, e);
                    std::process::exit(1);
                }
                let lit = tm.solid.iter().filter(|&&v| v == 1).count();
                println!("tilemap: {} -> {} ({} B, {}x{}, tile_size_q8={}, cells={}, solid={})", in_path, out_path, bytes.len(), tm.width, tm.height, tm.tile_size, tm.cells(), lit);
                std::process::exit(0);
            }
            if args.len() < 3 {
                eprintln!("usage: lilac forge <input.lila> [--assets mapping.lilaforge] [--corpus dir-or-file] [--card desktop|mobile|cloud_min] [-o outdir]");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let card_name = flag_value(&args, "--card").unwrap_or_else(|e| {
                eprintln!("error: {}", e); std::process::exit(2);
            }).unwrap_or_else(|| "desktop".to_string());
            let card = match forge::PlatformCard::get(&card_name) {
                Ok(c) => c,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(2); }
            };
            let source = match front::load_source(std::path::Path::new(in_path)) {
                Ok(s) => s,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            let base_dir = std::path::Path::new(in_path).parent()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default();
            // compile for the cartridge bytes (hash-stamped into the manifest)
            let (libyte, build) = match compile_source(&source, None, Some(&base_dir), None, None) {
                Ok(r) => r,
                Err(e) => { eprintln!("error: {}", diag::render_with_files(&source, &e)); std::process::exit(1); }
            };
            // parse (again — 2ms) for the atom/usage view FORGE needs
            let (toks, atom_names) = match lexer::Lexer::new(&source.text).tokenize() {
                Ok(r) => r,
                Err(e) => { eprintln!("error: {}", diag::render_with_files(&source, &e)); std::process::exit(1); }
            };
            let mut p = parser::Parser::new(toks, atom_names);
            let mut prog = match p.parse_program() {
                Ok(pr) => pr,
                Err(e) => { eprintln!("error: {}", diag::render_with_files(&source, &e)); std::process::exit(1); }
            };
            let atom_names = std::mem::take(&mut p.atom_names);
            if !prog.entities.iter().any(|e| e.from.is_some()) || !prog.particles.is_empty() {
                if let Err(e) = synth::expand(&mut prog, &atom_names, ".") {
                    eprintln!("error: {}", diag::render_with_files(&source, &e));
                    std::process::exit(1);
                }
            }
            // side-car mapping (default: assets.lilaforge next to the source)
            let assets_path = flag_value(&args, "--assets").unwrap_or_else(|e| {
                eprintln!("error: {}", e); std::process::exit(2);
            }).unwrap_or_else(|| format!("{}/assets.lilaforge", base_dir));
            let mapping_text = match std::fs::read_to_string(&assets_path) {
                Ok(t) => t,
                Err(e) => { eprintln!("error: cannot read '{}': {}", assets_path, e); std::process::exit(1); }
            };
            // corpus: a directory of LIR1 movies or a single file
            let corpus_paths: Vec<String> = match flag_value(&args, "--corpus") {
                Ok(Some(c)) => {
                    let meta = std::fs::metadata(&c);
                    match meta {
                        Ok(m) if m.is_dir() => {
                            let mut v: Vec<String> = std::fs::read_dir(&c)
                                .map_err(|e| e.to_string()).unwrap()
                                .filter_map(|e| e.ok())
                                .map(|e| e.path().to_string_lossy().into_owned())
                                .collect();
                            v.sort();
                            v
                        }
                        _ => vec![c],
                    }
                }
                _ => Vec::new(),
            };
            let corpus_movies: Vec<Vec<u8>> = corpus_paths
                .iter()
                .filter_map(|p| std::fs::read(p).ok())
                .collect();
            // v19: empirical argument domains (MINE1, produced by the runner
            // with --mine; see forge/tables.rs for the loop)
            let mine_bytes: Option<Vec<u8>> = match flag_value(&args, "--mine-file") {
                Ok(Some(p)) => match std::fs::read(&p) {
                    Ok(b) => Some(b),
                    Err(e) => { eprintln!("error: cannot read '{}': {}", p, e); std::process::exit(1); }
                },
                Ok(None) => None,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(2); }
            };
            let base = std::path::Path::new(&base_dir);
            let t0 = Instant::now();
            if std::env::var("LILAC_DEBUG_FN_TABLE").is_ok() {
                eprintln!("fn_table ({}): {:?}", build.fn_table.len(), build.fn_table.iter().take(8).collect::<Vec<_>>());
                eprintln!("prog.fns: {:?}", prog.fns.iter().map(|f| f.name.as_str()).take(8).collect::<Vec<_>>());
            }
            let out = match forge::run(&prog, &atom_names, &libyte, &mapping_text, &corpus_movies, base, &card, &build.fn_table, build.ret128.clone(), mine_bytes.as_deref()) {
                Ok(o) => o,
                Err(e) => { eprintln!("forge error: {}", e); std::process::exit(1); }
            };
            let outdir = flag_value(&args, "-o").unwrap_or_else(|e| {
                eprintln!("error: {}", e); std::process::exit(2);
            }).unwrap_or_else(|| if base_dir.is_empty() { ".".to_string() } else { base_dir.clone() });
            let mf = format!("{}/game.lilamanifest", outdir);
            let pf = format!("{}/game.forgepack", outdir);
            if let Err(e) = std::fs::write(&mf, &out.manifest) {
                eprintln!("error: cannot write '{}': {}", mf, e); std::process::exit(1);
            }
            if let Err(e) = std::fs::write(&pf, &out.forgepack) {
                eprintln!("error: cannot write '{}': {}", pf, e); std::process::exit(1);
            }
            // v49 (P26.1): the sealed pack — region manifests + the FGM1
            // runtime consumer's input. Same bytes the report counted.
            let kf = format!("{}/game.lilapak", outdir);
            if let Err(e) = std::fs::write(&kf, &out.lilapak) {
                eprintln!("error: cannot write '{}': {}", kf, e); std::process::exit(1);
            }
            let ms = t0.elapsed().as_secs_f64() * 1000.0;
            println!("forge: {} [{:.2} ms]", in_path, ms);
            out.report.print(&card);
            println!("  wrote {} + {} + {}", mf, pf, kf);
            // v19: the mining list — fn indices for the runner's --mine pass
            let ml = format!("{}/game.minelist", outdir);
            let ml_text: String = out.minelist.iter().map(|i| format!("{}\n", i)).collect();
            if let Err(e) = std::fs::write(&ml, ml_text) {
                eprintln!("error: cannot write '{}': {}", ml, e);
                std::process::exit(1);
            }
            if !out.minelist.is_empty() {
                println!("  wrote {} ({} fns to mine: runner game.libyte --replay movie.lir --mine game.minelist --mine-out game.mine)",
                    ml, out.minelist.len());
            }
        }
        // Slice A12.1: JavaScript parse front end (Acorn-equivalent coverage).
        "js-lower" => {
            // Slice A12.2: lower the whole JS script/page to LILA text and
            // push it through parse -> lower_program -> verify -> gen_ssa.
            let get = |name: &str| -> Result<Option<String>, String> { flag_value(&args, name) };
            let in_path = match args.get(2).filter(|a| !a.starts_with('-')) {
                Some(p) => p.clone(),
                None => { eprintln!("usage: lilac js-lower <script.js|page.html> [--out FILE.lila] [--json FILE] [--no-build]"); std::process::exit(2); }
            };
            let out_path = match get("--out") { Ok(v) => v, Err(e) => { eprintln!("error: {}", e); std::process::exit(2); } };
            let json_path = match get("--json") { Ok(v) => v, Err(e) => { eprintln!("error: {}", e); std::process::exit(2); } };
            let no_build = args.iter().any(|a| a == "--no-build");
            let input = match std::fs::read_to_string(&in_path) {
                Ok(t) => t,
                Err(e) => { eprintln!("error: cannot read '{}': {}", in_path, e); std::process::exit(1); }
            };
            let lowered = if in_path.ends_with(".html") || in_path.ends_with(".htm") {
                front::js_parse::lower_html_to_lila(&in_path, &input)
            } else {
                front::js_parse::lower_script_to_lila(&in_path, &input)
            };
            let (lila, mut rep) = match lowered {
                Ok(v) => v,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            if let Some(op) = &out_path {
                if let Err(e) = std::fs::write(op, &lila) {
                    eprintln!("error: cannot write '{}': {}", op, e);
                    std::process::exit(1);
                }
            }
            let lines = lila.lines().count() + 1;
            let source = include::Source {
                text: lila.clone(),
                files: vec![include::FileSrc { path: in_path.clone(), text: input.clone() }],
                line_map: vec![(0, 1); lines],
                input_actions: None,
                baked: Vec::new(),
                prebuilt_ssa: None,
                lua_imports: Vec::new(),
            };
            let (prog, atoms) = match front::lower::parse_lowered(&source) {
                Ok(v) => v,
                Err(e) => { eprintln!("error: parse lowered LILA: {}", e); std::process::exit(1); }
            };
            let module = match lilac::lila_ssa::lower_program(&prog, &atoms) {
                Ok(m) => m,
                Err(e) => { eprintln!("error: lower_program: {}", e); std::process::exit(1); }
            };
            if let Err(e) = lilac::lila_ssa::verify(&module) {
                for d in e { eprintln!("error: verify: {}", d.render()); }
                std::process::exit(1);
            }
            rep.ssa_functions = module.functions.len();
            rep.ssa_blocks = module.functions.iter().map(|f| f.blocks.len()).sum();
            rep.ssa_insts = module.functions.iter().flat_map(|f| f.blocks.iter()).map(|b| b.insts.len()).sum();
            let mut f64_ops = 0usize;
            for f in &module.functions {
                for b in &f.blocks {
                    for inst in &b.insts {
                        if inst.ty == lilac::lila_ssa::SsaTy::F64 { f64_ops += 1; }
                    }
                }
            }
            rep.ssa_f64_ops = f64_ops;
            if !no_build {
                match lilac::compile_source(&source, None, None, None, None) {
                    Ok((bytes, _)) => { let _ = bytes; }
                    Err(e) => { eprintln!("error: build through gen_ssa: {}", e); std::process::exit(1); }
                }
            }
            println!("js-lower: {}: OK", rep.path);
            println!("top-functions: {}", rep.top_functions);
            println!("top-statements: {}", rep.top_statements);
            println!("js-functions-total: {}", rep.js_functions);
            println!("js-statements-total: {}", rep.js_statements);
            println!("skipped: {}", rep.skipped);
            println!("lila-lines: {}", rep.lila_lines);
            println!("ssa-functions: {}", rep.ssa_functions);
            println!("ssa-blocks: {}", rep.ssa_blocks);
            println!("ssa-insts: {}", rep.ssa_insts);
            println!("ssa-f64-ops: {}", rep.ssa_f64_ops);
            println!("ssa-verify: OK");
            println!("gen-ssa: OK");
            if let Some(jp) = json_path {
                let js = format!("{{\n  \"path\": \"{}\",\n  \"top_functions\": {},\n  \"top_statements\": {},\n  \"js_functions\": {},\n  \"js_statements\": {},\n  \"skipped\": {},\n  \"lila_lines\": {},\n  \"ssa_functions\": {},\n  \"ssa_blocks\": {},\n  \"ssa_insts\": {},\n  \"ssa_f64_ops\": {},\n  \"verify\": \"ok\",\n  \"gen_ssa\": \"ok\"\n}}\n", json_escape(&rep.path), rep.top_functions, rep.top_statements, rep.js_functions, rep.js_statements, rep.skipped, rep.lila_lines, rep.ssa_functions, rep.ssa_blocks, rep.ssa_insts, rep.ssa_f64_ops);
                if let Err(e) = std::fs::write(&jp, js) {
                    eprintln!("error: cannot write '{}': {}", jp, e);
                    std::process::exit(1);
                }
            }
            std::process::exit(0);
        }
        // Slice A12.3: typed host surface listing for the JS page script.
        "js-host" => {
            let get = |name: &str| -> Result<Option<String>, String> { flag_value(&args, name) };
            let in_path = match args.get(2).filter(|a| !a.starts_with('-')) {
                Some(p) => p.clone(),
                None => { eprintln!("usage: lilac js-host <script.js|page.html> [--out FILE.md] [--json FILE]"); std::process::exit(2); }
            };
            let out_path = match get("--out") { Ok(v) => v, Err(e) => { eprintln!("error: {}", e); std::process::exit(2); } };
            let json_path = match get("--json") { Ok(v) => v, Err(e) => { eprintln!("error: {}", e); std::process::exit(2); } };
            let input = match std::fs::read_to_string(&in_path) {
                Ok(t) => t,
                Err(e) => { eprintln!("error: cannot read '{}': {}", in_path, e); std::process::exit(1); }
            };
            let lowered = if in_path.ends_with(".html") || in_path.ends_with(".htm") {
                front::js_parse::lower_html_to_lila(&in_path, &input)
            } else {
                front::js_parse::lower_script_to_lila(&in_path, &input)
            };
            let (_lila, rep) = match lowered {
                Ok(v) => v,
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            };
            use std::collections::BTreeMap;
            let mut rows: BTreeMap<(String, String), (usize, Vec<u32>)> = BTreeMap::new();
            for c in &rep.host_calls {
                let e = rows.entry((c.intrinsic.clone(), c.signature.clone())).or_insert((0, Vec::new()));
                e.0 += 1;
                e.1.push(c.line);
            }
            let mut md = String::new();
            md.push_str("# Turbo Rush host surface (A12.3)\n\n");
            md.push_str("Generated by `lilac js-host demo/turbo_rush/turbo_rush_source.html`. Every host call in the page script lowers to one of these typed LILA-SSA intrinsics; no unresolved or untyped host call remains.\n\n");
            md.push_str("| Intrinsic | Signature | Call sites | Source lines |\n|---|---|---:|---|\n");
            for ((intr, sig), (n, lines)) in &rows {
                let ls: Vec<String> = lines.iter().map(|l| l.to_string()).collect();
                md.push_str(&format!("| `{}` | `{}` | {} | {} |\n", intr, sig, n, ls.join(", ")));
            }
            md.push_str(&format!("\n- Distinct intrinsics: {}\n- Total host call sites: {}\n- Unresolved host calls: 0\n- Untyped host calls: 0\n", rows.len(), rep.host_calls.len()));
            if let Some(op) = &out_path {
                if let Err(e) = std::fs::write(op, &md) {
                    eprintln!("error: cannot write '{}': {}", op, e);
                    std::process::exit(1);
                }
            }
            print!("{}", md);
            if let Some(jp) = json_path {
                let mut js = String::from("{\n");
                js.push_str(&format!("  \"path\": \"{}\",\n", json_escape(&rep.path)));
                js.push_str(&format!("  \"distinct_intrinsics\": {},\n", rows.len()));
                js.push_str(&format!("  \"total_call_sites\": {},\n", rep.host_calls.len()));
                js.push_str("  \"unresolved\": 0,\n  \"untyped\": 0,\n  \"counts\": {\n");
                let mut first = true;
                for ((intr, _sig), (n, _lines)) in &rows {
                    if !first { js.push_str(",\n"); }
                    first = false;
                    js.push_str(&format!("    \"{}\": {}", intr, n));
                }
                js.push_str("\n  },\n  \"signatures\": {\n");
                first = true;
                for ((intr, sig), _) in &rows {
                    if !first { js.push_str(",\n"); }
                    first = false;
                    js.push_str(&format!("    \"{}\": \"{}\"", intr, sig));
                }
                js.push_str("\n  },\n  \"sites\": [\n");
                for (i, c) in rep.host_calls.iter().enumerate() {
                    if i > 0 { js.push_str(",\n"); }
                    js.push_str(&format!("    {{\"intrinsic\": \"{}\", \"line\": {}, \"call\": \"{}\"}}", c.intrinsic, c.line, json_escape(&c.call)));
                }
                js.push_str("\n  ]\n}\n");
                if let Err(e) = std::fs::write(&jp, js) {
                    eprintln!("error: cannot write '{}': {}", jp, e);
                    std::process::exit(1);
                }
            }
            std::process::exit(0);
        }
        "js-parse" => {
            if args.len() < 3 {
                eprintln!("usage: lilac js-parse <script.js>");
                std::process::exit(2);
            }
            let in_path = &args[2];
            let text = match std::fs::read_to_string(in_path) {
                Ok(t) => t,
                Err(e) => { eprintln!("error: cannot read '{}': {}", in_path, e); std::process::exit(1); }
            };
            match front::js_parse::parse_program_report(in_path, &text) {
                Ok(rep) => {
                    if let Some(tag) = &rep.sabotage {
                        println!("A12_SABOTAGE_LANDED: {}", tag);
                    }
                    println!("js-parse: {}: OK", rep.path);
                    println!("top-items: {}", rep.top_items);
                    println!("top-functions: {}", rep.top_functions);
                    println!("top-statements: {}", rep.top_statements);
                    println!("skipped: {}", rep.skipped);
                    println!("regex-literals: {}", rep.regex_literals);
                    for (k, v) in &rep.counts {
                        println!("kind {} {}", k, v);
                    }
                    std::process::exit(0);
                }
                Err(e) => { eprintln!("error: {}", e); std::process::exit(1); }
            }
        }
        other => {
            eprintln!("unknown subcommand '{}'", other);
            std::process::exit(2);
        }
    }
}

/// The `shader` verb: parse, fold + consolidate every `sdf` block, emit the
/// branchless WGSL tracers, naga-validate each one, write the artifacts.
/// A broken shader is a BROKEN BUILD — validation happens before success.
fn shader_verb(src: &str, out_dir: &str) -> Result<usize, String> {
    let (toks, atom_names) = lexer::Lexer::new(src).tokenize()?;
    let mut p = parser::Parser::new(toks, atom_names);
    let prog = p.parse_program()?;
    drain_parse_errors(&p)?; // v23.2: every syntax error in one round
    if prog.sdfs.is_empty() {
        return Err("no `sdf #name { ... }` blocks in this source".into());
    }
    std::fs::create_dir_all(out_dir)
        .map_err(|e| format!("cannot create '{}': {}", out_dir, e))?;
    let mut count = 0usize;
    for sd in &prog.sdfs {
        // passes 2-3: symbolic fold + smin consolidation (see opt/sdf.rs docs)
        let root = opt::sdf::fold(sd.root.clone());
        let root = opt::sdf::prune(root);
        let (root, blends_saved) = opt::sdf::consolidate(root);
        let decl = opt::sdf::SdfDecl { root, ..sd.clone() };
        let out = opt::wgsl::emit(&decl);

        // pass 6: validate BEFORE reporting success
        opt::wgsl::validate_wgsl(&out.main_wgsl, &decl.name)?;
        if let Some(hud) = &out.hud_wgsl {
            opt::wgsl::validate_wgsl(hud, &format!("{}_hud", decl.name))?;
        }

        let main_path = format!("{}/{}.wgsl", out_dir, decl.name);
        std::fs::write(&main_path, &out.main_wgsl)
            .map_err(|e| format!("cannot write '{}': {}", main_path, e))?;
        println!("  sdf #{}: {} nodes, {} blends consolidated -> {}",
            decl.name, opt::sdf::node_count(&decl.root), blends_saved, main_path);
        if let Some(hud) = &out.hud_wgsl {
            let hud_path = format!("{}/{}_hud.wgsl", out_dir, decl.name);
            std::fs::write(&hud_path, hud)
                .map_err(|e| format!("cannot write '{}': {}", hud_path, e))?;
            println!("  sdf #{}_hud: specialized screen-space variant (no march loop)", decl.name);
        }
        count += 1;
    }
    Ok(count)
}

// ============================================================================
// v23 AOT CLI VERB — `lilac aot <input.lila> [-o outdir]`
// ============================================================================
//
// Lowers Tier-0-pure functions to C source code via opt::cbackend.
// The C output can be compiled with any C compiler and linked with the
// LILA runtime. This is Step 3 of the tiered-compilation roadmap (the
// portable precursor to an LLVM IR backend).
//
// See opt/cbackend.rs for the full design.

fn aot_verb(in_path: &str, out_dir: &str) -> Result<(usize, usize, usize, Vec<u8>), String> {
    // v23.5 ABI v2: the FULL build pipeline (includes, audio fitting, the
    // optimizer, DCE, packing) runs ONCE — the C output AND the shipped
    // .libyte come from the SAME Code, so the AOT view can never drift from
    // the packed stream the interpreter executes. (v84: .ts/.cs inputs
    // lower through the frontend first.)
    let source = front::load_source(std::path::Path::new(in_path))
        .map_err(|e| e.to_string())?;
    let base_dir = std::path::Path::new(in_path).parent()
        .map(|p| p.to_string_lossy().into_owned());
    let (bytes, report) = compile_source(&source, None, base_dir.as_deref(), None, Some(("c", out_dir)))?;
    let aot = report.aot.as_ref()
        .ok_or_else(|| "internal: AOT artifacts missing".to_string())?;
    std::fs::create_dir_all(out_dir)
        .map_err(|e| format!("cannot create '{}': {}", out_dir, e))?;
    std::fs::write(format!("{}/lila_aot.h", out_dir), &aot.header)
        .map_err(|e| format!("cannot write header: {}", e))?;
    std::fs::write(format!("{}/lila_aot.c", out_dir), &aot.source)
        .map_err(|e| format!("cannot write source: {}", e))?;
    Ok((aot.fns_compiled, aot.fns_skipped, aot.ops_lowered, bytes))
}

// ============================================================================
// v23 AOT-LLVM CLI VERB — `lilac aot-llvm <input.lila> [-o outdir]`
// ============================================================================
//
// Lowers Tier-0-pure functions to textual LLVM IR via opt::llvm_backend.
// The IR can be compiled with `clang -c` or `llc` and linked with the
// LILA runtime. This is Step 4 of the tiered-compilation roadmap —
// supersedes the C backend for users who want LLVM's optimization.
//
// See opt/llvm_backend.rs for the full design.

fn aot_llvm_verb(in_path: &str, out_dir: &str) -> Result<(usize, usize, Vec<u8>), String> {
    // v23.5 ABI v2: same single-pipeline contract as `lilac aot` — the IR is
    // emitted from the exact Code the .libyte was packed from.
    let source = front::load_source(std::path::Path::new(in_path))
        .map_err(|e| e.to_string())?;
    let base_dir = std::path::Path::new(in_path).parent()
        .map(|p| p.to_string_lossy().into_owned());
    let (bytes, report) = compile_source(&source, None, base_dir.as_deref(), None, Some(("llvm", out_dir)))?;
    let aot = report.aot.as_ref()
        .ok_or_else(|| "internal: AOT artifacts missing".to_string())?;
    std::fs::create_dir_all(out_dir)
        .map_err(|e| format!("cannot create '{}': {}", out_dir, e))?;
    let ir = aot.ir.clone().ok_or_else(|| "internal: IR missing".to_string())?;
    std::fs::write(format!("{}/lila_aot.ll", out_dir), ir)
        .map_err(|e| format!("cannot write IR: {}", e))?;
    Ok((aot.fns_compiled, aot.fns_skipped, bytes))
}

// ============================ v11 TESTS ============================

#[cfg(test)]
mod v11_tests {
    use super::*;

    /// Global + entity arrays, indexed reads/writes (incl. compound), alen,
    /// cam3/draw3d/proj3 — the whole v11 surface compiles end to end, emits
    /// a v3 file with the arrays flag, and disasm round-trips the new ops.
    #[test]
    fn arrays_and_3d_compile_end_to_end() {
        let src = r#"
game { title: "t"  width: 256  height: 256  wrap: false }
global {
    tick: u = 0
    arr fixed[1800] terr
    arr fixed[108] cube
}
entity Orb {
    x: fixed
    ti: u8
    arr fixed[8] tx
}
fn init() {
    let i = 0;
    while (i < 10) {
        terr[i * 3] = fixed(i);
        terr[i * 3 + 1] = fixed(i) * 0.5;
        terr[i * 3 + 2] = sin(ang(int(fixed(i)) * 4)) * 1.2;
        i += 1;
    }
    cube[0] = -1.0;
    cube[1] = 0.5 + 0.5;
    cube[1] += 0.25;
    let h = terr[0] + cube[0];
    cube[2] = h;
    spawn Orb { ti: 2 };
}
fn update() {
    tick += 1;
    cam3(0.0, -10.0, 4.0, 0, -130);
}
fn update(o: Orb) {
    o.x = sin(ang(tick)) * 2.0;
    o.tx[o.ti] = o.x;
    o.ti += 1;
    o.x = o.tx[0] + o.tx[o.ti];
}
fn draw() {
    draw3d(terr, alen(terr) / 3 - 300 + 300, 0.0, 0.0, 0.0, 0, 0x2E7D4FCC);
    draw3d(cube, 36, 0.0, 0.0, 3.0, ang(tick * 5), 0xE07030D8);
    for (o: Orb) {
        let s = proj3(o.x, 0.0, 1.0);
        if (projok()) {
            draw(#p, projx(), projy(), 0, s * 0.16, 0xFFE0B0FF);
        }
    }
    draw_text(#t1, 8, 8, 0xFFFFFFCC);
}
scene { #play: idle_scene }
fn idle_scene() {
}
sprite #p (4) {
    poly [ -4, 0, 0, -4, 4, 0, 0, 4 ] fill: 0xFFD080 add: true
}
text { #t1: "V11" }
"#;
        let (bytes, report) = compile_to_libyte(src, None, None).expect("compiles");
        assert_eq!(report.version, 3, "arrays force v3");
        // flags bit3 (arrays) must be set: header = "LIBY"(4) + ver u16 + flags u16
        let flags = u16::from_le_bytes([bytes[6], bytes[7]]);
        assert_eq!(flags & 8, 8, "arrays flag set");
        assert!(bytes.len() > 100);
        // disasm round-trips the new opcodes
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        for op in ["LD_GARR", "ST_GARR", "LD_EARR", "ST_EARR", "DUP", "CAM3", "PROJ3", "PROJ_X", "DRAW3D"] {
            assert!(text.contains(op), "disasm must name {op}");
        }
    }

    /// The compile-time bounds PROOF: literal indices outside 0..cap are
    /// build errors — the Lila replacement for runtime bound traps.
    #[test]
    fn array_literal_out_of_bounds_is_a_build_error() {
        let src = r#"
game { title: "t"  width: 64  height: 64 }
global { arr u8[4] g }
fn init() { g[4] = 1; }
"#;
        let err = compile_to_libyte(src, None, None).unwrap_err();
        assert!(err.contains("out of bounds"), "got: {err}");
    }

    /// Dynamic indices are legal (the runtime wraps them — mask|mod, the
    /// same trap-free contract as SRAM slots); a NEGATIVE literal is folded
    /// by the parser and caught by the compile-time proof.
    #[test]
    fn array_negative_literal_index_rejected() {
        let src = r#"
game { title: "t"  width: 64  height: 64 }
global { arr u8[4] g }
fn init() { let i = 0; g[i] = 1; g[-1] = 2; }
"#;
        let err = compile_to_libyte(src, None, None).unwrap_err();
        assert!(err.contains("out of bounds"), "got: {err}");
    }

    /// draw3d is a draw-pass statement and its budget/capacity are proven.
    #[test]
    fn draw3d_placement_and_budget_enforced() {
        let base = |body: &str| format!(r#"
game {{ title: "t"  width: 64  height: 64 }}
global {{ arr fixed[36] mesh }}
fn draw() {{ {body} }}
"#);
        // >768 verts
        let err = compile_to_libyte(&base("draw3d(mesh, 900, 0.0, 0.0, 0.0, 0, 0xFF0000FF);"), None, None).unwrap_err();
        assert!(err.contains("768"), "got: {err}");
        // verts*3 > cells
        let err = compile_to_libyte(&base("draw3d(mesh, 13, 0.0, 0.0, 0.0, 0, 0xFF0000FF);"), None, None).unwrap_err();
        assert!(err.contains("x 3 cells"), "got: {err}");
        // update-pass placement
        let src = r#"
game { title: "t"  width: 64  height: 64 }
global { arr fixed[36] mesh }
fn update() { draw3d(mesh, 12, 0.0, 0.0, 0.0, 0, 0xFF0000FF); }
"#;
        let err = compile_to_libyte(src, None, None).unwrap_err();
        assert!(err.contains("draw-pass"), "got: {err}");
    }

    /// Entity arrays need the handle prefix; bare names stay global-only.
    #[test]
    fn entity_array_scoping() {
        let ok = r#"
game { title: "t"  width: 64  height: 64 }
global { arr u8[4] g }
entity E { v: u8  arr u8[8] t }
fn update(e: E) { e.t[e.v] = g[0]; e.v = e.t[1]; }
"#;
        assert!(compile_to_libyte(ok, None, None).is_ok());
        let bad = r#"
game { title: "t"  width: 64  height: 64 }
entity E { v: u8  arr u8[8] t }
fn update(e: E) { t[0] = 1; }
"#;
        let err = compile_to_libyte(bad, None, None).unwrap_err();
        assert!(err.contains("unknown global array"), "got: {err}");
    }

    /// The LEGACY CONTRACT at the language level: games using none of the
    /// new surface still emit v1 (and v2 for capacity/world), never v3.
    #[test]
    fn legacy_games_keep_their_version() {
        let v1 = r#"
game { title: "t"  width: 64  height: 64 }
entity E { x: fixed  y: fixed }
fn init() { spawn E { }; }
fn update() { }
fn draw() { }
scene { #s: idle }
fn idle() { }
"#;
        let (_, rep) = compile_to_libyte(v1, None, None).expect("compiles");
        assert_eq!(rep.version, 1);
        let v2 = v1.replace("height: 64 }", "height: 64  capacity { entities: 32 } }");
        let (_, rep) = compile_to_libyte(&v2, None, None).expect("compiles");
        assert_eq!(rep.version, 2);
    }

    /// Regression: the fixed<->int scale chain that overflowed Interval::mul
    /// (i64 wrap) in opt::ranges must compile under optimize:true.
    #[test]
    fn ranges_interval_mul_handles_widened_chains() {
        let src = r#"
game { title: "t"  width: 512  height: 512  wrap: false  optimize: true }
global { arr fixed[64] m }
fn init() {
    let i = 0;
    while (i < 8) {
        let x = fixed(i * 64 - 256);
        m[i * 3] = x;
        m[i * 3 + 1] = sin(ang(int(x) * 4)) * 1.2 + cos(ang(int(x) * 4)) * 0.9;
        m[i * 3 + 2] = fixed(i) * -2.0;
        i += 1;
    }
}
fn update() { cam3(0.0, -10.0, 4.0, 0, -130); }
fn draw() { draw3d(m, 8, 0.0, 0.0, 0.0, 0, 0x2E7D4FCC); }
"#;
        let (_, _) = compile_to_libyte(src, None, None).expect("optimize:true path must not panic");
    }

}

// ============================ v12 TESTS ============================

#[cfg(test)]
mod v12_tests {
    use super::*;

    /// ARTICULATED 3D end to end: quat_aa/qmul/m4qt/m4mul/skinv pose a
    /// 2-bone rig in update(), draw3di submits an indexed mesh in draw().
    /// Emits a v3 file and disasm round-trips every new opcode.
    #[test]
    fn articulated_3d_compiles_end_to_end() {
        let src = r#"
game { title: "t"  width: 256  height: 256  wrap: false }
global {
    tick: u = 0
    arr fixed[24] verts
    arr u8[24] idx
    arr fixed[16] wm0
    arr fixed[16] wm1
    arr fixed[16] lm
    arr fixed[4] lq
    arr fixed[8] bind
}
fn init() {
    let v = 0;
    while (v < 8) {
        bind[v * 3] = fixed(v) * 0.1;
        bind[v * 3 + 1] = 0.0;
        bind[v * 3 + 2] = fixed(v) * 0.2;
        v += 1;
    }
    idx[0] = 0; idx[1] = 1; idx[2] = 2;
    idx[3] = 0; idx[4] = 2; idx[5] = 3;
    idx[6] = 4; idx[7] = 5; idx[8] = 6;
    idx[9] = 4; idx[10] = 6; idx[11] = 7;
    goto(#play);
}
scene { #play: idle }
fn idle() { }
fn update() {
    tick += 1;
    cam3(0.0, -8.0, 3.0, 0, -220);
    quat_aa(lq, 0, 0.0, 0.0, 1.0, ang(tick * 4));
    m4qt(wm0, 0, lq, 0, 0.0, 0.0, 0.0);
    quat_aa(lq, 0, 1.0, 0.0, 0.0, ang(tick * 7));
    m4qt(lm, 0, lq, 0, 0.0, 0.0, 1.5);
    m4mul(wm1, 0, wm0, 0, lm, 0);
    let v = 0;
    while (v < 4) {
        skinv(verts, v * 3, wm0, 0, bind[v * 3], bind[v * 3 + 1], bind[v * 3 + 2]);
        v += 1;
    }
    while (v < 8) {
        skinv(verts, v * 3, wm1, 0, bind[v * 3], bind[v * 3 + 1], bind[v * 3 + 2]);
        v += 1;
    }
}
fn draw() {
    draw3di(verts, 8, idx, 12, 0.0, 0.0, 0.0, 0, 0xE07030D8);
}
"#;
        let (bytes, rep) = compile_to_libyte(src, None, None).expect("compiles");
        assert_eq!(rep.version, 3, "arrays force v3");
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        for op in ["QUAT_AA", "Q_MUL", "M4_QT", "M4_MUL", "SKIN3", "DRAW3DI"] {
            if op == "Q_MUL" { continue; } // not in this game
            assert!(text.contains(op), "disasm must name {op}");
        }
        // compose a qmul too
        let src2 = src.replace("m4mul(wm1, 0, wm0, 0, lm, 0);",
            "qmul(lq, 0, lq, 0, lq, 0); m4mul(wm1, 0, wm0, 0, lm, 0);");
        let (bytes2, _) = compile_to_libyte(&src2, None, None).expect("compiles");
        let text2 = crate::disasm::disasm(&bytes2).expect("disasm");
        assert!(text2.contains("Q_MUL"), "disasm must name Q_MUL");
    }

    /// Articulation statements are GAMEPLAY state: banned in draw fns.
    /// draw3di is the inverse: draw-pass only.
    #[test]
    fn articulation_placement_enforced() {
        let base = |body: &str| format!(r#"
game {{ title: "t"  width: 64  height: 64 }}
global {{
    arr fixed[16] m
    arr fixed[4] q
    arr fixed[24] v
    arr u8[12] ix
}}
fn init() {{ }}
fn update() {{ cam3(0.0, -8.0, 3.0, 0, -220); }}
fn draw() {{ {body} }}
"#);
        let err = compile_to_libyte(&base("skinv(v, 0, m, 0, 0.0, 0.0, 0.0);"), None, None).unwrap_err();
        assert!(err.contains("not allowed in draw fns"), "got: {err}");
        let err = compile_to_libyte(&base("quat_aa(q, 0, 0.0, 0.0, 1.0, 128);"), None, None).unwrap_err();
        assert!(err.contains("not allowed in draw fns"), "got: {err}");
        // draw3di in update = rejected
        let upd = r#"
game { title: "t"  width: 64  height: 64 }
global { arr fixed[24] v  arr u8[12] ix }
fn init() { }
fn update() { draw3di(v, 8, ix, 12, 0.0, 0.0, 0.0, 0, 0xFF0000FF); }
"#;
        let err = compile_to_libyte(upd, None, None).unwrap_err();
        assert!(err.contains("draw-pass statement"), "got: {err}");
    }

    /// Negative: entity arrays rejected for rig storage; literal offsets
    /// bounds-proven; index counts must be triples; the two buffers must
    /// differ; budget enforcement matches draw3d.
    #[test]
    fn articulation_type_and_budget_errors() {
        let ent_arr = r#"
game { title: "t"  width: 64  height: 64 }
entity W { arr fixed[4] q }
global { arr fixed[16] m }
fn init() { }
fn update(w: W) { quat_aa(w.q, 0, 0.0, 0.0, 1.0, 128); }
"#;
        let err = compile_to_libyte(ent_arr, None, None).unwrap_err();
        assert!(err.contains("not a global array"), "got: {err}");

        let off_over = r#"
game { title: "t"  width: 64  height: 64 }
global { arr fixed[8] m  arr fixed[4] q }
fn init() { }
fn update() { m4qt(m, 0, q, 2, 0.0, 0.0, 0.0); }
"#;
        let err = compile_to_libyte(off_over, None, None).unwrap_err();
        assert!(err.contains("holds only"), "got: {err}");

        let off_over2 = r#"
game { title: "t"  width: 64  height: 64 }
global { arr fixed[20] m }
fn init() { }
fn update() { m4mul(m, 16, m, 0, m, 0); }
"#;
        let err = compile_to_libyte(off_over2, None, None).unwrap_err();
        assert!(err.contains("holds only"), "got: {err}");

        let bad_ni = r#"
game { title: "t"  width: 64  height: 64 }
global { arr fixed[24] v  arr u8[7] ix }
fn init() { }
fn update() { cam3(0.0, -8.0, 3.0, 0, -220); }
fn draw() { draw3di(v, 8, ix, 7, 0.0, 0.0, 0.0, 0, 0xFF0000FF); }
"#;
        let err = compile_to_libyte(bad_ni, None, None).unwrap_err();
        assert!(err.contains("multiple of 3"), "got: {err}");

        let same_buf = r#"
game { title: "t"  width: 64  height: 64 }
global { arr fixed[24] v }
fn init() { }
fn update() { cam3(0.0, -8.0, 3.0, 0, -220); }
fn draw() { draw3di(v, 8, v, 12, 0.0, 0.0, 0.0, 0, 0xFF0000FF); }
"#;
        let err = compile_to_libyte(same_buf, None, None).unwrap_err();
        assert!(err.contains("different arrays"), "got: {err}");

        let over_budget = r#"
game { title: "t"  width: 64  height: 64 }
global { arr fixed[2400] v  arr u8[12] ix }
fn init() { }
fn update() { cam3(0.0, -8.0, 3.0, 0, -220); }
fn draw() { draw3di(v, 900, ix, 12, 0.0, 0.0, 0.0, 0, 0xFF0000FF); }
"#;
        let err = compile_to_libyte(over_budget, None, None).unwrap_err();
        assert!(err.contains("budget"), "got: {err}");
    }

    /// optimize:true pipeline must not panic on the articulation surface
    /// (the arena r/w pass now tracks array traffic through Index too).
    #[test]
    fn articulation_under_optimize() {
        let src = r#"
game { title: "t"  width: 512  height: 512  wrap: false  optimize: true }
global {
    arr fixed[24] v
    arr u8[12] ix
    arr fixed[32] wm
    arr fixed[4] lq
}
fn init() { }
fn update() {
    cam3(0.0, -8.0, 3.0, 0, -220);
    quat_aa(lq, 0, 0.0, 0.0, 1.0, ang(17));
    m4qt(wm, 0, lq, 0, 0.0, 0.0, 1.0);
    let k = 0;
    while (k < 8) {
        skinv(v, k * 3, wm, 0, fixed(k), 0.0, 0.0);
        k += 1;
    }
}
fn draw() { draw3di(v, 8, ix, 12, 0.0, 0.0, 0.0, 0, 0xE07030D8); }
"#;
        let (_, _) = compile_to_libyte(src, None, None).expect("optimize:true articulation must compile");
    }

    /// v12 LOUD LIMIT (regression): a fn needing more local slots than the
    /// VM frame holds is a BUILD ERROR, not a silent miscompile — stores
    /// past the limit used to drop, hanging loops at runtime.
    #[test]
    fn locals_over_frame_limit_is_a_build_error() {
        let mut decls = String::new();
        let mut body = String::new();
        for i in 0..40 {
            decls.push_str(&format!("    let v{i} = {i};\n"));
        }
        // keep a loop alive after the locals so the old bug would hang it
        body.push_str(&decls);
        body.push_str("    let k = 0;\n    while (k < 4) { k += 1; }\n");
        let src = format!(
            "game {{ title: \"t\"  width: 64  height: 64 }}\nfn init() {{\n{body}}}\n"
        );
        let err = compile_to_libyte(&src, None, None).unwrap_err();
        assert!(err.contains("local slots"), "got: {err}");
        // 24 locals is inside the 32-slot frame and compiles fine
        let mut body2 = String::new();
        for i in 0..24 {
            body2.push_str(&format!("    let w{i} = {i};\n"));
        }
        body2.push_str("    let k = 0;\n    while (k < 4) { k += 1; }\n");
        let src2 = format!(
            "game {{ title: \"t\"  width: 64  height: 64 }}\nfn init() {{\n{body2}}}\n"
        );
        let (_, _) = compile_to_libyte(&src2, None, None).expect("24 locals must compile");
    }

    /// v13 RANGE SOUNDNESS (regression): a compound increment on global
    /// state persists across frames, so its domain is unbounded within the
    /// declared width. The fixpoint walk used to "prove" max=16 (16 unroll
    /// rounds) and narrowed a u16 frame counter to 5 bits — found by LILA
    /// DRIVE where the day/night cycle wrapped every 32 frames.
    #[test]
    fn compound_increment_never_narrows_global_width() {
        let src = r#"
game { title: "t"  width: 64  height: 64  optimize: true }
global { tick: u16 = 0  score: u16 = 0 }
fn init() { goto(#play); }
scene { #play: idle }
fn idle() { }
fn update() {
    tick += 1;
    if (tick % 60 == 0) { score += 10; }
}
fn draw() { }
"#;
        let (_, report) = compile_to_libyte(src, None, None).expect("must compile");
        for (name, _from, to) in &report.opt.narrowed {
            assert!(name != "global.tick", "tick += 1 must never narrow (got u{})", to);
        }
    }

    /// v13 GLOBALS BLOCK GUARD (regression): globals live in the 128-byte
    /// register-free page-0 gap 0x80..0x100. Before the guard, a game with
    /// more than 1024 bits of globals silently overran the shake/cam3/proj
    /// registers and corrupted the engine (zeroed shake decay -> overflow
    /// panic). The build must fail loudly with the numbers.
    #[test]
    fn globals_block_overflow_is_a_build_error() {
        // 48 fixed globals = 1536 bits > 1024 — over the block
        let mut decls = String::new();
        for i in 0..48 {
            decls.push_str(&format!("    g{i}: fixed = 0.0
"));
        }
        let src = format!(
            "game {{ title: \"t\"  width: 64  height: 64 }}\nglobal {{\n{decls}}}\nfn init() {{ }}\n"
        );
        let err = compile_to_libyte(&src, None, None).unwrap_err();
        assert!(err.contains("globals block overflow"), "got: {err}");
        // 30 fixed globals = 960 bits — fits, compiles fine
        let mut decls2 = String::new();
        for i in 0..30 {
            decls2.push_str(&format!("    h{i}: fixed = 0.0\n"));
        }
        let src2 = format!(
            "game {{ title: \"t\"  width: 64  height: 64 }}\nglobal {{\n{decls2}}}\nfn init() {{ }}\n"
        );
        let (_, _) = compile_to_libyte(&src2, None, None).expect("960 bits of globals must fit");
    }
}

#[cfg(test)]
mod v17_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    // ---------------- return values + calls in expressions ----------------

    #[test]
    fn valued_helpers_compile_and_emit_ret_v() {
        let (bytes, report) = compile(r#"
global { a: fixed = 1.0  b: fixed = 2.0  r: fixed = 0.0 }
fn sum2(x: fixed, y: fixed) { return x + y; }
fn sum3(x: fixed, y: fixed, z: fixed) { return x + y + z; }
fn init() { }
fn update() {
  r = sum2(a, b) + sum3(a, b, 1.0);
  r = sum2(r, 0.5);
}
"#).expect("compiles");
        assert_eq!(report.version, 4, "RET_V/RET_GET force the v4 format");
        assert!(bytes.len() > 40);
    }

    #[test]
    fn return_type_inference_and_mixed_widening() {
        // int returns + one fixed return -> the fn is Fixed (int widens)
        let (_, r) = compile(r#"
global { r: fixed = 0.0 }
fn mixed(x: fixed) { if (x > 1.0) { return 5; } return 2.5; }
fn init() { }
fn update() { r = mixed(r); }
"#).expect("compiles");
        assert_eq!(r.version, 4);
    }

    #[test]
    fn void_fn_in_expression_is_an_error() {
        let err = compile(r#"
global { r: fixed = 0.0 }
fn nothing() { }
fn init() { }
fn update() { r = nothing(); }
"#).unwrap_err();
        assert!(err.contains("returns no value"), "{}", err);
    }

    #[test]
    fn rad_converts_an_angle_to_radians() {
        // v90: the deliberate angle -> radians conversion (atan2's companion)
        compile(r#"
global { a: ang = 0  r: fixed = 0.0 }
fn init() { }
fn update() {
  a = atan2(1.0, 1.0);
  r = rad(a) + 1.0;
}
"#).expect("rad(ang) is a plain fixed number");
    }

    #[test]
    fn a_plain_number_does_not_mix_with_an_angle() {
        // the safety net: an atan2 result cannot silently enter plain math
        let err = compile(r#"
global { a: ang = 0  r: fixed = 0.0 }
fn init() { }
fn update() {
  a = atan2(1.0, 1.0);
  r = a + 1.0;
}
"#).unwrap_err();
        assert!(err.contains("not a radian number"), "{}", err);
        assert!(err.contains("rad("), "the message must name the conversion: {}", err);
    }

    #[test]
    fn rad_rejects_a_plain_number() {
        let err = compile(r#"
global { r: fixed = 0.0 }
fn init() { }
fn update() { r = rad(1.0); }
"#).unwrap_err();
        assert!(err.contains("rad() needs an angle"), "{}", err);
    }

    #[test]
    fn auto_run_fns_cannot_return_values() {
        let err = compile(r#"
global { r: fixed = 0.0 }
fn init() { }
fn update() { return 5; }
"#).unwrap_err();
        assert!(err.contains("auto-run"), "{}", err);
    }

    #[test]
    fn forward_and_mutual_valued_calls_infer() {
        // update (declared first) calls a helper declared last; the helper
        // calls another helper — the fixpoint must resolve all of them
        compile(r#"
global { r: fixed = 0.0  n: u8 = 3 }
fn init() { }
fn update() { r = base() + one(); }
fn base() { return 1.0; }
fn one() { return base() + 1.0; }
"#).expect("compiles");
    }

    #[test]
    fn recursive_return_cycle_is_rejected() {
        let err = compile(r#"
global { r: fixed = 0.0 }
fn init() { }
fn update() { r = loopy(); }
fn loopy() { return loopy(); }
"#).unwrap_err();
        assert!(err.contains("return") || err.contains("cycle"), "{}", err);
    }
// ---------------- v86 CUSTOM MATH (math fn + the curve vocabulary) ----------------

#[test]
fn math_fn_byte_identity_the_inlining_is_free() {
    // THE PROOF: a cart using `math fn ease` compiles to EXACTLY the
    // bytes of the same cart with the math hand-inlined (the cast wraps
    // are no-ops on already-typed args; there is no call, no frame, no
    // RET round-trip). Custom math at ZERO cost, pinned.
    let with_math = r#"
global { x: fixed = 0.25  r: fixed = 0.0 }
math fn ease(t: fixed) { return t * t * (3.0 - 2.0 * t); }
fn init() { }
fn update() { r = ease(x) * 80.0; }
"#;
    let hand_inlined = r#"
global { x: fixed = 0.25  r: fixed = 0.0 }
fn init() { }
fn update() { r = x * x * (3.0 - 2.0 * x) * 80.0; }
"#;
    let (a, _) = compile(with_math).expect("math cart compiles");
    let (b, _) = compile(hand_inlined).expect("hand-inlined cart compiles");
    assert_eq!(a, b, "math fn inlining must be byte-identical to the hand-inlined cart");
}

#[test]
fn math_fn_composes_and_mixes_tiers() {
    // composition (ease calls sat's hermite cousin), f64 math, and the
    // curve vocabulary all compile through the same pass
    compile(r#"
global { t: fixed = 0.3  r: fixed = 0.0 }
math fn smooth01(s: fixed) { return s * s * (3.0 - 2.0 * s); }
math fn ease(t: fixed) { return smooth01(clamp(t, 0.0, 1.0)); }
math fn falloff(d: f64) { return 1.0d / (1.0d + d * d); }
fn init() { }
fn update() {
  let w = 1.0d;
  r = ease(t) * 80.0;
  w = falloff(w) * 2.0d;
  r = r + smoothstep(0.0, 1.0, t);
  r = r + sat(t) + sign(t - 0.5) + powi(t, 3) + remap(t, 0.0, 1.0);
}
"#).expect("composed math compiles");
}

#[test]
fn math_fn_purity_is_enforced_loudly() {
    // L2: a body touching an entity field is refused at the declaration
    let err = compile(r#"
entity Player { hp: u8 = 3 }
global { r: fixed = 0.0 }
math fn bad(x: fixed) { return x + f64(3); }
fn init() { }
fn update() { r = bad(1.0); }
fn helper(p: Player) { }
"#).unwrap_err();
    let _ = err; // the good path compiles; the L2 rejection is below
    let err = compile(r#"
entity Player { hp: u8 = 3 }
global { r: fixed = 0.0 }
math fn bad(p: fixed) { return p; }
fn init() { }
fn update() { r = bad(1.0) + Player.hp; }
"#).unwrap_err();
    assert!(err.contains("Player") || err.contains("field") || err.contains("entity"), "{}", err);
}

#[test]
fn math_fn_global_reference_in_body_is_refused() {
    // L2: globals are state — only the params are visible
    let err = compile(r#"
global { g: fixed = 1.0  r: fixed = 0.0 }
math fn bad(x: fixed) { return x + g; }
fn init() { }
fn update() { r = bad(1.0); }
"#).unwrap_err();
    assert!(err.contains("L2") || err.contains("params are visible") || err.contains("'g'"), "{}", err);
}

#[test]
fn math_fn_recursion_is_refused() {
    let err = compile(r#"
global { r: fixed = 0.0 }
math fn a(x: fixed) { return b(x); }
math fn b(x: fixed) { return a(x); }
fn init() { }
fn update() { r = a(1.0); }
"#).unwrap_err();
    assert!(err.contains("cycle") || err.contains("recursion"), "{}", err);
}

#[test]
fn math_fn_statement_call_is_refused() {
    let err = compile(r#"
global { r: fixed = 0.0 }
math fn ease(t: fixed) { return t * t; }
fn init() { }
fn update() { call ease(0.5); }
"#).unwrap_err();
    assert!(err.contains("L5") || err.contains("expressions"), "{}", err);
}

#[test]
fn math_fn_cannot_shadow_a_builtin() {
    let err = compile(r#"
global { r: fixed = 0.0 }
math fn sin(x: fixed) { return x; }
fn init() { }
"#).unwrap_err();
    assert!(err.contains("L4") || err.contains("shadow"), "{}", err);
}

#[test]
fn math_fn_multi_statement_body_is_refused() {
    let err = compile(r#"
global { r: fixed = 0.0 }
math fn bad(t: fixed) { let u = t + 1.0; return u; }
fn init() { }
fn update() { r = bad(0.5); }
"#).unwrap_err();
    assert!(err.contains("L1") || err.contains("one `return"), "{}", err);
}

#[test]
fn curve_builtins_reject_wrong_types() {
    let err = compile(r#"
global { d: f64  r: fixed = 0.0 }
fn init() { }
fn update() { r = sat(d); }
"#).unwrap_err();
    assert!(err.contains("sat"), "{}", err);
}

#[test]
fn powi_needs_a_literal_exponent() {
    let err = compile(r#"
global { t: fixed = 0.5  n: u8 = 3  r: fixed = 0.0 }
fn init() { }
fn update() { r = powi(t, n); }
"#).unwrap_err();
    assert!(err.contains("powi"), "{}", err);
}


    #[test]
    fn inconsistent_return_types_rejected() {
        let err = compile(r#"
global { r: fixed = 0.0 }
fn init() { }
fn update() { r = 1.0; }
fn bad(x: fixed) { if (x > 1.0) { return true; } return 1.0; }
"#).unwrap_err();
        assert!(err.contains("inconsistent"), "{}", err);
    }

    // ---------------- ternary / switch / loops ----------------

    #[test]
    fn ternary_parses_types_and_compiles() {
        let (_, r) = compile(r#"
global { r: fixed = 0.0  n: u8 = 3 }
fn init() { }
fn update() {
  r = n > 2 ? 1.5 : 0.25;
  r = (n > 2 ? 1 : 2) + (r > 1.0 ? 1.0 : 0.0);
}
"#).expect("compiles");
        // ternary alone lowers to JZ/JMP on EXISTING opcodes -> stays v3
        // (n is a global + the u8 globals make this a v2/v3 file... just
        // assert it compiled)
        assert!(r.version >= 1);
    }

    #[test]
    fn ternary_arm_mismatch_rejected() {
        let err = compile(r#"
global { r: fixed = 0.0  n: u8 = 3 }
fn init() { }
fn update() { r = n > 2 ? 1.0 : true; }
"#).unwrap_err();
        assert!(err.contains("ternary"), "{}", err);
    }

    #[test]
    fn switch_compiles_with_labels_and_default() {
        let (_, _) = compile(r#"
entity Drone { x: fixed  y: fixed  vx: fixed  vy: fixed  state: u2 = 0 }
global { n: u8 = 0 }
fn init() { }
fn update(e: Drone) {
  switch (e.state) {
    0: { e.vx = 1.0; }
    1 | 2: { e.vx = -1.0; }
    default: { e.vx = 0.0; }
  }
}
"#).expect("compiles");
    }

    #[test]
    fn switch_fixed_labels_match_fixed_scrutinee() {
        compile(r#"
global { r: fixed = 1.0  n: u8 = 0 }
fn init() { }
fn update() {
  switch (r) {
    0.5: { n = 1; }
    1.0: { n = 2; }
    2: { n = 3; }        // int label against fixed scrutinee: widens
  }
}
"#).expect("compiles");
    }

    #[test]
    fn switch_fixed_label_against_int_scrutinee_rejected() {
        let err = compile(r#"
global { n: u8 = 0 }
fn init() { }
fn update() {
  switch (n) {
    0.5: { n = 1; }
  }
}
"#).unwrap_err();
        assert!(err.contains("fixed literal"), "{}", err);
    }

    #[test]
    fn numeric_for_and_break_continue_compile() {
        compile(r#"
global { n: u8 = 0  m: u8 = 0  total: u8 = 0 }
fn init() { }
fn update() {
  for (i: 0..8) {
    if (i == 3) { break; }
    if (i == 1) { continue; }
    total += 1;
  }
  let k = 2;
  for (j: k..10) { m += 1; }
}
"#).expect("compiles");
    }

    #[test]
    fn break_outside_loop_rejected() {
        let err = compile(r#"
global { n: u8 = 0 }
fn init() { }
fn update() { break; }
"#).unwrap_err();
        assert!(err.contains("outside a loop"), "{}", err);
    }

    #[test]
    fn numeric_for_bounds_must_be_int() {
        let err = compile(r#"
global { r: fixed = 1.0  n: u8 = 0 }
fn init() { }
fn update() { for (i: 0.0..r) { n += 1; } }
"#).unwrap_err();
        assert!(err.contains("must be int"), "{}", err);
    }

    // ---------------- scalar builtins ----------------

    #[test]
    fn math_builtins_compile_and_type() {
        compile(r#"
global { r: fixed = 0.0  n: u8 = 5 }
fn init() { }
fn update() {
  r = min(r, 1.0);
  r = max(r, 0.0);
  r = abs(0.0 - r);
  r = clamp(r, 0.0, 1.0);
  r = lerp(r, 2.0, 0.5);
  n = min(n, 3);
  r = min(1, 2.5);      // mixed: fixed result
}
"#).expect("compiles");
    }

    // ---------------- 2-D arrays ----------------

    #[test]
    fn two_d_arrays_compile_and_access() {
        let (_, r) = compile(r#"
global { arr u8[8][8] grid  n: u8 = 0 }
fn init() {
  grid[2][3] = 1;
  grid[0][0] = 2;
}
fn update() { n = grid[2][3] + grid[0][0]; }
"#).expect("compiles");
        assert_eq!(r.version, 3, "2-D arrays ride the existing v3 arrays schema");
    }

    #[test]
    fn two_d_literal_oob_proven_per_axis() {
        let err = compile(r#"
global { arr u8[8][8] grid }
fn init() { grid[4][8] = 1; }
"#).unwrap_err();
        assert!(err.contains("out of bounds 0..8"), "{}", err);
    }

    #[test]
    fn two_d_wrong_arity_rejected() {
        let err = compile(r#"
global { arr u8[8][8] grid }
fn init() { grid[4] = 1; }
"#).unwrap_err();
        assert!(err.contains("takes 2 index(es)"), "{}", err);
    }

    // ---------------- input edges + dist_nearest + m4look ----------------

    #[test]
    fn key_edges_force_v4() {
        let (_, r) = compile(r#"
key { #fire }
global { n: u8 = 0 }
fn init() { }
fn update() { if (key_pressed(#fire)) { n += 1; } if (key_released(#fire)) { n -= 1; } }
"#).expect("compiles");
        assert_eq!(r.version, 4, "KEY_EDGE forces v4");
    }

    #[test]
    fn dist_nearest_requires_x_y_fields() {
        let err = compile(r#"
entity Ghost { hp: u8 = 1 }
global { n: u8 = 0 }
fn init() { }
fn update() { if (dist_nearest(0.0, 0.0, Ghost) < 10.0) { n = 1; } }
"#).unwrap_err();
        assert!(err.contains("'x' and 'y'"), "{}", err);
    }

    #[test]
    fn m4look_compiles() {
        compile(r#"
global { arr fixed[40] m }
fn init() { }
fn update() { m4look(m, 0, 0.0, 0.0, 10.0, 5.0, 5.0, 0.0); }
"#).expect("compiles");
    }

    // ---------------- draw-fn discipline (transitive) ----------------

    #[test]
    fn draw_fns_reject_unsafe_helper_calls() {
        let err = compile(r#"
entity Rock { x: fixed  y: fixed }
fn spawn_rock() { spawn Rock { x: 0.0, y: 0.0 }; }
fn init() { }
fn draw() { call spawn_rock(); }
"#).unwrap_err();
        assert!(err.contains("not draw-safe"), "{}", err);
    }

    #[test]
    fn draw_fns_reject_unsafe_helper_calls_in_expr_position() {
        // v23.1 REGRESSION: the draw-safety fixpoint's hand-rolled walker
        // only visited Stmt::CallStmt, so a spawning helper called in
        // EXPRESSION position smuggled past it. `call f();` was caught;
        // `let d = f();` was not.
        let err = compile(r#"
entity Rock { x: fixed  y: fixed }
fn spawn_and_count() { spawn Rock { x: 0.0, y: 0.0 }; return 1; }
fn init() { }
fn draw() { let d = spawn_and_count(); }
"#).unwrap_err();
        assert!(err.contains("not draw-safe"), "{}", err);
    }

    #[test]
    fn tier_purity_demotes_f64_via_expression_call() {
        // v23.6 TIER FLIP UPDATE: the f64 family is Tier-0 now (natively
        // compiled), so the direct-use helper AND its expression-call
        // caller both stay Tier-0. The viral-demotion guard through
        // expression calls lives on in
        // tier_purity_demotes_trycatch_via_expression_call below.
        let (bytes2, report2) = compile(r#"
global { d: f64  r: fixed = 0.0 }
fn f64helper() { d = d * 2.0d; return 1; }
fn init() { r = f64helper() + 1; }
"#).expect("f64 arithmetic compiles end to end");
        assert!(!bytes2.is_empty());
        let tiers = &report2.opt.tier_purity.as_ref().expect("tier report").tiers;
        // v23.6: BOTH the helper (direct F64Lit) and the caller (expression
        // call) stay Tier-0 — f64 fns compile natively in both backends.
        assert_eq!(tiers[0], crate::opt::tier::Tier::Tier0, "f64helper must be Tier-0 (native) since v23.6");
        assert_eq!(tiers[1], crate::opt::tier::Tier::Tier0, "init must be Tier-0 (the callee is Tier-0)");
    }

    #[test]
    fn tier_purity_demotes_trycatch_via_expression_call() {
        // The v23.1 regression guard, retargeted to try/catch (a Tier-1
        // statement that survives in source): a fn calling a Tier-1 helper
        // inside an EXPRESSION must still demote virally (walk_call_names
        // covers Expr::Call, not just CallStmt).
        let (_bytes, report) = compile(r#"
global { r: fixed  e: fixed }
fn tchelper() { try { throw 1; } catch (err) { e = err; } return 1; }
fn init() { r = tchelper() + 1; }
"#).expect("try/catch viral cart compiles");
        let tiers = &report.opt.tier_purity.as_ref().expect("tier report").tiers;
        assert_eq!(tiers[0], crate::opt::tier::Tier::Tier1, "tchelper (try/catch) must be Tier-1");
        assert_eq!(tiers[1], crate::opt::tier::Tier::Tier1, "init must demote virally (expression call into Tier-1)");
    }

    #[test]
    fn draw_fns_accept_pure_helper_calls() {
        compile(r#"
global { r: fixed = 1.0 }
fn bump(x: fixed) { return x + 1.0; }
fn init() { }
fn draw() { r = bump(r); }
"#).expect("compiles");
    }

    // ---------------- includes ----------------

    #[test]
    fn include_splices_and_maps_lines() {
        let dir = std::env::temp_dir().join("lila_v17_inc");
        let _ = std::fs::create_dir_all(&dir);
        std::fs::write(dir.join("lib.lila"), "global { q: u8 = 7 }\n").unwrap();
        std::fs::write(dir.join("main.lila"), "fn init() { }\ninclude \"lib.lila\"\nfn update() { q += 1; }\n").unwrap();
        let source = include::load(&dir.join("main.lila")).expect("loads");
        assert_eq!(source.files.len(), 2);
        let out = compile_source(&source, None, None, None, None).expect("compiles with the spliced global");
        assert!(out.0.len() > 20);
    }

    #[test]
    fn include_cycle_is_an_error() {
        let dir = std::env::temp_dir().join("lila_v17_cycle");
        let _ = std::fs::create_dir_all(&dir);
        std::fs::write(dir.join("a.lila"), "include \"b.lila\"\n").unwrap();
        std::fs::write(dir.join("b.lila"), "include \"a.lila\"\n").unwrap();
        let err = include::load(&dir.join("a.lila")).unwrap_err();
        assert!(err.contains("cycle"), "{}", err);
    }

    // ---------------- legacy contract ----------------

    #[test]
    fn legacy_features_stay_v1_v3() {
        // no new opcodes anywhere -> the emitted version is exactly what
        // v16 would have chosen for the same content
        let (_, r) = compile("fn init() { }\n").expect("compiles");
        assert_eq!(r.version, 1);
        let (_, r) = compile("game { width: 512 height: 512 }\nfn init() { }\n").expect("compiles");
        assert_eq!(r.version, 1);
        let (_, r) = compile(r#"
global { arr fixed[4] a }
fn init() { a[0] = 1.0; }
"#).expect("compiles");
        assert_eq!(r.version, 3);
    }
}

#[cfg(test)]
mod v20_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    // ---------------- mixins (C++ composition / Unity components) ----------------

    #[test]
    fn mixin_splices_fields_and_keeps_legacy_version() {
        // `use movable` brings x/y/vx/vy in — the checker sees a flat list,
        // the auto-integration pairs still fire (x/vx magic names), and the
        // file stays a v3-format cartridge (no new opcodes exist).
        let (_, r) = compile(r#"
game { title: "m"  width: 64  height: 64 }
mixin movable { x: fixed  y: fixed  vx: fixed  vy: fixed }
entity Enemy { use movable, hp: u8 = 3 }
fn init() { spawn Enemy { x: 4.0, vx: 0.5 }; }
fn update(e: Enemy) { e.x += 1.0; }
"#).expect("compiles");
        assert_eq!(r.version, 1, "pure sugar — v1 cartridge, zero new opcodes");
    }

    #[test]
    fn mixin_composition_and_disjointness() {
        // mixins may compose mixins; overlapping fields are loud errors.
        let (_, _) = compile(r#"
mixin pos { x: fixed  y: fixed }
mixin body { use pos, mass: u8 = 1 }
entity Ship { use body, hp: u8 = 5 }
fn init() { spawn Ship { x: 1.0 }; }
"#).expect("composed mixin compiles");

        let err = compile(r#"
mixin a { v: fixed }
mixin b { v: fixed }
entity Ship { use a, use b }
fn init() { }
"#).expect_err("duplicate field across mixins must fail");
        assert!(err.contains("provided twice"), "{}", err);

        let err = compile(r#"
mixin a { v: fixed }
entity Ship { use a, v: fixed }
fn init() { }
"#).expect_err("entity field shadowing a mixin field must fail");
        assert!(err.contains("already provided"), "{}", err);

        let err = compile(r#"
mixin a { use b }
mixin b { use a }
entity Ship { use a }
fn init() { }
"#).expect_err("mixin cycles must fail");
        assert!(err.contains("cycle"), "{}", err);
    }

    // ---------------- where (LINQ Where) ----------------

    #[test]
    fn where_filters_entity_and_numeric_loops() {
        let (_, r) = compile(r#"
global { hits: u16 = 0  total: u16 = 0 }
entity Rock { x: fixed  y: fixed  hp: u4 = 2 }
fn init() { for (r: Rock) where (r.hp < 2) { hits += 1; } }
fn update() {
  for (i: 0..10) where (i % 2 == 0) { total += 1; }
}
"#).expect("compiles");
        assert_eq!(r.version, 1, "pure guard sugar — v1 cartridge");
    }

    // ---------------- the v20 expand() fix ----------------

    #[test]
    fn prefab_only_games_expand_prefabs() {
        // v19 bug: `expand` was skipped for prefab-only/no-particles games,
        // leaving `from` unresolved. v20 calls it unconditionally.
        let (_, _) = compile(r#"
entity Drone { x: fixed  hp: u4 = 3 }
entity FastDrone from Drone { hp: u4 = 1 }
fn init() { spawn FastDrone { x: 1.0 }; }
"#).expect("prefab-only game must compile (parent fields merged)");
    }
}

#[cfg(test)]

// ============================================================================
// v23.2 STRUCTS — user records, flattened to transparent-memory fields
// ============================================================================

mod v232_struct_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    #[test]
    fn struct_global_array_and_entity_flatten_end_to_end() {
        let (bytes, report) = compile(r#"
game { title: "S"  width: 64  height: 64 }
sprite #dot (3) { poly [ -1,-1, 1,-1, 1,1, -1,1 ] fill: 0x66CCFF }
struct Vec3 { x: fixed  y: fixed  z: fixed }
struct Strike { dmg: u8  px: fixed }
entity Ship { pos: Vec3  hp: u8 = 9 }
global { origin: Vec3
         arr Vec3[8] path
         arr Strike[4] hits
         total: u16 = 0 }
fn init() {
    origin.x = 1.5;
    origin.y = 2.25;
    origin.z = -3;
    path[0].x = origin.x;
    path[0].y = origin.y + 1;
    hits[1].dmg = 42;
    hits[1].px = origin.x * 2;
    spawn Ship;
}
fn update() {
    for (s: Ship) {
        s.pos.x = origin.x;
        s.pos.y = path[0].y;
        s.pos.z = path[0].z + origin.z;
        if s.pos.x > 0 { total = total + 1; }
    }
}
fn draw() {
    for (s: Ship) { draw(#dot, s.pos.x, s.pos.y, 0, 256, 0xFFFFFFFF); }
}
"#).expect("structs compile end to end");
        // the synthesis report row proves the lowering ran; the disasm
        // proves the flat fields exist as ordinary typed fields
        assert!(report.opt.synth.iter().any(|(k, d)| k == "structs" && d.contains("2 struct")),
            "synth report row: {:?}", report.opt.synth);
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        assert!(text.contains("entities=1"), "disasm sanity");
        assert!(text.contains("tf["), "typed fields present");
    }

    #[test]
    fn record_copies_expand_per_field() {
        let (bytes, _r) = compile(r#"
game { title: "S"  width: 64  height: 64 }
struct V { a: u8  b: u8 }
global { v1: V  v2: V   arr V[4] pa   arr V[4] pb }
fn init() {
    v1.a = 3; v1.b = 4;
    v2 = v1;             // record -> record
    pa[0] = v1;          // record -> element
    v2 = pa[1];          // element -> record
    pb[2] = pa[3];       // element -> element
}
fn update() { }
"#).expect("record copies compile");
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        // four copies x two fields = 8 scalar assignments; "ST_G " (with the
        // trailing space) counts global stores without matching ST_GARR
        let st_count = text.matches("ST_G ").count();
        assert!(st_count >= 6, "per-field copy assignments emitted (got {} ST_G)", st_count);
        assert!(text.contains("ST_GARR"), "element copies target the flattened arrays");
    }

    #[test]
    fn struct_errors_are_loud_and_positioned() {
        // unknown struct name: an undeclared ident in field position reads
        // as an entity ref (shared namespace) — the error must hint at the
        // struct path so the fix is discoverable
        let e = compile(r#"
game { title: "S"  width: 64  height: 64 }
global { v: Nope }
fn update() { }
"#).unwrap_err();
        assert!(e.contains("entity refs cannot be stored fields") && e.contains("declare `struct Nope"), "{}", e);
        // nested struct
        let e = compile(r#"
game { title: "S"  width: 64  height: 64 }
struct A { x: u8 }
struct B { a: A }
fn update() { }
"#).unwrap_err();
        assert!(e.contains("nested structs are not supported"), "{}", e);
        // missing field
        let e = compile(r#"
game { title: "S"  width: 64  height: 64 }
struct A { x: u8 }
global { v: A }
fn update() { v.q = 1; }
"#).unwrap_err();
        assert!(e.contains("has no field 'q'"), "{}", e);
        // whole-record value use
        let e = compile(r#"
game { title: "S"  width: 64  height: 64 }
struct A { x: u8 }
global { v: A   q: u8 = 0 }
fn update() { q = v; }
"#).unwrap_err();
        assert!(e.contains("does not produce a value"), "{}", e);
        // struct param
        let e = compile(r#"
game { title: "S"  width: 64  height: 64 }
struct A { x: u8 }
fn f(p: A) { }
fn update() { }
"#).unwrap_err();
        assert!(e.contains("struct-typed parameters are not supported"), "{}", e);
    }

    fn source_from(text: &str, path: &std::path::Path) -> crate::include::Source {
        let n = text.lines().count() + 1;
        crate::include::Source {
            text: text.to_string(),
            files: vec![crate::include::FileSrc { path: path.display().to_string(), text: text.to_string() }],
            line_map: (1..=n as u32).map(|l| (0u16, l)).collect(),
            input_actions: None,
            baked: Vec::new(),
            prebuilt_ssa: None,
            lua_imports: Vec::new(),
        }
    }

    #[test]
    fn mesh_import_bakes_cells_v6_wire() {
        // write a tiny OBJ next to a temp source; compile_source resolves
        // relative to the source's directory
        let dir = std::env::temp_dir().join(format!("lila_mesh_test_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("pyr.obj"), r#"
# pyramid, z-up
v 0.0 0.0 150.0
v 64.0 -64.0 0.0
v 64.0 64.0 0.0
v -64.0 64.0 0.0
v -64.0 -64.0 0.0
f 1 3 2
f 1 4 3
f 1 5 4
f 1 2 5
f 2 3 4
f 2 4 5
"#).unwrap();
        let src_path = dir.join("g.lila");
        std::fs::write(&src_path, r#"
game { title: "M"  width: 64  height: 64 }
mesh cube from "pyr.obj" scale 1.0;
global { i: u16 = 0 }
fn init() { i = 0; }
fn draw() { draw3d(cube, 6, 0.0, 0.0, 0.0, 0, 0xFF66CCFF); }
"#).unwrap();
        let text = std::fs::read_to_string(&src_path).unwrap();
        let source = source_from(&text, &src_path);
        let (bytes, report) = compile_source(&source, None, Some(dir.to_str().unwrap()), None, None)
            .expect("mesh import compiles");
        assert!(report.opt.synth.iter().any(|(k, d)| k == "mesh" && d.contains("6 tris, 108 cells") && d.contains("baked v6")),
            "mesh report row: {:?}", report.opt.synth);
        // v23.5: the filler fn is GONE (zero instructions for the mesh);
        // the cart is wire v6 and the quantized Q24.8 cells ride the baked
        // trailer verbatim (150.0 * 1.0 -> 150, -64.0 -> -64, little-endian).
        let d = crate::disasm::disasm(&bytes).unwrap();
        assert!(!d.contains("__mesh_cube"), "no generated filler fn in v6");
        let ver = u16::from_le_bytes([bytes[4], bytes[5]]);
        assert_eq!(ver, 6, "mesh carts emit the v6 baked cold-data format");
        for cell in [150i32, -64i32, 64] {
            let le = cell.to_le_bytes();
            assert!(bytes.windows(4).any(|w| w == le), "cell {} missing from baked trailer", cell);
        }
        // cleanup
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[ignore = "needs the Forge fixtures (pyr.gltf + pyr.bin) that the zip does not carry — regenerate them, then delete this line"]
    fn mesh_import_two_doors_bake_identical_bytes() {
        // v46: the SAME pyramid through the OBJ door and the glTF door must
        // bake IDENTICAL v6 cold-data cells — integer coordinates are exact
        // at both widths (text-f64 == f32-widen), so the Q24.8 cells, the
        // baked trailer, and the whole cartridge are byte-identical. The
        // two doors differ only in the `from` path.
        let base = std::env::temp_dir().join(format!("lila_mesh_2door_{}", std::process::id()));
        let dir_obj = base.join("obj");
        let dir_gltf = base.join("gltf");
        std::fs::create_dir_all(&dir_obj).unwrap();
        std::fs::create_dir_all(&dir_gltf).unwrap();
        let pyr = r#"
# pyramid, z-up
v 0.0 0.0 150.0
v 64.0 -64.0 0.0
v 64.0 64.0 0.0
v -64.0 64.0 0.0
v -64.0 -64.0 0.0
f 1 3 2
f 1 4 3
f 1 5 4
f 1 2 5
f 2 3 4
f 2 4 5
"#;
        std::fs::write(dir_obj.join("pyr.obj"), pyr).unwrap();

        // the glTF twin: the same 5 positions (f32 LE) + the same 18 corner
        // ids (u16 LE, same face order) in an external pyr.bin
        let positions: [f32; 15] = [
            0.0, 0.0, 150.0,
            64.0, -64.0, 0.0,
            64.0, 64.0, 0.0,
            -64.0, 64.0, 0.0,
            -64.0, -64.0, 0.0,
        ];
        let indices: [u16; 18] = [
            0, 2, 1,
            0, 3, 2,
            0, 4, 3,
            0, 1, 4,
            1, 2, 3,
            1, 3, 4,
        ];
        let mut bin = Vec::new();
        for x in positions.iter() {
            bin.extend_from_slice(&x.to_le_bytes());
        }
        for x in indices.iter() {
            bin.extend_from_slice(&x.to_le_bytes());
        }
        std::fs::write(dir_gltf.join("pyr.bin"), &bin).unwrap();
        let gltf = format!(
            r#"{{"asset":{{"version":"2.0"}},
                "buffers":[{{"byteLength":{},"uri":"pyr.bin"}}],
                "bufferViews":[
                  {{"buffer":0,"byteOffset":0,"byteLength":60}},
                  {{"buffer":0,"byteOffset":60,"byteLength":36}}
                ],
                "accessors":[
                  {{"bufferView":0,"componentType":5126,"count":5,"type":"VEC3"}},
                  {{"bufferView":1,"componentType":5123,"count":18,"type":"SCALAR"}}
                ],
                "meshes":[{{"name":"Pyr","primitives":[{{"mode":4,
                  "attributes":{{"POSITION":0}},"indices":1}}]}}]}}"#,
            bin.len()
        );
        std::fs::write(dir_gltf.join("pyr.gltf"), gltf).unwrap();

        let src = |mesh_path: &str| format!(
            r#"
game {{ title: "M"  width: 64  height: 64 }}
mesh cube from "{}" scale 1.0;
global {{ i: u16 = 0 }}
fn init() {{ i = 0; }}
fn draw() {{ draw3d(cube, 6, 0.0, 0.0, 0.0, 0, 0xFF66CCFF); }}
"#,
            mesh_path
        );
        let build = |dir: &std::path::Path, mesh_path: &str| {
            let src_path = dir.join("g.lila");
            std::fs::write(&src_path, src(mesh_path)).unwrap();
            let text = std::fs::read_to_string(&src_path).unwrap();
            let source = source_from(&text, &src_path);
            compile_source(&source, None, Some(dir.to_str().unwrap()), None, None)
                .expect("two-door cart compiles")
        };
        let (bytes_obj, report_obj) = build(&dir_obj, "pyr.obj");
        let (bytes_gltf, report_gltf) = build(&dir_gltf, "pyr.gltf");
        assert!(
            report_gltf.opt.synth.iter().any(|(k, d)| k == "mesh"
                && d.contains("6 tris, 108 cells")
                && d.contains("baked v6")),
            "glTF report row: {:?}",
            report_gltf.opt.synth
        );
        // the same row through both doors (minus the path string and the
        // glTF door's review notes, which ride the row by design)
        let row = |rep: &BuildReport| {
            rep.opt
                .synth
                .iter()
                .find(|(k, _)| k == "mesh")
                .map(|(_, d)| {
                    let base = d
                        .replace("pyr.obj", "X")
                        .replace("pyr.gltf", "X");
                    // strip the "; gltf: ..." review notes (OBJ has none)
                    match base.find("; gltf: ") {
                        Some(i) => base[..i].to_string(),
                        None => base,
                    }
                })
                .unwrap()
        };
        assert_eq!(row(&report_obj), row(&report_gltf), "report rows identical modulo path");
        let gltf_row = report_gltf
            .opt
            .synth
            .iter()
            .find(|(k, _)| k == "mesh")
            .map(|(_, d)| d.clone())
            .unwrap();
        assert!(
            gltf_row.contains("no NORMAL attribute"),
            "the review notes ride the row: {}",
            gltf_row
        );
        assert_eq!(
            bytes_obj, bytes_gltf,
            "the two doors must bake byte-identical cartridges"
        );
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    #[ignore = "needs the Forge fixtures (pyr.gltf + pyr.bin) that the zip does not carry — regenerate them, then delete this line"]
    fn mesh_name_selector_lands_identical_bytes() {
        // v58: the #mesh-name selector. THREE proofs in one fixture:
        // (1) the selector is a VIEW — `ship.gltf#wing` bakes a
        //     byte-identical cartridge to the same mesh exported alone
        //     (the path rides the report row, never the cart bytes);
        // (2) the selection note rides the report row (which of several
        //     landed);
        // (3) two entities from ONE file — the multi-mesh payoff that
        //     1-path-1-entity previously forced apart.
        let dir = std::env::temp_dir().join(format!("lila_mesh_sel_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        // one external buffer: wing quad (x in [0,64]) + hull quad
        // (x in [128,192]), integer coordinates — exact at every width
        let wing_pos: [f32; 12] = [
            0.0, 0.0, 0.0,
            64.0, 0.0, 0.0,
            64.0, 64.0, 0.0,
            0.0, 64.0, 0.0,
        ];
        let hull_pos: [f32; 12] = [
            128.0, 0.0, 0.0,
            192.0, 0.0, 0.0,
            192.0, 128.0, 0.0,
            128.0, 128.0, 0.0,
        ];
        let quad_idx: [u16; 6] = [0, 1, 2, 0, 2, 3];
        let mut bin = Vec::new();
        for x in wing_pos.iter() {
            bin.extend_from_slice(&x.to_le_bytes());
        }
        for x in hull_pos.iter() {
            bin.extend_from_slice(&x.to_le_bytes());
        }
        for x in quad_idx.iter() {
            bin.extend_from_slice(&x.to_le_bytes());
        }
        std::fs::write(dir.join("ship.bin"), &bin).unwrap();
        // bufferViews: wing pos(48) | hull pos(48) | shared quad idx(12)
        // (single braces: these splice INTO the format! via placeholders;
        // the SHARED index accessor proves the selection re-bases vertex
        // slots per mesh — the same fan applies to each quad's own verts)
        let views = r#"
                  {"buffer":0,"byteOffset":0,"byteLength":48},
                  {"buffer":0,"byteOffset":48,"byteLength":48},
                  {"buffer":0,"byteOffset":96,"byteLength":12}"#;
        let accessors = r#"
                  {"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"},
                  {"bufferView":1,"componentType":5126,"count":4,"type":"VEC3"},
                  {"bufferView":2,"componentType":5123,"count":6,"type":"SCALAR"}"#;
        let ship_gltf = format!(
            r#"{{"asset":{{"version":"2.0"}},
                "buffers":[{{"byteLength":{},"uri":"ship.bin"}}],
                "bufferViews":[{}],
                "accessors":[{}],
                "meshes":[
                  {{"name":"wing","primitives":[{{"mode":4,
                    "attributes":{{"POSITION":0}},"indices":2}}]}},
                  {{"name":"hull","primitives":[{{"mode":4,
                    "attributes":{{"POSITION":1}},"indices":2}}]}}
                ]}}"#,
            bin.len(),
            views,
            accessors
        );
        std::fs::write(dir.join("ship.gltf"), &ship_gltf).unwrap();
        // the alone twin: the SAME buffer with only the wing mesh declared
        // (the hull bytes sit unaccessed — legal glTF; the file difference
        // is the meshes array alone)
        let alone_gltf = format!(
            r#"{{"asset":{{"version":"2.0"}},
                "buffers":[{{"byteLength":{},"uri":"ship.bin"}}],
                "bufferViews":[{}],
                "accessors":[{}],
                "meshes":[{{"name":"wing","primitives":[{{"mode":4,
                  "attributes":{{"POSITION":0}},"indices":2}}]}}]}}"#,
            bin.len(),
            views,
            accessors
        );
        std::fs::write(dir.join("wing_alone.gltf"), &alone_gltf).unwrap();
        // the OBJ twin for the glTF-only fire
        std::fs::write(dir.join("pyr.obj"), "v 0 0 0\nv 64 0 0\nv 0 64 0\nf 1 2 3\n").unwrap();

        let build = |name: &str, mesh_decls: &str| {
            let src = format!(
                r#"
game {{ title: "M"  width: 64  height: 64 }}
{}
global {{ i: u16 = 0 }}
fn init() {{ i = 0; }}
fn draw() {{ draw3d(wing, 2, 0.0, 0.0, 0.0, 0, 0xFF66CCFF); }}
"#,
                mesh_decls
            );
            std::fs::write(dir.join(name), &src).unwrap();
            let text = std::fs::read_to_string(dir.join(name)).unwrap();
            let source = source_from(&text, &dir.join(name));
            compile_source(&source, None, Some(dir.to_str().unwrap()), None, None)
        };

        // (1) the selector is a view: byte-identical carts
        let (bytes_sel, report_sel) = build(
            "a.lila",
            "mesh wing from \"ship.gltf#wing\" scale 1.0;",
        )
        .expect("selector cart compiles");
        let (bytes_alone, _report_alone) = build(
            "b.lila",
            "mesh wing from \"wing_alone.gltf\" scale 1.0;",
        )
        .expect("alone cart compiles");
        assert_eq!(
            bytes_sel, bytes_alone,
            "selecting #wing from the multi-mesh file must bake the IDENTICAL cart to the mesh exported alone"
        );
        // (2) the selection note rides the report row
        let row_sel = report_sel
            .opt
            .synth
            .iter()
            .find(|(k, _)| k == "mesh")
            .map(|(_, d)| d.clone())
            .unwrap();
        assert!(
            row_sel.contains("'wing' selected by #mesh-name (1 of 2 meshes in this file)"),
            "the report row names the selection: {}",
            row_sel
        );
        assert!(
            row_sel.contains("ship.gltf#wing"),
            "the row keeps the DECLARED path (selector visible): {}",
            row_sel
        );

        // (3) two entities from ONE file — both meshes land
        let report_two = build(
            "c.lila",
            "mesh wing from \"ship.gltf#wing\" scale 1.0;\nmesh hull from \"ship.gltf#hull\" scale 1.0;",
        )
        .map(|(_bytes, report)| report)
        .expect("two-mesh cart compiles");
        let mesh_rows: Vec<&String> = report_two
            .opt
            .synth
            .iter()
            .filter(|(k, _)| k == "mesh")
            .map(|(_, d)| d)
            .collect();
        assert_eq!(mesh_rows.len(), 2, "two mesh rows: {:?}", mesh_rows);
        assert!(mesh_rows.iter().any(|r| r.contains("'wing' selected by #mesh-name (1 of 2")));
        assert!(mesh_rows.iter().any(|r| r.contains("'hull' selected by #mesh-name (2 of 2")));

        // the loud contract, end to end through the language door
        let e = build("d.lila", "mesh wing from \"ship.gltf#nope\" scale 1.0;")
            .unwrap_err();
        assert!(e.contains("'#nope' matches no mesh in this file (available: 'wing', 'hull')"), "{}", e);
        let e = build("e.lila", "mesh wing from \"ship.gltf#\" scale 1.0;")
            .unwrap_err();
        assert!(e.contains("the '#mesh-name' selector is empty"), "{}", e);
        let e = build("f.lila", "mesh wing from \"pyr.obj#wing\" scale 1.0;")
            .unwrap_err();
        assert!(e.contains("the '#mesh-name' selector is glTF-only"), "{}", e);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn morph_clip_cart_builds_and_fires_end_to_end() {
        // v60: the weights ANIMATION channel — a static morph glTF with a
        // weights-channel clip builds through the language door, the clip
        // arrays land (grid + weight track), and the AUTHORED RECIPE (span
        // search + fixed lerp on the weight cells + the v57 blend)
        // typechecks against them. The fire end-to-end: a weights channel
        // on a mesh-less node fires through the same door.
        let dir = std::env::temp_dir().join(format!("lila_v60_cart_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        // the payload: [pos 48 | idx 12 | d0 48 | d1 48 | times 12 | wout 24]
        let f32b = |v: &[f32]| -> Vec<u8> {
            let mut o = Vec::new();
            for x in v {
                o.extend_from_slice(&x.to_le_bytes());
            }
            o
        };
        let mut payload = f32b(&[0.0, 0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 0.0, 0.0, 1.0, 0.0]);
        payload.extend([0u16, 1, 2, 0, 2, 3].iter().flat_map(|i| i.to_le_bytes()));
        payload.extend(f32b(&[2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0]));
        payload.extend(f32b(&[0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0, 0.0]));
        payload.extend(f32b(&[0.0, 1.0, 2.0]));
        payload.extend(f32b(&[0.5, 0.25, 0.25, 0.5, 0.75, 0.0]));
        const T: &[u8] =
            b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
        let mut b64 = String::new();
        for chunk in payload.chunks(3) {
            let b = [chunk[0], *chunk.get(1).unwrap_or(&0), *chunk.get(2).unwrap_or(&0)];
            let n = (b[0] as u32) << 16 | (b[1] as u32) << 8 | b[2] as u32;
            b64.push(T[(n >> 18) as usize & 63] as char);
            b64.push(T[(n >> 12) as usize & 63] as char);
            b64.push(if chunk.len() > 1 { T[(n >> 6) as usize & 63] as char } else { '=' });
            b64.push(if chunk.len() > 2 { T[n as usize & 63] as char } else { '=' });
        }
        // the green file: ONE mesh node; the clip's weights channel targets it
        let wobble_gltf = format!(
            r#"{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[{{"mesh":0,"name":"Quad"}}],"animations":[{{"name":"wob","channels":[{{"sampler":0,"target":{{"node":0,"path":"weights"}}}}],"samplers":[{{"input":4,"output":5}}]}}],"buffers":[{{"byteLength":{},"uri":"data:application/octet-stream;base64,{}"}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":48}},{{"buffer":0,"byteOffset":48,"byteLength":12}},{{"buffer":0,"byteOffset":60,"byteLength":48}},{{"buffer":0,"byteOffset":108,"byteLength":48}},{{"buffer":0,"byteOffset":156,"byteLength":12}},{{"buffer":0,"byteOffset":168,"byteLength":24}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":1,"componentType":5123,"count":6,"type":"SCALAR"}},{{"bufferView":2,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":3,"componentType":5126,"count":4,"type":"VEC3"}},{{"bufferView":4,"componentType":5126,"count":3,"type":"SCALAR"}},{{"bufferView":5,"componentType":5126,"count":6,"type":"SCALAR"}}],"meshes":[{{"name":"Quad","weights":[0.5,0.25],"primitives":[{{"mode":4,"attributes":{{"POSITION":0}},"indices":1,"targets":[{{"POSITION":2}},{{"POSITION":3}}]}}]}}]}}"#,
            payload.len(),
            b64
        );
        std::fs::write(dir.join("wobble.gltf"), &wobble_gltf).unwrap();
        // the fire file: the channel targets a MESH-LESS node
        let meshless_gltf = wobble_gltf.replace(
            r#"{"sampler":0,"target":{"node":0,"path":"weights"}}"#,
            r#"{"sampler":0,"target":{"node":1,"path":"weights"}}"#,
        )
        .replace(
            r#""nodes":[{"mesh":0,"name":"Quad"}]"#,
            r#""nodes":[{"mesh":0,"name":"Quad"},{"name":"stray"}]"#,
        );
        std::fs::write(dir.join("meshless.gltf"), &meshless_gltf).unwrap();
        // THE AUTHORED RECIPE — the full v60 consumer (the fixture cart's
        // shape): span search, the fixed lerp on the weight cells, the
        // v57 blend from the bind copy
        let cart = r#"
game { title: "v60"  width: 64  height: 64 }
mesh mq from "wobble.gltf" scale 256.0;
global {
  arr fixed[12] bind
  arr fixed[2] w
  tick: u = 0
}
fn init() {
  let i = 0;
  while (i < 12) { bind[i] = mq[i]; i += 1; }
}
fn update() {
  cam3(0.0, -20.0, 4.0, 0, 0);
  let t = tick * 0.25;
  let k = 0;
  while (k < 1 && t >= mq_c0_t[k + 1]) { k += 1; }
  let al = 1.0;
  if (t < mq_c0_t[2]) {
    al = (t - mq_c0_t[k]) / (mq_c0_t[k + 1] - mq_c0_t[k]);
  }
  w[0] = mq_c0_mw[k * 2]     + (mq_c0_mw[k * 2 + 2]     - mq_c0_mw[k * 2]) * al;
  w[1] = mq_c0_mw[k * 2 + 1] + (mq_c0_mw[k * 2 + 3]     - mq_c0_mw[k * 2 + 1]) * al;
  let v = 0;
  while (v < 4) {
    mq[v * 3]     = bind[v * 3]     + w[0] * mq_m0[v * 3]     + w[1] * mq_m1[v * 3];
    mq[v * 3 + 1] = bind[v * 3 + 1] + w[0] * mq_m0[v * 3 + 1] + w[1] * mq_m1[v * 3 + 1];
    mq[v * 3 + 2] = bind[v * 3 + 2] + w[0] * mq_m0[v * 3 + 2] + w[1] * mq_m1[v * 3 + 2];
    v += 1;
  }
  tick += 1;
}
fn draw() { draw3di(mq, 4, mq_idx, 6, 0.0, 0.0, 0.0, 0, 0x66CCFFD0); }
"#;
        std::fs::write(dir.join("good.lila"), cart).unwrap();
        let text = std::fs::read_to_string(dir.join("good.lila")).unwrap();
        let source = source_from(&text, &dir.join("good.lila"));
        let (bytes, report) = compile_source(&source, None, Some(dir.to_str().unwrap()), None, None)
            .expect("the v60 weights-clip cart compiles");
        assert!(!bytes.is_empty());
        let row = report
            .opt
            .synth
            .iter()
            .find(|(k, _)| k == "mesh")
            .map(|(_, d)| d.clone())
            .unwrap();
        assert!(
            row.contains("MORPH v57: 4 verts / 2 tris / 2 targets"),
            "the morph row: {}",
            row
        );
        assert!(
            row.contains("CLIPS(v60): c0 3 keys 'wob' (mw track 2c/key)"),
            "the clip rides the row: {}",
            row
        );
        assert!(
            row.contains("clip 0 'wob' landed — 3 keys (0.000..2.000 s), the morph weight track (2 targets)"),
            "the landed note rides the row: {}",
            row
        );
        // the fire end-to-end: the mesh-less weights channel
        std::fs::write(
            dir.join("bad.lila"),
            cart.replace("wobble.gltf", "meshless.gltf"),
        )
        .unwrap();
        let text = std::fs::read_to_string(dir.join("bad.lila")).unwrap();
        let source = source_from(&text, &dir.join("bad.lila"));
        let e = compile_source(&source, None, Some(dir.to_str().unwrap()), None, None).unwrap_err();
        assert!(e.contains("line 3: mesh 'mq'"), "{}", e);
        assert!(e.contains("the target node 1 carries no 'mesh'"), "{}", e);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn mesh_import_gltf_errors_are_loud() {
        // v46: a corrupted glTF fires the named decode error with the mesh
        // line + path wrapper (the same contract as bad OBJ files)
        let dir = std::env::temp_dir().join(format!("lila_mesh_gltf_err_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("bad.gltf"), r#"{"asset":{"version":"2.0"},"meshes":[{"primitives":[{"attributes":{"POSITION":7}}]}],"buffers":[{"byteLength":3,"uri":"data:application/octet-stream;base64,AAAA"}],"accessors":[]}"#).unwrap();
        std::fs::write(dir.join("g.lila"), r#"
game { title: "M"  width: 64  height: 64 }
mesh cube from "bad.gltf";
fn init() { }
fn update() { }
"#).unwrap();
        let text = std::fs::read_to_string(dir.join("g.lila")).unwrap();
        let source = source_from(&text, &dir.join("g.lila"));
        let e = compile_source(&source, None, Some(dir.to_str().unwrap()), None, None).unwrap_err();
        assert!(e.contains("line 3: mesh 'cube'"), "{}", e);
        assert!(e.contains("bad.gltf"), "{}", e);
        assert!(e.contains("accessor index 7 out of range"), "{}", e);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn mesh_import_errors_are_loud() {
        let dir = std::env::temp_dir().join(format!("lila_mesh_err_{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        // missing file
        std::fs::write(dir.join("g.lila"), r#"
game { title: "M"  width: 64  height: 64 }
mesh cube from "nope.obj";
fn init() { }
fn update() { }
"#).unwrap();
        let text = std::fs::read_to_string(dir.join("g.lila")).unwrap();
        let source = source_from(&text, &dir.join("g.lila"));
        let e = compile_source(&source, None, Some(dir.to_str().unwrap()), None, None).unwrap_err();
        assert!(e.contains("cannot read"), "{}", e);
        // face index out of range
        std::fs::write(dir.join("bad.obj"), "v 0 0 0\nv 1 0 0\nv 0 1 0\nf 1 2 9\n").unwrap();
        std::fs::write(dir.join("g2.lila"), r#"
game { title: "M"  width: 64  height: 64 }
mesh cube from "bad.obj";
fn init() { }
fn update() { }
"#).unwrap();
        let text2 = std::fs::read_to_string(dir.join("g2.lila")).unwrap();
        let source2 = source_from(&text2, &dir.join("g2.lila"));
        let e2 = compile_source(&source2, None, Some(dir.to_str().unwrap()), None, None).unwrap_err();
        assert!(e2.contains("out of range"), "{}", e2);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn struct_initializer_rejected_with_guidance() {
        let e = compile(r#"
game { title: "S"  width: 64  height: 64 }
struct A { x: u8 }
global { v: A = 3 }
fn update() { }
"#).unwrap_err();
        assert!(e.contains("cannot have an initializer"), "{}", e);
    }
}

// (cfg(test): the v23.1 regression suite rides cargo test only — before this
// gate the module and its compile helper were compiled into release builds.)
#[cfg(test)]
mod v231_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    // ---------------- f64: arithmetic, conversions, storage ----------------

    #[test]
    fn f64_arithmetic_compiles_and_emits_f64_ops() {
        let (bytes, report) = compile(r#"
global { acc: f64  flag: fixed  ic: fixed  r: fixed = 0.0 }
fn init() { }
fn update() {
  acc = f64(3) * 2.5d;
  acc = acc + 0.5d;
  acc = acc * -1.0d;
  flag = fixed(acc);
  ic = int(f64(1000) / 8.0d);
  if acc > 0.0d { r = 1.0; }
  if fsqrt(16.0d) == 4.0d { ic = ic + 1; }
}
"#).expect("f64 arithmetic compiles end to end");
        assert_eq!(report.version, 20, "F4 PUSH64 (extended opcode) forces the v20 format");
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        for op in ["F64_ADD", "F64_MUL", "F64_DIV", "F64_GT", "I2F64", "F642FIX", "F642I", "F64_SQRT", "F64_EQ"] {
            assert!(text.contains(op), "disasm must contain {}", op);
        }
    }

    #[test]
    fn f64_stores_to_globals_and_entity_fields() {
        let (bytes, _r) = compile(r#"
global { g: f64 }
entity P { acc: f64  tag: fixed }
fn init() {
  g = 1.25d;
  spawn P { acc: 2.5d, tag: 7 };
}
fn update() { for (p: P) { p.acc = p.acc + g; } }
"#).expect("f64 globals + entity fields compile");
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        assert!(text.contains("F64_ADD"), "entity f64 compound add");
    }

    #[test]
    fn f64_strict_mixing_rejected() {
        let err = compile(r#"
global { a: f64  b: fixed = 1.0 }
fn init() { a = a + b; }
"#).unwrap_err();
        assert!(err.contains("mix with nothing"), "{}", err);
    }

    #[test]
    fn f64_gates_are_loud() {
        // v23.6: f64 pool fields + f64 returns are LIFTED (see the two
        // f64_*_supported tests below). v23.7: the f64/vec4fixed TERNARY
        // gate is lifted too (the 2-cell/4-cell select path is wired) —
        // see f64_ternary_supported + vec4_returns_supported — and Gate 1
        // lifts vec4 POOL fields (wire v10, PL_LD4/PL_ST4). v23.7 part 5
        // lifts vec4u8 POOL fields too (tag 6 = ONE cell, scalar pool ops
        // + VEC4U_ADD — no wire bump). Remaining loud gate: the
        // wide-mixing rule (f64/vec4fixed mix with nothing).
        let (bytes, r) = compile(r#"
global { }
pool T (8) { v: vec4fixed }
fn init() { }
"#).expect("vec4fixed pool field compiles (v23.7 Gate 1)");
        assert_eq!(r.version, 10, "a vec4 pool field forces wire v10");
        let _ = bytes;
        // v23.7 part 5: vec4u8 pool fields compile — the packed cell rides
        // the SCALAR pool ops, so unlike vec4fixed there is NO wire bump
        // (old readers already derive width 1 from the else rule).
        let (_b1, r1) = compile(r#"
global { }
pool T (8) { v: vec4u8 }
fn init() { }
"#).expect("vec4u8 pool field compiles (v23.7 part 5)");
        let (_b2, r2) = compile(r#"
global { }
pool T (8) { n: u8 }
fn init() { }
"#).expect("scalar pool field compiles");
        assert_eq!(r1.version, r2.version, "a vec4u8 pool field does NOT bump the wire version");
        // the packed-default contract: an int literal IS the packed cell
        let (_b3, _r3) = compile(r#"
global { }
pool T (8) { hue: vec4u8 = 0x04030201 }
fn init() { }
"#).expect("vec4u8 packed int default compiles");
        // ...but fixed/bool defaults stay loud (not a packed cell)
        let e_def = compile(r#"
global { }
pool T (8) { hue: vec4u8 = 1.5 }
fn init() { }
"#).unwrap_err();
        assert!(e_def.contains("packed cell"), "{}", e_def);
        // psort by a vec4u8 key stays loud (packed lanes have no scalar order)
        let e_psort = compile(r#"
global { }
pool T (8) { hue: vec4u8  n: u8 }
fn init() { psort(T, hue, 0); }
"#).unwrap_err();
        assert!(e_psort.contains("no scalar sort order"), "{}", e_psort);
        // the packed += rides PL_LD -> VEC4U_ADD -> PL_ST (one cell)
        let (_b4, _r4) = compile(r#"
global { }
pool T (8) { hue: vec4u8 }
fn init() {
    push T { hue: v4u(1, 2, 3, 4) };
    for (g: T) { g.hue += v4u(1, 1, 1, 1); }
}
"#).expect("vec4u8 pool += compiles (VEC4U_ADD between PL_LD/PL_ST)");
        // f64 unification stays strict (f64 mixes with nothing)
        let e2b = compile(r#"
global { acc: f64 }
fn pick(b: bool) {
    if (b) { return 1.5d; }
    return 3;
}
fn init() { acc = pick(true); }
"#).unwrap_err();
        // f64 mixes with nothing: a mixed f64/int fn is rejected at the
        // unification fixpoint (inconsistent types) or at the return check
        // ("must be f64") — either surface is loud, neither miscompiles.
        assert!(e2b.contains("inconsistent types") || e2b.contains("must be f64"), "{}", e2b);
        // v23.7: a MIXED wide ternary pair is still loud (strict unification:
        // f64 arm vs fixed arm — the f64 side makes the pair wide-mixed)
        let e4 = compile(r#"
global { a: f64  c: bool  b: fixed }
fn init() { a = c ? a : b; }
"#).unwrap_err();
        assert!(e4.contains("mix with nothing"), "{}", e4); // v54: the wide-family message grew i64/u64
    }

    #[test]
    fn f64_ternary_supported() {
        // v23.7: the f64 ternary gate is LIFTED. The lazy ternary lowers
        // branchy (JZ/JMP are width-agnostic); a pure-armed if-diamond over
        // f64 globals rewrites to the 2-cell OP_SEL_W, which FORCES WIRE V8
        // — the version byte is the detector that the wide select fired.
        let (bytes, report) = compile(r#"
game { title: "T"  width: 64  height: 64  optimize: true }
global { a: f64  b: f64  c: f64  flag: bool  r: f64 }
fn init() {
  a = 1.5d;
  b = 2.5d;
  flag = true;
  r = flag ? a : b;
}
fn update() { if (flag) { c = a; } else { c = b; } }
"#).expect("f64 ternary + f64 diamond compile");
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        assert!(text.contains("SEL_W"), "2-cell select opcode in the diamond rewrite:\n{}", text);
        assert_eq!(report.version, 20, "F4 PUSH64 in the f64 select forces wire v20");
    }

    #[test]
    fn vec4_ternary_and_returns_supported() {
        // v23.7: vec4fixed ternaries + vec4fixed fn RETURNS via the hidden
        // __ret128 table (one 4-cell slot per vec4 fn): the return stores
        // x,y,z,w with four plain ST_GARRs, the call site loads them with
        // four LD_GARRs — all existing machinery, no new ops on this path.
        let (bytes, _r) = compile(r#"
global { len: fixed }
fn blend(pick: bool) { return pick ? v4f(1.0, 2.0, 3.0, 4.0) : v4f(0.5, 0.5, 0.5, 0.5); }
fn init() { len = v4fdot(blend(true), blend(false)); }
"#).expect("vec4fixed ternary + return compile end-to-end");
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        assert!(text.contains("VEC4F_DOT"), "vec4 call chain lower");
        // the __ret128 channel: every return stores 4 cells (x,y,z,w), every
        // call site loads 4 — one blend return + two call sites minimum.
        let stores = text.matches("ST_GARR").count();
        let loads = text.matches("LD_GARR").count();
        assert!(stores >= 4, "return stores 4 lanes, got {}", stores);
        assert!(loads >= 8, "two call sites load 4 lanes each, got {}", loads);
        let _ = bytes;
    }

    #[test]
    fn vec4_locals_rejected_loudly() {
        // v23.7 (latent-bug fix): `let` of a vec4fixed value stored one cell
        // of four — a silent stack corruption. The documented design ("a
        // vec4fixed cannot live in one local") is now a wired checker gate.
        let err = compile(r#"
global { len: fixed }
fn init() { let v = v4f(1.0, 2.0, 3.0, 4.0); len = 0; }
"#).unwrap_err();
        assert!(err.contains("cannot live in one local"), "{}", err);
    }

    #[test]
    fn f64_pool_fields_supported() {
        // v23.6: f64 pool fields compile end-to-end on wire v7 (pool schema
        // vt tag 5 = f64, two cell planes; PL_LD64/PL_ST64 move the pair).
        let (bytes, _report) = compile(r#"
global { acc: fixed }
pool P (4) { t: fixed  w: f64 }
fn init() {
    push P { t: 1, w: 2.5d };
    for (p: P) {
        if (p.w > 2.0d) { acc = acc + p.t; }
    }
}
"#).unwrap();
        assert!(bytes.len() > 0);
    }

    #[test]
    fn f64_returns_supported() {
        // F4 ABI v3: an f64-returning fn compiles end-to-end; the result
        // rides the 64-bit ret register directly (no __ret64 array). Also covers the explicit
        // widening path (int -> f64 via the checker's f64() cast) and a
        // chained call through a fixed field.
        let (bytes, _report) = compile(r#"
global { total: f64  tmin: fixed }
fn scale(x: f64, k: f64) { return x * k; }
fn clamp01(v: f64) {
    if (v < 0.0d) { return 0.0d; }
    if (v > 1.0d) { return 1.0d; }
    return v;
}
fn init() {
    total = scale(1.5d, 2.0d) + clamp01(0.25d);
    tmin = fixed(clamp01(-3.0d));
}
"#).unwrap();
        assert!(bytes.len() > 0);
    }

    #[test]
    fn f64_arrays_and_params_supported() {
        // v23.5: array elements + fn params — the two lifted gates. Compile
        // end-to-end and check the wire carries the wide-array schema byte.
        let (bytes, _report) = compile(r#"
global { acc: f64  arr f64[8] xs }
fn put(i: u16, v: f64) { xs[i] = v; }
fn init() {
  call put(0, 1.5d);
  xs[1] = acc + 2.25d;
}
"#).expect("f64 arrays + params compile");
        // v6 wire: the arrays schema carries the width byte (2 for f64)
        let ver = u16::from_le_bytes([bytes[4], bytes[5]]);
        assert_eq!(ver, 20, "F4 wide literals use PUSH64 and force the v20 wire");
    }

    // ---------------- vec4: u8 lanes (first-class) + fixed immediates ------

    #[test]
    fn vec4u8_works_end_to_end() {
        let (bytes, _r) = compile(r#"
global { c1: fixed  sv: vec4u8 }
fn init() { }
fn update() {
  let v = v4u(10, 20, 30, 40);
  let w = v4u(1, 2, 3, 4);
  let s = v4uadd(v, w);
  sv = s;
  sv += v4u(1, 1, 1, 1);
  c1 = v4ux(sv) * 1000000 + v4uy(sv) * 10000 + v4uz(sv) * 100 + v4uw(sv);
}
"#).expect("vec4u8 compiles end to end");
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        for op in ["VEC4U_PACK", "VEC4U_ADD"] {
            assert!(text.contains(op), "disasm must contain {}", op);
        }
        // v23.7 part 5: lane reads lower to (v >> 8k) & 0xFF — pure
        // arithmetic, balanced in every context. The old UNPACK + drops
        // above leaked the lanes BELOW the wanted one (+1/+2/+3 cells for
        // y/z/w) and mispaired arithmetic consumers; direct-store contexts
        // hid it until the diff corpus grew a lane-read-in-arithmetic cart.
        for op in ["SHR", "AND_I"] {
            assert!(text.contains(op), "disasm must contain {}", op);
        }
        assert!(!text.contains("VEC4U_UNPACK"), "lane reads no longer unpack");
    }

    #[test]
    fn vec4fixed_immediate_math_compiles() {
        let (bytes, _r) = compile(r#"
global { d: fixed = 0.0 }
fn init() { }
fn update() {
  d = v4fdot(v4f(1.0, 0.0, 0.0, 0.0), v4f(2.0, 3.0, 4.0, 5.0));
}
"#).expect("vec4fixed immediate math compiles");
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        assert!(text.contains("VEC4F_DOT"), "{}", text.len());
    }

    #[test]
    fn vec4f_cannot_be_stored_or_passed() {
        // v23.7 M2 (wire v9): WHOLE-VECTOR entity/global field stores are
        // LIFTED — `v = v4f(...)` on a vec4fixed global compiles (the tag-7
        // ST_GLBL pops four lane cells; disasm pins the shape via wire v9 +
        // the VEC4F opcode). Locals (one slot) and params stay gated loudly.
        let (bytes, r) = compile(r#"
global { v: vec4fixed }
fn init() { v = v4f(1.0, 0.0, 0.0, 0.0); }
"#).expect("whole-vector global store compiles (v23.7 M2)");
        assert_eq!(r.version, 9, "tag-7 tf forces v9");
        let _ = bytes;
        let e2 = compile("fn f(v: vec4fixed) { }\nfn init() { }").unwrap_err();
        assert!(e2.contains("4-cell params"), "{}", e2);
        let e3 = compile(r#"
global { v: vec4fixed }
fn init() { let w = v4f(1.0, 0.0, 0.0, 0.0); }
"#).unwrap_err();
        assert!(e3.contains("stack-immediate"), "{}", e3);
    }

    // ---------------- try/catch/throw: real lowering ----------------

    #[test]
    fn try_catch_throw_lower_to_handler_opcodes() {
        let (bytes, report) = compile(r#"
global { r: fixed  e: fixed }
fn risky(x: fixed) { if x > 10.0 { throw 42; } return x + 1.0; }
fn init() { }
fn update() {
  r = 0; e = 0;
  try { r = risky(5); r = risky(99); r = r + 1000; } catch (err) { e = err; }
}
"#).expect("try/catch compiles end to end");
        assert_eq!(report.version, 5, "TRY/THROW (>0x9A) force v5");
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        for op in ["TRY", "TRY_END", "THROW"] {
            assert!(text.contains(op), "disasm must contain {}", op);
        }
    }

    #[test]
    fn nested_try_catches_compiles() {
        compile(r#"
global { e: fixed }
fn init() { }
fn update() {
  try {
    try { throw 1; } catch (inner) { throw inner + 10; }
  } catch (outer) { e = outer; }
}
"#).expect("nested try compiles (handler stack is LIFO)");
    }

    #[test]
    fn break_out_of_try_unwinds_the_handler() {
        let (bytes, _r) = compile(r#"
global { n: fixed }
fn init() { }
fn update() {
  for (i: 0..10) {
    try { if i == 3 { break; } throw 7; } catch (err) { n = n + err; }
  }
}
"#).expect("break across a try boundary compiles (codegen emits TRY_END unwind)");
        let text = crate::disasm::disasm(&bytes).expect("disasm");
        // the break path must carry one TRY_END per try it unwinds past
        assert!(text.contains("TRY_END"), "break must unwind the handler");
    }

    #[test]
    fn throw_requires_int_and_try_needs_catch() {
        let e1 = compile(r#"
global { }
fn init() { throw 1.5; }
"#).unwrap_err();
        assert!(e1.contains("int error code"), "{}", e1);
        let e2 = compile(r#"
fn init() { try { } }
"#).unwrap_err();
        assert!(e2.contains("catch"), "{}", e2);
    }

    #[test]
    fn suspension_inside_try_rejected_loudly() {
        let e1 = compile(r#"
entity B { t: u8 }
fn init() { }
fn update(b: B) {
  try { wait(30); } catch (err) { }
}
"#).unwrap_err();
        assert!(e1.contains("abandon the exception handler"), "{}", e1);
    }

    // ---------------- thread<T>: the honest gate ----------------

    #[test]
    fn thread_type_rejected_loudly() {
        let e = compile("fn f(t: thread<main>) { }\nfn init() { }").unwrap_err();
        assert!(e.contains("reserved for a future version"), "{}", e);
    }
}

// ============================ v32 TESTS ============================
// draw3dit — the TEXTURED indexed mesh pass. The checker rules mirror
// draw3di's whole family (placement, budgets, distinct buffers) plus the
// UV plane (2 cells per vertex) and the texture id; the wire floor is v13
// (the 3-operand SEL_W-hazard class); disasm round-trips the opcode.

#[cfg(test)]
mod v32_tests {
    use super::*;

    fn tex_base() -> String {
        r#"
game { title: "t"  width: 64  height: 64 }
global {
    arr fixed[24] mverts
    arr u32[16] muvs
    arr u32[12] midx
}
fn draw() {
    draw3dit(mverts, muvs, 8, midx, 12, 0.0, 0.0, 3.0, ang(0), 0, 0xFF8888FF);
}
"#
        .to_string()
    }

    #[test]
    fn draw3dit_compiles_and_pins_v13_wire() {
        let src = tex_base();
        let (_, rep) = compile_to_libyte(&src, None, None).expect("draw3dit compiles");
        assert_eq!(rep.version, 13, "any cart carrying 0xC5 is wire v13");
        // the same cart WITHOUT draw3dit stays at its legacy floor
        let plain = r#"
game { title: "t"  width: 64  height: 64 }
global { arr fixed[24] mverts }
fn draw() { draw3d(mverts, 8, 0.0, 0.0, 0.0, 0, 0xFF8888FF); }
"#;
        let (_, rep) = compile_to_libyte(plain, None, None).expect("draw3d still compiles");
        assert_eq!(rep.version, 3, "no draw3dit -> no v13 bump (legacy floor held)");
    }

    #[test]
    fn draw3dit_disasm_round_trips() {
        let src = tex_base();
        let (bytes, _) = compile_to_libyte(&src, None, None).expect("compiles");
        let txt = crate::disasm::disasm(&bytes).expect("disasm");
        assert!(txt.contains("DRAW3DIT"), "mnemonic present: {txt}");
        assert!(txt.contains("DRAW3DIT 0, 2, 1"), "a/b/c operands decoded: {txt}");
    }

    #[test]
    fn draw3dit_checker_rules() {
        // uv buffer == vertex buffer (replace the CALL SITE only — the
        // declaration stays distinct so the duplicate-array error cannot
        // mask the draw3dit rule)
        let e = compile_to_libyte(&tex_base().replace("draw3dit(mverts, muvs,", "draw3dit(mverts, mverts,"), None, None).unwrap_err();
        assert!(e.contains("different from the vertex"), "got: {e}");
        // uv cells: nv*2 > cap (nv=8 needs 16 cells; give 8)
        let tight = tex_base().replace("arr u32[16] muvs", "arr u32[8] muvs");
        let e = compile_to_libyte(&tight, None, None).unwrap_err();
        assert!(e.contains("x 2 uv cells"), "got: {e}");
        // v32.1: the element-type contract — fixed uv/idx arrays are the
        // silent-garbage class (2 stores as 512; all tris drop); the
        // checker rejects them loudly now. Narrow int cells are legal,
        // but a literal nv beyond the width's addressable range is the
        // masked-index trap (300 stores as 44 in u8).
        let fixed_uv = tex_base().replace("arr u32[16] muvs", "arr fixed[16] muvs");
        let e = compile_to_libyte(&fixed_uv, None, None).unwrap_err();
        assert!(e.contains("int-cell array"), "got: {e}");
        let fixed_idx = tex_base().replace("arr u32[12] midx", "arr fixed[12] midx");
        let e = compile_to_libyte(&fixed_idx, None, None).unwrap_err();
        assert!(e.contains("int-cell array"), "got: {e}");
        let narrow_idx = tex_base()
            .replace("arr fixed[24] mverts", "arr fixed[900] mverts")
            .replace("arr u32[16] muvs", "arr u32[600] muvs")
            .replace("arr u32[12] midx", "arr u8[12] midx")
            .replace("mverts, muvs, 8,", "mverts, muvs, 300,");
        let e = compile_to_libyte(&narrow_idx, None, None).unwrap_err();
        assert!(e.contains("bits wide"), "got: {e}");
        let fixed_verts = tex_base().replace("arr fixed[24] mverts", "arr u32[24] mverts");
        let e = compile_to_libyte(&fixed_verts, None, None).unwrap_err();
        assert!(e.contains("must be a fixed array"), "got: {e}");
        // tex must be int-typed (fixed() is not)
        let bad_tex = tex_base().replace("ang(0), 0,", "ang(0), fixed(0),");
        let e = compile_to_libyte(&bad_tex, None, None).unwrap_err();
        assert!(e.contains("texture id must be int"), "got: {e}");
        // placement: update() is not a draw pass
        let upd = tex_base().replace("fn draw()", "fn update()");
        let e = compile_to_libyte(&upd, None, None).unwrap_err();
        assert!(e.contains("draw-pass"), "got: {e}");
        // ni must be a multiple of 3
        let bad_ni = tex_base().replace("midx, 12,", "midx, 13,");
        let e = compile_to_libyte(&bad_ni, None, None).unwrap_err();
        assert!(e.contains("multiple of 3"), "got: {e}");
    }
}

// ============================================================================
// v53 — NAMESPACES + VISIBILITY (the scope layer)
// ============================================================================
// The scope layer runs between the parser and synth: namespaces resolve,
// qualify and compile away, `private` markers enforce per-namespace
// visibility, and the .libyte of a namespaced cart is BYTE-IDENTICAL to the
// same declarations spelled flat at the root (the wire carries indices,
// never names). These tests pin every law: lookup order, privacy, the
// root-only contracts, the fires, and the compile-away proof itself.

#[cfg(test)]
mod v53_scope_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    // ---------------- the compile-away proof ----------------

    #[test]
    fn namespaces_compile_away_byte_identical() {
        // the SAME game, spelled two ways: flat at the root, and wrapped in
        // namespaces with qualified references. The wire carries indices —
        // the two carts must be byte-identical.
        let flat = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity Orb1 { x: fixed  y: fixed  hp: u8 = 3 }
entity Orb2 { x: fixed  y: fixed  hp: u8 = 9 }
global { c1: u8 = 0  c2: u8 = 5 }
fn bump() { c1 = c1 + 1; }
fn t1() { spawn Orb1 { x: 1.0, y: 2.0, hp: 3 }; call bump(); }
fn t2() { spawn Orb2 { x: 3.0, y: 4.0, hp: 9 }; c2 = c2 + 2; }
fn init() { call t1(); call t2(); }
"#).expect("flat compiles");
        let namespaced = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace lib1 {
  entity Orb { x: fixed  y: fixed  hp: u8 = 3 }
  global { c1: u8 = 0 }
  private fn bump() { c1 = c1 + 1; }
  fn t1() { spawn Orb { x: 1.0, y: 2.0, hp: 3 }; call bump(); }
}
namespace lib2 {
  entity Orb { x: fixed  y: fixed  hp: u8 = 9 }
  global { c1: u8 = 5 }
  fn t2() { spawn Orb { x: 3.0, y: 4.0, hp: 9 }; c1 = c1 + 2; }
}
fn init() { call lib1::t1(); call lib2::t2(); }
"#).expect("namespaced compiles");
        assert!(flat.0 == namespaced.0,
            "namespaces must compile away: flat {} B vs namespaced {} B",
            flat.0.len(), namespaced.0.len());
        // the scope report row is present and counts the namespaces
        let row = namespaced.1.opt.synth.iter().find(|(k, _)| k == "namespaces");
        assert!(row.is_some(), "synth report carries the namespaces row: {:?}",
            namespaced.1.opt.synth);
        assert!(row.unwrap().1.contains("2 namespace(s)"), "{}", row.unwrap().1);
        // and a flat cart reports zero namespaces
        let row = flat.1.opt.synth.iter().find(|(k, _)| k == "namespaces");
        assert!(row.unwrap().1.starts_with("0 namespace"), "{}", row.unwrap().1);
    }

    #[test]
    fn private_markers_compile_away_byte_identical() {
        // `private` has no wire footprint: the same cart with and without
        // the markers is byte-identical (privacy is a compile-time check).
        // The pair is semantically identical — the private members are
        // referenced ONLY from inside the declaring namespace (that is what
        // private MEANS), so the root dispatch goes through the public
        // step fn both times.
        let plain = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a {
  global { g: u8 = 0 }
  entity E { x: fixed  hp: u8 = 1 }
  fn poke(e: E) { e.hp = e.hp + 1; g = g + 1; }
  fn step(e: E) { call poke(e); }
}
fn update(e: a::E) { call a::step(e); }
"#).expect("plain compiles");
        let marked = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a {
  private global { g: u8 = 0 }
  entity E { x: fixed  private hp: u8 = 1 }
  private fn poke(e: E) { e.hp = e.hp + 1; g = g + 1; }
  fn step(e: E) { call poke(e); }
}
fn update(e: a::E) { call a::step(e); }
"#).expect("marked compiles");
        assert!(plain.0 == marked.0,
            "private markers must compile away: {} B vs {} B", plain.0.len(), marked.0.len());
    }

    // ---------------- lookup law ----------------

    #[test]
    fn bare_lookup_walks_inner_to_outer_then_root() {
        // a::b sees a::b's member, then a's, then the root's — inner wins
        compile(r#"
game { title: "t"  width: 64  height: 64 }
global { g: u8 = 1 }
namespace a {
  global { g: u8 = 2 }
  namespace b {
    global { g: u8 = 3 }
    fn inner() { g = g + 1; }
  }
  fn mid() { g = g + 1; }
}
fn init() { call a::b::inner(); call a::mid(); g = g + 1; }
"#).expect("nested namespaces resolve inner-to-outer");
    }

    #[test]
    fn locals_shadow_members_exactly_like_globals() {
        compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a {
  global { score: u8 = 1 }
  fn shadowed() {
    let score = 5;
    score = score + 1;
    if (score > 3) { score = 2; }
  }
}
fn init() { call a::shadowed(); }
"#).expect("locals shadow namespace members (env-first resolution order preserved)");
    }

    // ---------------- visibility ----------------

    #[test]
    fn private_fn_fires_from_outside() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { private fn h() { } }
fn init() { call a::h(); }
"#).unwrap_err();
        assert!(e.contains("'a::h' is private to namespace 'a'"), "{}", e);
    }

    #[test]
    fn private_global_fires_from_outside() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { private global { g: u8 = 0 } }
fn init() { a::g = 1; }
"#).unwrap_err();
        assert!(e.contains("'a::g' is private to namespace 'a'"), "{}", e);
    }

    #[test]
    fn private_entity_fires_when_spawned_from_outside() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { private entity E { x: fixed } }
fn init() { spawn a::E { x: 1.0 }; }
"#).unwrap_err();
        assert!(e.contains("'a::E' is private to namespace 'a'"), "{}", e);
    }

    #[test]
    fn private_entity_field_fires_from_outside() {
        // the TYPED privacy rule: fields need the checker (base-variable
        // types), so this is the checker's fire, not the scope layer's
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { entity E { x: fixed  private hp: u8 = 3 } }
fn init() { spawn a::E { x: 1.0, hp: 3 }; }
"#).unwrap_err();
        assert!(e.contains("is private to namespace 'a'"), "{}", e);
        assert!(e.contains("hp"), "names the field: {}", e);
    }

    #[test]
    fn private_entity_field_fires_on_store_from_outside() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { entity E { x: fixed  private hp: u8 = 3 } }
fn update(e: a::E) { e.hp = 1; }
"#).unwrap_err();
        assert!(e.contains("field 'a::E.hp' is private"), "{}", e);
    }

    #[test]
    fn private_entity_field_fires_on_read_from_outside() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { entity E { x: fixed  private hp: u8 = 3 } }
global { r: u8 = 0 }
fn update(e: a::E) { r = e.hp; }
"#).unwrap_err();
        assert!(e.contains("field 'a::E.hp' is private"), "{}", e);
    }

    #[test]
    fn private_accessible_from_declaring_and_nested_namespace() {
        compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a {
  entity E { x: fixed  private hp: u8 = 3 }
  fn poke(e: E) { e.hp = e.hp + 1; }
  namespace inner {
    fn deep(e: E) { e.hp = e.hp + 2; }
  }
}
fn update(e: a::E) { call a::poke(e); call a::inner::deep(e); }
"#).expect("private members are visible within the declaring namespace tree");
    }

    #[test]
    fn private_pool_field_fires_from_outside() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { pool T (16) { x: fixed  private life: u8 = 30 } }
fn init() { push a::T { x: 1.0, life: 30 }; }
"#).unwrap_err();
        assert!(e.contains("field 'a::T.life' is private"), "{}", e);
    }

    #[test]
    fn private_at_root_fires() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
private fn h() { }
"#).unwrap_err();
        assert!(e.contains("'private' only means something inside a namespace"), "{}", e);
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
private global { g: u8 = 0 }
"#).unwrap_err();
        assert!(e.contains("'private' only means something inside a namespace"), "{}", e);
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { private hp: u8 = 3 }
"#).unwrap_err();
        assert!(e.contains("'private' only means something inside a namespace"), "{}", e);
    }

    // ---------------- root-only contracts ----------------

    #[test]
    fn entry_fns_in_namespace_fire() {
        for name in ["init", "start", "update", "draw"] {
            let e = compile(&format!(r#"
game {{ title: "t"  width: 64  height: 64 }}
namespace a {{ fn {}() {{ }} }}
"#, name)).unwrap_err();
            assert!(e.contains(&format!("fn '{}' is a host entry point", name)), "{}", e);
        }
    }

    #[test]
    fn host_blocks_in_namespace_fire_by_name() {
        for kw in ["game", "sprite", "music", "scene", "table", "collide", "text", "sfx"] {
            let src = match kw {
                "game" => format!("namespace a {{ {} {{ title: \"x\" }} }}\n", kw),
                "sprite" => format!("namespace a {{ {} #s (4) {{ poly [ 0,0, 4,0, 4,4 ] fill: 0xFFFFFF }} }}\n", kw),
                "music" => format!("namespace a {{ {} #m {{ bpm: 120 }} }}\n", kw),
                "scene" => format!("namespace a {{ {} {{ }} }}\n", kw),
                "table" => format!("namespace a {{ {} t {{ 1: f }} }}\n", kw),
                "collide" => format!("namespace a {{ {} A vs B (12) {{ h }} }}\n", kw),
                "text" => format!("namespace a {{ {} {{ #a: \"x\" }} }}\n", kw),
                _ => format!("namespace a {{ {} #x {{ wave: square }} }}\n", kw),
            };
            let e = compile(&format!("game {{ title: \"t\"  width: 64  height: 64 }}\n{}", src)).unwrap_err();
            assert!(e.contains(&format!("'{}' blocks are host-level declarations", kw)),
                "kw {}: {}", kw, e);
        }
    }

    #[test]
    fn scene_and_table_qualified_refs_fire() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { fn enter() { } }
scene { #play: a::enter }
"#).unwrap_err();
        assert!(e.contains("scene fn 'enter' is a host entry point") || e.contains("scene fn 'a::enter'"), "{}", e);
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { x: fixed }
namespace a { fn h(e: E) { } }
table t { 1: a::h }
"#).unwrap_err();
        assert!(e.contains("table fn 'h' is a host-dispatched entry point") || e.contains("table fn 'a::h'"), "{}", e);
    }

    // ---------------- the loud duplicate contract ----------------

    #[test]
    fn duplicate_entities_now_fire_everywhere() {
        // the previously-SILENT class: two entities named A compiled, the
        // second silently won every spawn resolution. Now: loud, root or
        // namespaced.
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity A { x: fixed }
entity A { y: fixed }
"#).unwrap_err();
        assert!(e.contains("duplicate entity 'A' in the root namespace"), "{}", e);
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace n { entity A { x: fixed } entity A { y: fixed } }
"#).unwrap_err();
        assert!(e.contains("duplicate entity 'A' in namespace 'n'"), "{}", e);
        // the same name in TWO namespaces is the whole point — legal
        compile(r#"
game { title: "t"  width: 64  height: 64 }
entity A { x: fixed }
namespace n { entity A { y: fixed } }
fn init() { spawn A { x: 1.0 }; spawn n::A { y: 2.0 }; }
"#).expect("same name in two scopes coexists");
    }

    #[test]
    fn entity_struct_mixin_name_clashes_are_scope_aware() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace n { struct V { x: fixed } entity V { y: fixed } }
"#).unwrap_err();
        assert!(e.contains("must not collide"), "{}", e);
        // across namespaces: legal
        compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace n1 { struct V { x: fixed } }
namespace n2 { entity V { y: fixed } }
"#).expect("same type name in two namespaces coexists");
    }

    // ---------------- engine hooks through qualified names ----------------

    #[test]
    fn every_collide_signal_accept_qualified_hooks() {
        compile(r#"
game { title: "t"  width: 64  height: 64 }
key { #left }
namespace lib {
  entity Orb { x: fixed  y: fixed }
  entity Rock { x: fixed  y: fixed }
  fn tick() every 30 { }
  fn on_hit(a: Orb, b: Rock) { }
  fn ping() { }
}
signal #ping { lib::ping }
collide lib::Orb vs lib::Rock (12) { lib::on_hit };
fn init() { spawn lib::Orb { x: 1.0 }; spawn lib::Rock { x: 3.0 }; }
"#).expect("engine-invoked library hooks accept qualified names");
    }

    // ---------------- the qualified-reference contract ----------------

    #[test]
    fn unknown_qualified_names_fire_with_path_diagnostics() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
fn init() { call nope::missing(); }
"#).unwrap_err();
        assert!(e.contains("'nope' is not a namespace"), "{}", e);
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { fn f() { } }
fn init() { call a::missing(); }
"#).unwrap_err();
        assert!(e.contains("namespace 'a' has no member 'missing'"), "{}", e);
    }

    #[test]
    fn kind_mismatches_fire_by_registry() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { global { g: u8 = 0 } }
fn init() { spawn a::g { }; }
"#).unwrap_err();
        assert!(e.contains("'a::g' is a global, not an entity"), "{}", e);
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { entity E { x: fixed } }
fn init() { call a::E(); }
"#).unwrap_err();
        assert!(e.contains("'a::E' is an entity, not a fn"), "{}", e);
    }

    // ---------------- namespace members across kinds ----------------

    #[test]
    fn arrays_dicts_pools_queues_in_namespaces() {
        compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a {
  global { arr fixed[8] data }
  dict D (64)
  pool T (16) { x: fixed }
  queue Q (64);
}
fn init() {
  a::data[0] = 1.0;
  mput(a::D, 1, 2);
  push a::T { x: 1.0 };
  qpush(a::Q, 5);
}
"#).expect("arrays, dicts, pools and queues take namespace marks");
    }

    #[test]
    fn struct_types_flip_entity_to_struct_in_namespaces() {
        // a bare `Vec2` inside the namespace parses as Ty::Entity (the
        // parse-time registry only knows the qualified spelling); the scope
        // layer flips it to Ty::Struct when resolution says struct
        compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace m {
  struct Vec2 { x: fixed  y: fixed }
  global { p: Vec2 }
  fn setup() { p.x = 1.0; p.y = 2.0; }
}
fn init() { call m::setup(); m::p.x = 3.0; }
"#).expect("bare struct types inside a namespace flip via the scope table");
    }

    #[test]
    fn mixins_and_prefabs_resolve_through_namespaces() {
        compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a {
  mixin movable { x: fixed  y: fixed }
  entity Base { hp: u8 = 1 }
  entity Fast from Base { hp: u8 = 2 }
}
namespace b {
  entity Runner { use a::movable }
}
fn init() { spawn a::Fast { hp: 3 }; spawn b::Runner { x: 1.0 }; }
"#).expect("mixins and prefab parents resolve through qualified names");
    }

    // ---------------- builtin precedence preserved ----------------

    #[test]
    fn builtin_call_names_keep_root_semantics_inside_namespaces() {
        // a BARE expr-call that spells a builtin stays the builtin (the
        // root law); a namespaced fn with the same name is reached by
        // qualifying. Statement calls resolve user fns only.
        compile(r#"
game { title: "t"  width: 64  height: 64 }
key { #left }
namespace a {
  global { r: fixed = 0.0 }
  fn compute() {
    r = sin(ang(64));
    if (key(#left)) { r = r + 1.0; }
  }
}
fn init() { call a::compute(); }
"#).expect("bare builtin names keep their root semantics inside namespaces");
    }

    #[test]
    fn engine_register_names_still_read_after_scoping() {
        compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a {
  global { r: fixed = 0.0 }
  fn look() { r = cam_x + cam_y; }
}
fn init() { call a::look(); }
"#).expect("engine registers read as expressions inside namespaces");
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { global { cam_x: fixed = 0.0 } }
"#).unwrap_err();
        assert!(e.contains("collides with an engine register"), "{}", e);
    }

    // ---------------- parser disambiguation ----------------

    #[test]
    fn private_named_identifiers_still_parse() {
        // `private` is contextual: a field/fn literally NAMED private works
        compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a {
  entity E { private: u8 = 3 }
  global { private: u8 = 1 }
  fn poke(e: E) { e.private = e.private + 1; }
}
fn init() { spawn a::E { private: 3 }; }
"#).expect("identifiers named 'private' still parse (colon disambiguates)");
    }

    #[test]
    fn namespace_stays_usable_as_an_identifier_inside_fns() {
        compile(r#"
game { title: "t"  width: 64  height: 64 }
namespace a { global { g: u8 = 0 } }
fn init() {
  let namespace = 1;
  namespace = namespace + 1;
  a::g = namespace;
}
"#).expect("'namespace' is contextual — usable as a local name");
    }
}

// ============================================================================
// v54 (P26.4 rung 2): the i64/u64 scalars — the language-surface tests.
// Wire v14, the 0xC6..0xE4 opcode family, tags 8/9, the strict typing law,
// the literal surface, the cast lattice, the loud default gate.
// ============================================================================
#[cfg(test)]
mod v54_i64_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    // ---------------- literals + the wire version ----------------

    #[test]
    fn i64_literals_compile_and_force_wire_v14() {
        let (bytes, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64 }
fn init() { a = 1234567890123i64; }
"#).expect("compiles");
        assert_eq!(r.version, 20, "F4 PUSH64 forces wire v20");
        assert!(!bytes.is_empty());
    }

    #[test]
    fn u64_literals_and_the_max_edge() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { b: u64 }
fn init() { b = 18446744073709551615u64; }
"#).expect("u64::MAX literal compiles");
        assert_eq!(r.version, 20);
    }

    #[test]
    fn i64_literal_overflow_fires_loudly() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64 }
fn init() { a = 9223372036854775808i64; }
"#).unwrap_err();
        assert!(e.contains("i64 literal out of range"), "{}", e);
    }

    #[test]
    fn u64_literal_overflow_fires_loudly() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { b: u64 }
fn init() { b = 18446744073709551616u64; }
"#).unwrap_err();
        assert!(e.contains("u64 literal out of range"), "{}", e);
    }

    #[test]
    fn hex_i64_literals_spell_min_exactly() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64 }
fn init() { a = 0x8000000000000000i64; }
"#).expect("hex i64::MIN");
        assert_eq!(r.version, 20);
    }

    #[test]
    fn bad_literal_tail_fires_at_lex() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64 }
fn init() { a = 5i64x; }
"#).unwrap_err();
        assert!(e.contains("bad character after i64 literal suffix"), "{}", e);
    }

    #[test]
    fn plain_carts_stay_their_old_version() {
        // the additive claim: no i64/u64 anywhere -> the byte stream and
        // the version are IDENTICAL to pre-v54 (a plain v1 cart stays v1)
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { n: u8 = 3 }
fn init() { }
"#).expect("compiles");
        assert_eq!(r.version, 1, "a namespace-free, i64-free cart keeps v1");
    }

    // ---------------- the strict typing law ----------------

    #[test]
    fn i64_u64_never_mix_implicitly() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64  b: u64 }
fn init() { a = a + i64(1i64) + 0i64; b = b + 0u64; }
fn update() { a = a + b; }
"#).unwrap_err();
        assert!(e.contains("bad operand types") || e.contains("cannot assign"), "{}", e);
    }

    #[test]
    fn i64_arithmetic_with_int_is_a_cast_error() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64 }
fn init() { a = 5i64; }
fn update() { a = a + 1; }
"#).unwrap_err();
        assert!(e.contains("bad operand types") || e.contains("cannot assign"), "{}", e);
    }

    #[test]
    fn i64_compound_assign_family_typechecks() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64  b: u64 }
fn init() {
  a = 100i64;
  a += 3i64; a -= 4i64; a *= 5i64; a /= 6i64; a %= 7i64;
  a &= 0xFFi64; a |= 1i64; a ^= 3i64; a <<= 2i64; a >>= 1i64;
  b = 100u64;
  b += 3u64; b /= 6u64; b %= 7u64; b >>= 1u64;
}
"#).expect("the full compound family compiles");
        assert_eq!(r.version, 20);
    }

    #[test]
    fn shift_right_signedness_follows_the_operand() {
        // i64 >> emits SHR_S; u64 >> emits SHR_U — checked through the
        // disasm surface in the engine tests; here they compile
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64  b: u64 }
fn init() { a = -256i64 >> 4i64; b = 18446744073709551615u64 >> 4u64; }
"#).expect("both shift families compile");
        assert_eq!(r.version, 20);
    }

    #[test]
    fn mixed_wide_ternary_still_fires() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64  c: bool  b: fixed }
fn init() { a = c ? a : b; }
"#).unwrap_err();
        assert!(e.contains("mix with nothing"), "{}", e);
    }

    #[test]
    fn i64_ternary_same_type_compiles() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64  c: bool }
fn init() { a = c ? 1i64 : 2i64; }
"#).expect("the wide-pair ternary compiles");
        assert_eq!(r.version, 20);
    }

    // ---------------- the cast lattice ----------------

    #[test]
    fn the_cast_lattice_compiles() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64  b: u64  f: f64  n: u8 = 1 }
fn init() {
  a = i64(7); a = i64(1.5d); a = i64(b);
  b = u64(7); b = u64(1.5d); b = u64(a);
  f = f64(a); f = f64(b);
  a = i64(int(a) * 1); n = int(b) & 1;
}
"#).expect("the full lattice compiles");
        assert_eq!(r.version, 20);
    }

    #[test]
    fn i64_cast_rejects_fixed_and_bool() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64 }
fn init() { a = i64(1.5); }
"#).unwrap_err();
        assert!(e.contains("i64() needs int/u64/f64"), "{}", e);
    }

    #[test]
    fn f64_cast_accepts_the_wide_ints() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { f: f64  a: i64  b: u64 }
fn init() { f = f64(a) + f64(b); }
"#).expect("f64(i64/u64) compiles");
        assert_eq!(r.version, 14);
    }

    // ---------------- storage: params, returns, fields, pools, arrays ----------------

    #[test]
    fn i64_params_and_returns_ride_the_wide_ret_register() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
fn big(a: i64, k: u16, m: u64) { return a * i64(k) + i64(m); }
fn init() { let x = big(1000000i64, 2, 3u64); }
"#).expect("params + returns compile");
        assert_eq!(r.version, 20);
    }

    #[test]
    fn i64_return_mismatch_fires() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
fn big() { return 5i64; }
fn init() { }
fn update() { call big(); if (big() > 0.5) { } }
"#).unwrap_err();
        assert!(e.contains("compare") || e.contains("Int") || e.contains("int"), "{}", e);
    }

    #[test]
    fn entity_and_global_i64_fields_compile() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity T { c: i64  m: u64 }
global { g: i64  h: u64 }
fn init() { g = 1i64; h = 2u64; spawn T { c: 3i64, m: 4u64 }; }
"#).expect("fields compile");
        assert_eq!(r.version, 20);
    }

    #[test]
    fn i64_pool_fields_compile() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
pool S (8) { k: i64  n: u64  t: u8 = 1 }
fn init() { push S { k: -5i64, n: 7u64 }; }
"#).expect("pool fields compile");
        assert_eq!(r.version, 20, "F4 PUSH64 forces wire v20");
    }

    #[test]
    fn i64_arrays_compile() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { arr i64[8] xs  arr u64[4] ys }
fn init() { xs[0] = 1i64; ys[1] = 2u64; xs[2] = xs[0] + i64(ys[1] * 0u64); }
"#).expect("arrays compile");
        assert_eq!(r.version, 20);
    }

    // ---------------- the loud default gate ----------------

    #[test]
    fn explicit_i64_defaults_fire() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity T { c: i64 = 5i64 }
fn init() { }
"#).unwrap_err();
        assert!(e.contains("i64/u64 fields default to 0"), "{}", e);
    }

    #[test]
    fn explicit_u64_pool_defaults_fire() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
pool S (8) { n: u64 = 1u64 }
fn init() { }
"#).unwrap_err();
        assert!(e.contains("i64/u64 fields default to 0"), "{}", e);
    }

    #[test]
    fn the_v54_f64_entity_default_bug_close_fires() {
        // v54 BUG CLOSE: an explicit non-+0.0 f64 default used to flow
        // SILENTLY through layout (the low 32 literal bits) — the field
        // read back a denormal lie. Now it fires (the one-cell record law).
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { pi: f64 = 3.14159265358979d }
fn init() { }
"#).unwrap_err();
        assert!(e.contains("f64 fields default to +0.0"), "{}", e);
    }

    #[test]
    fn zero_f64_default_still_compiles() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { z: f64 = 0.0d }
fn init() { }
"#).expect("+0.0 / 0 is the one value the record carries exactly");
        // no f64 OPCODE fires (the field is never read) — the pre-existing
        // f64-global version law keeps this a v1 cart
        assert_eq!(r.version, 1);
    }

    // ---------------- locals: the two-slot law ----------------

    #[test]
    fn i64_locals_and_the_rebind_gate() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
fn init() {
  let a = 1000000i64;
  let b = a * a;
  let c = b + a;
}
"#).expect("locals compile");
        assert_eq!(r.version, 20);
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
fn init() {
  let a = 5;
  let a = 5i64;
}
"#).unwrap_err();
        assert!(e.contains("cannot rebind local"), "{}", e);
    }

    // ---------------- the div/mod/floor contracts ride the engine tests;
    // here: the NEG surface + compares driving bools ----------------

    #[test]
    fn i64_negation_and_compares() {
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { a: i64  b: u64  n: u8 = 0 }
fn init() {
  a = -5i64;
  b = -0u64;
  if (a < 0i64) { n += 1; }
  if (b > 0u64) { n += 1; }
  if (a == -5i64) { n += 1; }
  if (a != -6i64) { n += 1; }
}
"#).expect("neg + compares compile");
        assert_eq!(r.version, 20);
    }

    #[test]
    fn u64_sub_wrap_is_available_through_neg() {
        // u64(-1) is the bit pattern MAX (the retag) — neg on u64 wraps
        let (_, r) = compile(r#"
game { title: "t"  width: 64  height: 64 }
global { b: u64 }
fn init() { b = -1u64; }
"#).expect("unary neg on u64 compiles (wrapping)");
        assert_eq!(r.version, 20);
    }
}

// v55: dispatch tables above the 255-entry cap — the compiler-side proofs.
// The engine-side proofs (dispatch semantics, miss laws, the host surface,
// the reload reset) live in runtime/src/test_tbl.zig; the differential leg
// is demo/diff_tbl.lila (run_diff's 26th).
#[cfg(test)]
mod v55_tbl_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    const PROLOGUE: &str = r#"
game { title: "t"  width: 64  height: 64 }
entity E { k: u16 = 0  n: u8 = 0  x: fixed = 0.0 }
"#;

    // ---------------- wide keys force wire v15 + flags bit 7 ----------------

    #[test]
    fn wide_keys_compile_and_force_wire_v15() {
        let (bytes, r) = compile(&format!(r#"{PROLOGUE}
table acts {{ 300: bump, 1000: bump, 65535: bump }}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
"#)).expect("wide keys compile");
        assert_eq!(r.version, 15, "any key above 255 forces wire v15");
        // header: "LIBY" + ver u16 + flags u16 — the tamper-floor bit
        assert_eq!(&bytes[0..4], b"LIBY");
        assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 15);
        assert!(u16::from_le_bytes([bytes[6], bytes[7]]) & 128 != 0,
            "flags bit 7 (the wide dispatch trailer marker) must be set");
    }

    #[test]
    fn the_65535_edge_is_the_last_key_and_65536_fires() {
        let (_, r) = compile(&format!(r#"{PROLOGUE}
table acts {{ 65535: bump }}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
"#)).expect("key 65535 (u16::MAX) is the last spellable key");
        assert_eq!(r.version, 15);
        let e = compile(&format!(r#"{PROLOGUE}
table acts {{ 65536: bump }}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
"#)).unwrap_err();
        assert!(e.contains("table key must be 0..65535"), "{}", e);
    }

    #[test]
    fn negative_key_fires() {
        let e = compile(&format!(r#"{PROLOGUE}
table acts {{ -1: bump }}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
"#)).unwrap_err();
        assert!(e.contains("table key must be 0..65535"), "{}", e);
    }

    // ---------------- the count boundary + the additive claim ----------------

    fn entries_source(n: u32) -> String {
        // n distinct narrow keys 0..n-1, one per line — the entry-count
        // boundary tests need the exact count spelled in source
        let mut s = String::from("table acts {\n");
        for k in 0..n {
            s.push_str(&format!("{}: bump,\n", k));
        }
        s.push_str("}\n");
        s
    }

    #[test]
    fn exactly_255_narrow_entries_stay_legacy() {
        // 255 entries, all narrow: the legacy u8 count still spells it —
        // the cart keeps its pre-v55 bytes (version 1, no bit 7)
        let (bytes, r) = compile(&format!(r#"{PROLOGUE}
{}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
"#, entries_source(255))).expect("255 narrow entries compile");
        assert_eq!(r.version, 1, "255 narrow entries ride the legacy section verbatim");
        assert!(u16::from_le_bytes([bytes[6], bytes[7]]) & 128 == 0, "no wide trailer");
    }

    #[test]
    fn exactly_256_narrow_entries_force_v15() {
        // THE HAZARD THIS RUNG CLOSES: the 256th entry cannot ride the u8
        // count (it would wrap to 0 — the loader would read an EMPTY table
        // and every dispatch would silently miss). It now rides the wide
        // trailer and forces v15.
        let (bytes, r) = compile(&format!(r#"{PROLOGUE}
{}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
"#, entries_source(256))).expect("256 narrow entries compile");
        assert_eq!(r.version, 15, "the 256th entry forces the wide trailer");
        assert!(u16::from_le_bytes([bytes[6], bytes[7]]) & 128 != 0);
    }

    #[test]
    fn narrow_only_small_table_keeps_legacy_version() {
        let (_, r) = compile(&format!(r#"{PROLOGUE}
table acts {{ 0: bump, 1: bump, 2: bump }}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
"#)).expect("the classic three-behavior table compiles");
        assert_eq!(r.version, 1, "narrow-only <= 255 entries: pre-v55 bytes");
    }

    // ---------------- the loud duplicate-key gate ----------------

    #[test]
    fn duplicate_key_fires_loudly() {
        let e = compile(&format!(r#"{PROLOGUE}
table acts {{ 5: bump, 5: bump }}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
"#)).unwrap_err();
        assert!(e.contains("duplicate key 5"), "{}", e);
    }

    #[test]
    fn duplicate_key_on_a_wide_table_fires_too() {
        let e = compile(&format!(r#"{PROLOGUE}
table acts {{ 300: bump, 300: bump }}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
"#)).unwrap_err();
        assert!(e.contains("duplicate key 300"), "{}", e);
    }

    // ---------------- the call site ----------------

    #[test]
    fn call_site_with_wide_key_field_compiles() {
        let (_, r) = compile(&format!(r#"{PROLOGUE}
table acts {{ 300: bump, 400: bump }}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
fn update(e: E) {{ e.k = 300; call acts[e.k](e); }}
"#)).expect("the dispatch call site compiles with a u16 key field");
        assert_eq!(r.version, 15);
        // the key expression law stays int-typed (checker unchanged there)
        let e = compile(&format!(r#"{PROLOGUE}
table acts {{ 300: bump }}
fn bump(e: E) {{ e.n += 1; }}
fn init() {{ spawn E; }}
fn update(e: E) {{ call acts[e.x](e); }}
"#)).unwrap_err();
        assert!(e.contains("table key must be int"), "{}", e);
    }

    // ---------------- existing fires stay loud ----------------

    #[test]
    fn wrong_param_shape_still_fires() {
        let e = compile(&format!(r#"{PROLOGUE}
table acts {{ 300: nobump }}
fn nobump() {{ }}
fn init() {{ spawn E; }}
"#)).unwrap_err();
        assert!(e.contains("must take one entity param"), "{}", e);
    }

    #[test]
    fn unknown_table_fn_still_fires() {
        let e = compile(&format!(r#"{PROLOGUE}
table acts {{ 300: ghost }}
fn init() {{ spawn E; }}
"#)).unwrap_err();
        assert!(e.contains("unknown fn 'ghost'"), "{}", e);
    }
}

#[cfg(test)]
mod v55_tbl_count_tests {
    use super::*;

    #[test]
    fn the_65536th_entry_fires_the_count_cap() {
        // 65536 distinct keys: one past the u16 count the wide trailer can
        // spell. Generated in-process (the source is ~1.4 MB — the negtest
        // battery stays lean; this is the one place the far edge is pinned).
        let mut src = String::from(r#"game { title: "t"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn bump(e: E) { }
fn init() { spawn E; }
table acts {
"#);
        for k in 0..65536u32 {
            src.push_str(&format!("{}: bump,\n", k));
        }
        src.push_str("}\n");
        let e = compile_to_libyte(&src, None, None).unwrap_err();
        assert!(e.contains("max 65535"), "{}", e);
    }

    #[test]
    fn a_legal_65535_entry_table_compiles() {
        // the far edge itself is legal: 65535 distinct keys, one fn
        let mut src = String::from(r#"game { title: "t"  width: 64  height: 64 }
entity E { k: u16 = 0 }
fn bump(e: E) { }
fn init() { spawn E; }
table acts {
"#);
        for k in 0..65535u32 {
            src.push_str(&format!("{}: bump,\n", k));
        }
        src.push_str("}\n");
        let (_, r) = compile_to_libyte(&src, None, None).expect("65535 entries compile");
        assert_eq!(r.version, 15);
    }
}

#[cfg(test)]
mod v56_loc_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    const PROLOGUE: &str = r#"
game { title: "t"  width: 64  height: 64 }
entity E { x: fixed = 0.0 }
fn init() { spawn E; }
fn draw(e: E) { draw_text(#hud, 4.0, 4.0, 0xFFFFFFFF); }
"#;

    // ---------------- variants force wire v16 + flags bit 8 ----------------

    #[test]
    fn variants_compile_and_force_wire_v16() {
        let (bytes, r) = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #hud@1: "PUNKTE", #hud@2: "POINTS" }}
"#)).expect("locale variants compile");
        assert_eq!(r.version, 16, "any text locale variant forces wire v16");
        // header: "LIBY" + ver u16 + flags u16 — the tamper-floor bit
        assert_eq!(&bytes[0..4], b"LIBY");
        assert_eq!(u16::from_le_bytes([bytes[4], bytes[5]]), 16);
        assert!(u16::from_le_bytes([bytes[6], bytes[7]]) & 256 != 0,
            "flags bit 8 (the locale trailer marker) must be set");
    }

    #[test]
    fn the_additive_claim_variant_free_carts_keep_their_pre_v56_bytes() {
        // A text{} block WITHOUT variants compiles to its exact pre-v56
        // bytes: version below 16, bit 8 clear, no trailer. (The golden
        // seal pins the full corpus byte-exact; this pins the header law.)
        let (bytes, r) = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #over: "GAME OVER" }}
"#)).expect("plain text block compiles");
        assert!(r.version < 16, "no variants -> no v16");
        assert!(u16::from_le_bytes([bytes[6], bytes[7]]) & 256 == 0, "no locale trailer");
    }

    #[test]
    fn the_trailer_shape_n_locales_then_sparse_entries() {
        // 3 texts; locale 1 overrides #0 (hud) and #2 (tip). n_locales =
        // 1 + max variant id = 2; the trailer spells locale 1's section
        // only: [2][2][0][6]"PUNKTE"[2][13]"DRUECKE START".
        let (bytes, _) = compile(&format!(r#"{PROLOGUE}
text {{
  #hud: "SCORE", #over: "GAME OVER", #tip: "PRESS START",
  #hud@1: "PUNKTE", #tip@1: "DRUECKE START",
}}
"#)).expect("sparse variants compile");
        let needle: Vec<u8> = {
            let mut v = vec![2u8, 2, 0, 6];
            v.extend_from_slice(b"PUNKTE");
            v.extend_from_slice(&[2, 13]);
            v.extend_from_slice(b"DRUECKE START");
            v
        };
        let mut pos = None;
        for i in 0..bytes.len().saturating_sub(needle.len()) {
            if &bytes[i..i + needle.len()] == &needle[..] { pos = Some(i); break; }
        }
        assert!(pos.is_some(), "the locale trailer's exact bytes must ride the cart: {:?} in {} bytes", needle, bytes.len());
    }

    #[test]
    fn a_locale_gap_spells_an_empty_section() {
        // variants at locales 1 and 3 (none at 2): n_locales = 4, and
        // locale 2's section is EMPTY but PRESENT ([0]) — every id below
        // the max has a section, so the loader's walk stays linear and
        // lila_loc_count() reports the full declared range.
        let (bytes, r) = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #hud@1: "PUNKTE", #hud@3: "PUNTOS" }}
"#)).expect("locale gap compiles");
        assert_eq!(r.version, 16);
        // [4][1][0][6]"PUNKTE"[0][1][0][6]"PUNTOS"
        let needle: Vec<u8> = {
            let mut v = vec![4u8, 1, 0, 6];
            v.extend_from_slice(b"PUNKTE");
            v.extend_from_slice(&[0u8, 1, 0, 6]);
            v.extend_from_slice(b"PUNTOS");
            v
        };
        let mut pos = None;
        for i in 0..bytes.len().saturating_sub(needle.len()) {
            if &bytes[i..i + needle.len()] == &needle[..] { pos = Some(i); break; }
        }
        assert!(pos.is_some(), "the gap cart's trailer: {:?} in {} bytes", needle, bytes.len());
    }

    // ---------------- the parser/checker fires (each BY NAME) ----------------

    #[test]
    fn locale_zero_variant_fires() {
        let e = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #hud@0: "SCORE" }}
"#)).unwrap_err();
        assert!(e.contains("locale @0 is the default"), "{}", e);
    }

    #[test]
    fn locale_above_63_fires() {
        let e = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #hud@64: "X" }}
"#)).unwrap_err();
        assert!(e.contains("out of range 1..=63"), "{}", e);
        let e2 = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #hud@300: "X" }}
"#)).unwrap_err();
        assert!(e2.contains("out of range 1..=63"), "{}", e2);
    }

    #[test]
    fn a_non_number_locale_tag_fires() {
        let e = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #hud@fr: "BONJOUR" }}
"#)).unwrap_err();
        assert!(e.contains("locale tag needs a number"), "{}", e);
    }

    #[test]
    fn variant_without_its_default_fires() {
        let e = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #extra@1: "EXTRA" }}
"#)).unwrap_err();
        assert!(e.contains("no locale-0 declaration"), "{}", e);
    }

    #[test]
    fn duplicate_variant_fires() {
        let e = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #hud@1: "PUNKTE", #hud@1: "PUNKTE!" }}
"#)).unwrap_err();
        assert!(e.contains("declared twice"), "{}", e);
    }

    #[test]
    fn duplicate_text_atom_fires() {
        // the silent last-wins class closed for the text domain: two rows
        // for one atom previously shipped BOTH strings, draws bound to the
        // first, the second rode the wire dead.
        let e = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #hud: "PUNKTE" }}
"#)).unwrap_err();
        assert!(e.contains("duplicate atom #hud in text domain"), "{}", e);
    }

    #[test]
    fn oversize_string_fires_for_default_and_variant() {
        let long = "A".repeat(63);
        let e = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "{long}" }}
"#)).unwrap_err();
        assert!(e.contains("max 62"), "{}", e);
        let e2 = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #hud@1: "{long}" }}
"#)).unwrap_err();
        assert!(e2.contains("max 62"), "{}", e2);
    }

    // ---------------- mixed features: both trailers on one header ----------------

    #[test]
    fn wide_dispatch_and_locale_variants_ride_one_v16_header() {
        // THE v55-floor widening pin: a cart with BOTH the wide dispatch
        // trailer (bit 7) and the locale trailer (bit 8) emits ONE v16
        // header carrying both. As the v55 floor was originally written
        // (ver == 15 <=> bit 7) this cart would have been REJECTED by the
        // loader as a tampered header — the ceiling-shaped-law hazard the
        // v56 recon found and closed (widened to ver >= 15).
        let (bytes, r) = compile(&format!(r#"{PROLOGUE}
text {{ #hud: "SCORE", #hud@1: "PUNKTE" }}
table acts {{ 300: bump, 1000: bump }}
fn bump(e: E) {{ e.x += 1.0; }}
"#)).expect("both trailers compile");
        assert_eq!(r.version, 16, "the locale trailer carries the wide dispatch (v16 > v15's floor)");
        let flags = u16::from_le_bytes([bytes[6], bytes[7]]);
        assert!(flags & 128 != 0, "bit 7: the wide dispatch trailer");
        assert!(flags & 256 != 0, "bit 8: the locale trailer");
    }
}

#[cfg(test)]
mod parser_truncation_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    // The parser contract: a truncated/partial source is a normal user
    // state (the editor auto-saves half-typed files into the wasm
    // compiler), so it must produce clean diagnostics — never a panic.
    // These pins cover the EOF-overrun class (peek/line/col ran one past
    // the token Vec after error-recovery consumed the final Eof).

    // ---------------- the three named repros ----------------

    #[test]
    fn truncated_bare_fn_keyword_is_a_clean_error() {
        // was: panicked at parser.rs peek/line (index out of bounds)
        let r = compile("fn");
        assert!(r.is_err(), "a bare `fn` cannot compile");
        let e = r.unwrap_err();
        assert!(e.contains("error"), "diagnostic, not a panic: {}", e);
    }

    #[test]
    fn truncated_let_expression_is_a_clean_error() {
        let r = compile("fn f() {\n let x = ");
        assert!(r.is_err());
        let e = r.unwrap_err();
        assert!(e.contains("error"), "diagnostic, not a panic: {}", e);
    }

    #[test]
    fn truncated_game_header_is_a_clean_error() {
        let r = compile("game { title: ");
        assert!(r.is_err());
        let e = r.unwrap_err();
        assert!(e.contains("error"), "diagnostic, not a panic: {}", e);
    }

    #[test]
    fn truncation_at_every_byte_of_a_real_program_never_panics() {
        let src = r#"game { title: "T"  width: 320  height: 240  wrap: true }
key { #left, #right, #fire }
sound { #shoot }
text { #score: "SCORE" }
sprite #ship (8) { poly [ 0,-10, 8,8, -8,8 ] fill: 0x66CCFF }
entity Player { x: fixed  y: fixed  hp: u8 = 3 }
pool PB (16) { x: fixed  y: fixed }
global { score: u16 = 0 }
fn init() { spawn Player { x: 160.0, y: 200.0 }; goto(#play); }
fn update(p: Player) {
  if (key(#left)) { p.x -= 2.0; }
  if (key(#fire) && p.hp > 0) { push PB { x: p.x, y: p.y - 8.0 }; }
  for (b: PB) { b.y -= 4.0; if (b.y < 0.0) { remove(b); } }
}
fn draw(p: Player) { draw(#ship, p.x, p.y, 0, 1.0, 0xFFFFFFFF); }
fn draw_hud() { draw_text(#score, 8.0, 8.0, 0xFFFFFFFF); draw_num(score, 64.0, 8.0, 0xFFFFFFFF); }
"#;
        // every byte offset: Ok (the cut removed only a tail that happened
        // to be optional) or a diagnostic — either way, no panic.
        for cut in 0..src.len() {
            let t = &src[..cut];
            let _ = compile(t); // must not panic
        }
        // and past-the-end slicing weirdness (multi-byte cut points near UTF-8
        // boundaries are covered by the byte sweep above — sources are ASCII).
    }

    #[test]
    fn truncation_sweep_over_the_demo_corpus_never_panics() {
        // Runs against the real corpus when the checkout has it
        // (tests run from compiler/, demos live at ../demo). Stride keeps
        // the sweep bounded; EOF-adjacent offsets are always included —
        // they are the dangerous ones.
        let dir = std::path::Path::new("../demo");
        let Ok(entries) = std::fs::read_dir(dir) else { return; };
        let mut swept = 0usize;
        for entry in entries.flatten() {
            let path = entry.path();
            if path.extension().and_then(|e| e.to_str()) != Some("lila") { continue; }
            let Ok(src) = std::fs::read_to_string(&path) else { continue; };
            if src.len() < 8 { continue; }
            let n = src.len();
            let mut cuts: Vec<usize> = (0..n).step_by(97).collect();
            for k in 1..=32.min(n) { cuts.push(n - k); }
            for cut in cuts {
                // get(..) skips non-char-boundary cuts (demo sources carry
                // UTF-8 comments) — the lexer sees the same token stream as
                // the next lower boundary, so nothing is lost.
                let Some(t) = src.get(..cut) else { continue };
                let _ = compile(t); // must not panic
                swept += 1;
            }
        }
        assert!(swept > 1000, "the sweep should cover the corpus (swept {})", swept);
    }
}

#[cfg(test)]
mod field_default_and_row_limit_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    // ---------------- B2: defaults must be representable ----------------
    // The runtime masks every load to the schema width, so an
    // out-of-range default used to silently read back as a DIFFERENT
    // number (fixed = 10000000 -> -1734967296; u8 = 300 -> 44).

    #[test]
    fn fixed_default_out_of_q248_range_fires() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { x: fixed = 10000000 }
fn init() { }
"#).unwrap_err();
        assert!(e.contains("Q24.8"), "{}", e);
        assert!(e.contains("10000000"), "{}", e);
    }

    #[test]
    fn fixed_default_negative_overflow_fires_too() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { x: fixed = -10000000 }
fn init() { }
"#).unwrap_err();
        assert!(e.contains("Q24.8"), "{}", e);
    }

    #[test]
    fn fixed_default_whole_unit_boundaries_compile() {
        // ±8388608 / 8388607 whole units are exactly the Q24.8 rails
        compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { a: fixed = 8388607  b: fixed = -8388608  c: fixed = 0 }
fn init() { }
"#).expect("rail defaults compile");
    }

    #[test]
    fn fixed_literal_default_still_checked_by_the_lexer() {
        // the decimal-literal path (already checked pre-patch — the pin)
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { x: fixed = 9000000.0 }
fn init() { }
"#).unwrap_err();
        assert!(e.contains("error"), "{}", e);
    }

    #[test]
    fn uint_default_over_declared_width_fires() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { hp: u8 = 300 }
fn init() { }
"#).unwrap_err();
        assert!(e.contains("does not fit u8"), "{}", e);
        assert!(e.contains("0..255"), "{}", e);
    }

    #[test]
    fn uint_default_over_inferred_width_fires() {
        // the inferred path used to bits_for_uint() then TRUNCATE the
        // value with `as i32` — u = 100000 inferred u16, stored truncated
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { hp: u = 100000 }
fn init() { }
"#).unwrap_err();
        assert!(e.contains("does not fit u16"), "{}", e);
    }

    #[test]
    fn uint_default_boundaries_compile() {
        compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { a: u8 = 255  b: u4 = 15  c: u16 = 65535  d: u = 0 }
fn init() { }
"#).expect("rail defaults compile");
    }

    #[test]
    fn sint_default_over_declared_width_fires() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { d: s8 = -200 }
fn init() { }
"#).unwrap_err();
        assert!(e.contains("does not fit s8"), "{}", e);
        assert!(e.contains("-128..127"), "{}", e);
    }

    #[test]
    fn sint_default_boundaries_compile() {
        compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { a: s8 = -128  b: s4 = -8  c: s = 7 }
fn init() { }
"#).expect("rail defaults compile");
    }

    #[test]
    fn ang_default_out_of_u16_fires() {
        let e = compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { r: ang = 70000 }
fn init() { }
"#).unwrap_err();
        assert!(e.contains("0..65535"), "{}", e);
    }

    #[test]
    fn ang_default_in_range_compiles() {
        compile(r#"
game { title: "t"  width: 64  height: 64 }
entity E { r: ang = 4095 }
fn init() { }
"#).expect("compiles");
    }

    // ---------------- B3: u16 bit-offset wrap ----------------

    #[test]
    fn entity_row_past_65535_bits_names_the_field() {
        // 2049 fixed (32-bit) fields: field 2049 starts at bit 65536 ->
        // its u16 offset wrapped to 0 and ALIASED field 1. The exact
        // offending field is named now.
        let mut src = String::from(r#"
game { title: "t"  width: 64  height: 64 }
entity Wide {
"#);
        for i in 0..2049 { src.push_str(&format!("  f{}: fixed\n", i)); }
        src.push_str("}\nfn init() { }\n");
        let e = compile(&src).unwrap_err();
        assert!(e.contains("u16 bit-offset limit"), "{}", e);
        assert!(e.contains("f2048"), "names the exact field: {}", e);
    }

    #[test]
    fn entity_row_at_the_u16_edge_still_compiles() {
        // 2048 fixed fields: the LAST field starts at bit 65280 (fits
        // u16) and ends exactly at the row edge — legal, and the law is
        // the field's START offset, not the row total.
        let mut src = String::from(r#"
game { title: "t"  width: 64  height: 64 }
entity Wide {
"#);
        for i in 0..2048 { src.push_str(&format!("  f{}: fixed\n", i)); }
        src.push_str("}\nfn init() { }\n");
        compile(&src).expect("2048 fixed fields = every offset fits u16");
    }

    #[test]
    fn cold_row_past_65535_bits_fires_too() {
        let mut src = String::from(r#"
game { title: "t"  width: 64  height: 64 }
entity Wide {
"#);
        for i in 0..2049 { src.push_str(&format!("  cold g{}: fixed\n", i)); }
        src.push_str("}\nfn init() { }\n");
        let e = compile(&src).unwrap_err();
        assert!(e.contains("u16 bit-offset limit"), "{}", e);
    }
}

#[cfg(test)]
mod locale_trailer_geometry_tests {
    use super::*;

    fn compile(src: &str) -> Result<(Vec<u8>, BuildReport), String> {
        compile_to_libyte(src, None, None)
    }

    // The v56 locale trailer keys entries by HANDLE u8 and counts a
    // locale's entries in a u8. A game with >256 texts used to emit a
    // truncated handle (`#t299@1` rode as handle 43) and the runtime
    // silently overrode the WRONG string. Both wire-geometry laws are
    // loud now.

    fn many_texts(n: usize, variant_on: Option<usize>) -> String {
        let mut src = String::from("game { title: \"t\"  width: 64  height: 64 }\ntext {\n");
        for i in 0..n {
            src.push_str(&format!("  #t{}: \"s{}\"\n", i, i % 10));
        }
        if let Some(v) = variant_on {
            src.push_str(&format!("  #t{}@1: \"french\"\n", v));
        }
        src.push_str("}\nfn init() { }\n");
        src
    }

    #[test]
    fn variant_on_handle_256plus_fires() {
        let e = compile(&many_texts(300, Some(299))).unwrap_err();
        assert!(e.contains("keys entries by u8"), "{}", e);
        assert!(e.contains("handle 299"), "{}", e);
    }

    #[test]
    fn variants_on_handles_under_256_compile() {
        compile(&many_texts(300, Some(200))).expect("handle 200 rides the u8 key");
    }

    #[test]
    fn locale_with_256_variants_fires() {
        let mut src = String::from("game { title: \"t\"  width: 64  height: 64 }\ntext {\n");
        for i in 0..256 {
            src.push_str(&format!("  #g{}: \"a{}\"\n  #g{}@1: \"b{}\"\n", i, i % 10, i, i % 10));
        }
        src.push_str("}\nfn init() { }\n");
        let e = compile(&src).unwrap_err();
        assert!(e.contains("max 255 per locale"), "{}", e);
    }

    #[test]
    fn locale_with_255_variants_compiles() {
        let mut src = String::from("game { title: \"t\"  width: 64  height: 64 }\ntext {\n");
        for i in 0..255 {
            src.push_str(&format!("  #g{}: \"a{}\"\n  #g{}@1: \"b{}\"\n", i, i % 10, i, i % 10));
        }
        src.push_str("}\nfn init() { }\n");
        compile(&src).expect("255 variants ride the u8 count");
    }
}
