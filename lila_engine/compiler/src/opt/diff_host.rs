//! Slice E9b — runtime half: `DifferentialHost` + 4-channel oracle.
//!
//! The static VDG validator (E9) checks source-to-SSA equivalence.  This
//! module drives two real hosts side by side and compares their observable
//! output channels:
//!
//!   * `DifferentialHost` — `reset(seed, clock)` and `step(input) -> Observed`.
//!   * `Lua54Host` — the stock, unmodified Lua 5.4 binary running a game file
//!     through a small harness.
//!   * `LilaRunnerHost` — the LILA native runner executing the compiled cart
//!     built from the same game source.
//!   * Audio oracle mode compares two rendered WAV files byte-wise and by
//!     max-abs sample delta (software only; no sound card).
//!
//! The Star Catcher pair observes HUD state tokens; it emits no framebuffer
//! and no audio, so those two channels are reported as `unavailable`, never as
//! pass.  Turbo Rush uses the existing Chromium CDP host in
//! `scripts/turbo_diff_fuzz.mjs`; its visual/state/UI channels are emitted in
//! the same report shape by that script.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Clone, Copy, Debug)]
pub struct HostClock {
    pub origin_ms: f64,
    pub dt_ms: f64,
}

#[derive(Clone, Debug, Default)]
pub struct HostInput {
    pub mask: u32,
}

#[derive(Clone, Debug, Default)]
pub struct Observed {
    pub tick: u32,
    pub state_hash: String,
    pub frame_rgb: Vec<u8>,
    pub ui_text: Vec<String>,
    pub pcm: Vec<i16>,
}

pub trait DifferentialHost {
    fn name(&self) -> &str;
    fn reset(&mut self, seed: u64, clock: HostClock) -> Result<(), String>;
    fn step(&mut self, input: &HostInput) -> Result<Observed, String>;
}

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

fn run_capture(cmd: &mut Command) -> Result<String, String> {
    let out = cmd
        .output()
        .map_err(|e| format!("spawn failed: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "host exited {:?}: {}",
            out.status.code(),
            String::from_utf8_lossy(&out.stderr).lines().last().unwrap_or("")
        ));
    }
    let mut s = String::from_utf8_lossy(&out.stdout).into_owned();
    s.push('\n');
    s.push_str(&String::from_utf8_lossy(&out.stderr));
    Ok(s)
}

fn fnv64(bytes: &[u8]) -> u64 {
    let mut h: u64 = 0xcbf29ce484222325;
    for b in bytes {
        h ^= *b as u64;
        h = h.wrapping_mul(0x100000001b3);
    }
    h
}

fn norm_tokens(line: &str) -> Vec<String> {
    line.split_whitespace()
        .map(|t| match t.parse::<f64>() {
            Ok(v) if v.is_finite() => format!("{:.6}", v),
            _ => t.to_string(),
        })
        .collect()
}

/// Parse the last tick's `E9HUD` lines from combined host output.  Numeric
/// values are hashed sorted so that swapping two HUD text lines changes only
/// the UI channel; the ordered lines remain the UI tokens.
fn observe_hud(output: &str, tick: u32) -> Result<Observed, String> {
    let hud: Vec<&str> = output.lines().filter(|l| l.split_whitespace().next() == Some("E9HUD")).collect();
    if hud.len() < 2 {
        return Err(format!("host did not emit two E9HUD lines (got {})", hud.len()));
    }
    let last2 = &hud[hud.len() - 2..];
    let mut ui_text = Vec::new();
    let mut nums: Vec<f64> = Vec::new();
    for line in last2 {
        let toks = norm_tokens(line);
        for t in &toks {
            if let Ok(v) = t.parse::<f64>() {
                if v.is_finite() {
                    nums.push(v);
                }
            }
        }
        ui_text.push(toks.join(" "));
    }
    nums.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let state_bytes = nums.iter().map(|v| format!("{:.6};", v)).collect::<String>();
    let hash = format!("{:016X}", fnv64(state_bytes.as_bytes()));
    Ok(Observed { tick, state_hash: hash, frame_rgb: Vec::new(), ui_text, pcm: Vec::new() })
}

// ---------------------------------------------------------------------------
// Lua 5.4 stock host
// ---------------------------------------------------------------------------

pub struct Lua54Host {
    pub lua_bin: PathBuf,
    pub harness: PathBuf,
    pub game: PathBuf,
    pub seed: u64,
    pub clock: HostClock,
    pub tick: u32,
}

impl Lua54Host {
    pub fn new(lua_bin: impl Into<PathBuf>, harness: impl Into<PathBuf>, game: impl Into<PathBuf>) -> Self {
        Lua54Host {
            lua_bin: lua_bin.into(),
            harness: harness.into(),
            game: game.into(),
            seed: 0,
            clock: HostClock { origin_ms: 0.0, dt_ms: 1000.0 / 60.0 },
            tick: 0,
        }
    }
}

impl DifferentialHost for Lua54Host {
    fn name(&self) -> &str {
        "stock-lua54"
    }
    fn reset(&mut self, seed: u64, clock: HostClock) -> Result<(), String> {
        self.seed = seed;
        self.clock = clock;
        self.tick = 0;
        Ok(())
    }
    fn step(&mut self, _input: &HostInput) -> Result<Observed, String> {
        let n = self.tick + 1;
        let mut cmd = Command::new(&self.lua_bin);
        cmd.arg(&self.harness).arg(&self.game).arg(n.to_string());
        let out = run_capture(&mut cmd)?;
        let obs = observe_hud(&out, self.tick)?;
        self.tick = n;
        Ok(obs)
    }
}

// ---------------------------------------------------------------------------
// LILA native runner host
// ---------------------------------------------------------------------------

pub struct LilaRunnerHost {
    pub runner: PathBuf,
    pub cart: PathBuf,
    pub workdir: PathBuf,
    pub seed: u64,
    pub clock: HostClock,
    pub tick: u32,
    pub last_output: String,
}

impl LilaRunnerHost {
    pub fn new(runner: impl Into<PathBuf>, cart: impl Into<PathBuf>, workdir: impl Into<PathBuf>) -> Self {
        let runner = runner.into();
        let cart = cart.into();
        let runner = std::fs::canonicalize(&runner).unwrap_or(runner);
        let cart = std::fs::canonicalize(&cart).unwrap_or(cart);
        LilaRunnerHost {
            runner,
            cart,
            workdir: workdir.into(),
            seed: 0,
            clock: HostClock { origin_ms: 0.0, dt_ms: 1000.0 / 60.0 },
            tick: 0,
            last_output: String::new(),
        }
    }
}

impl DifferentialHost for LilaRunnerHost {
    fn name(&self) -> &str {
        "lila-native-runner"
    }
    fn reset(&mut self, seed: u64, clock: HostClock) -> Result<(), String> {
        self.seed = seed;
        self.clock = clock;
        self.tick = 0;
        self.last_output.clear();
        std::fs::create_dir_all(&self.workdir)
            .map_err(|e| format!("cannot create workdir {}: {e}", self.workdir.display()))?;
        Ok(())
    }
    fn step(&mut self, _input: &HostInput) -> Result<Observed, String> {
        let n = self.tick + 1;
        let mut cmd = Command::new(&self.runner);
        cmd.current_dir(&self.workdir)
            .arg(&self.cart)
            .arg("--noauto")
            .arg("--no-audio")
            .arg("--frames")
            .arg(n.to_string());
        let out = run_capture(&mut cmd)?;
        let obs = observe_hud(&out, self.tick)?;
        self.last_output = out;
        self.tick = n;
        Ok(obs)
    }
}

// ---------------------------------------------------------------------------
// oracle + report
// ---------------------------------------------------------------------------

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ChannelStatus {
    Pass,
    Fail,
    Unavailable,
}
impl ChannelStatus {
    pub fn name(self) -> &'static str {
        match self {
            ChannelStatus::Pass => "pass",
            ChannelStatus::Fail => "fail",
            ChannelStatus::Unavailable => "unavailable",
        }
    }
}

#[derive(Clone, Debug)]
pub struct ChannelReport {
    pub name: &'static str,
    pub status: ChannelStatus,
    pub checks: usize,
    pub detail: String,
    pub first_tick: Option<u32>,
    pub left: String,
    pub right: String,
}

#[derive(Clone, Debug)]
pub struct OracleReport {
    pub left_host: String,
    pub right_host: String,
    pub ticks: u32,
    pub seed: u64,
    pub clock: HostClock,
    pub channels: Vec<ChannelReport>,
}
impl OracleReport {
    pub fn failed_channels(&self) -> Vec<&'static str> {
        self.channels.iter().filter(|c| c.status == ChannelStatus::Fail).map(|c| c.name).collect()
    }
    pub fn available_failed(&self) -> bool {
        self.channels.iter().any(|c| c.status == ChannelStatus::Fail)
    }
}

pub fn run_pair(
    left: &mut dyn DifferentialHost,
    right: &mut dyn DifferentialHost,
    seed: u64,
    clock: HostClock,
    ticks: u32,
) -> Result<OracleReport, String> {
    left.reset(seed, clock)?;
    right.reset(seed, clock)?;
    let mut state = ChannelReport { name: "state", status: ChannelStatus::Pass, checks: 0, detail: "canonical HUD state hash".into(), first_tick: None, left: String::new(), right: String::new() };
    let mut visual = ChannelReport { name: "visual", status: ChannelStatus::Unavailable, checks: 0, detail: "no framebuffer captured by this host pair".into(), first_tick: None, left: String::new(), right: String::new() };
    let mut ui = ChannelReport { name: "ui_text", status: ChannelStatus::Pass, checks: 0, detail: "ordered normalized HUD tokens".into(), first_tick: None, left: String::new(), right: String::new() };
    let mut audio = ChannelReport { name: "audio", status: ChannelStatus::Unavailable, checks: 0, detail: "game emits no audio".into(), first_tick: None, left: String::new(), right: String::new() };
    let mut saw_frame = false;
    let mut saw_pcm = false;
    for t in 0..ticks {
        let lo = left.step(&HostInput::default())?;
        let ro = right.step(&HostInput::default())?;
        state.checks += 1;
        if lo.state_hash != ro.state_hash && state.status == ChannelStatus::Pass {
            state.status = ChannelStatus::Fail;
            state.first_tick = Some(t);
            state.left = lo.state_hash.clone();
            state.right = ro.state_hash.clone();
            state.detail = format!("state hash differs at tick {t}: {} vs {}", lo.state_hash, ro.state_hash);
        }
        ui.checks += 1;
        if lo.ui_text != ro.ui_text && ui.status == ChannelStatus::Pass {
            ui.status = ChannelStatus::Fail;
            ui.first_tick = Some(t);
            ui.left = lo.ui_text.join(" | ");
            ui.right = ro.ui_text.join(" | ");
            ui.detail = format!("ordered UI tokens differ at tick {t}");
        }
        if !lo.frame_rgb.is_empty() || !ro.frame_rgb.is_empty() {
            saw_frame = true;
            visual.checks += 1;
            if lo.frame_rgb.len() != ro.frame_rgb.len() || lo.frame_rgb != ro.frame_rgb {
                if visual.status != ChannelStatus::Fail {
                    visual.status = ChannelStatus::Fail;
                    visual.first_tick = Some(t);
                    visual.detail = format!("frame byte difference at tick {t}");
                }
            } else if visual.status == ChannelStatus::Pass || visual.status == ChannelStatus::Unavailable {
                visual.status = ChannelStatus::Pass;
            }
        }
        if !lo.pcm.is_empty() || !ro.pcm.is_empty() {
            saw_pcm = true;
            audio.checks += 1;
            if lo.pcm != ro.pcm {
                if audio.status != ChannelStatus::Fail {
                    audio.status = ChannelStatus::Fail;
                    audio.first_tick = Some(t);
                    audio.detail = format!("PCM sample difference at tick {t}");
                }
            } else if audio.status == ChannelStatus::Pass || audio.status == ChannelStatus::Unavailable {
                audio.status = ChannelStatus::Pass;
            }
        }
    }
    if !saw_frame {
        visual.status = ChannelStatus::Unavailable;
    }
    if !saw_pcm {
        audio.status = ChannelStatus::Unavailable;
    }
    Ok(OracleReport {
        left_host: left.name().into(),
        right_host: right.name().into(),
        ticks,
        seed,
        clock,
        channels: vec![state, visual, ui, audio],
    })
}

// ---------------------------------------------------------------------------
// audio oracle: WAV byte-wise + max-abs sample comparison (software)
// ---------------------------------------------------------------------------

fn read_wav_pcm16(path: &Path) -> Result<(Vec<u8>, Vec<i16>), String> {
    let bytes = std::fs::read(path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    if bytes.len() < 44 || &bytes[0..4] != b"RIFF" || &bytes[8..12] != b"WAVE" {
        return Err(format!("{} is not a RIFF/WAVE file", path.display()));
    }
    // Find the data chunk (standard 44-byte header in our carts, but scan).
    let mut pos = 12usize;
    let mut data: Option<&[u8]> = None;
    while pos + 8 <= bytes.len() {
        let id = &bytes[pos..pos + 4];
        let len = u32::from_le_bytes([bytes[pos + 4], bytes[pos + 5], bytes[pos + 6], bytes[pos + 7]]) as usize;
        let start = pos + 8;
        if start + len > bytes.len() {
            break;
        }
        if id == b"data" {
            data = Some(&bytes[start..start + len]);
            break;
        }
        pos = start + len + (len & 1);
    }
    let Some(d) = data else { return Err(format!("{} has no data chunk", path.display())) };
    let mut pcm = Vec::with_capacity(d.len() / 2);
    for ch in d.chunks_exact(2) {
        pcm.push(i16::from_le_bytes([ch[0], ch[1]]));
    }
    Ok((bytes, pcm))
}

pub fn compare_wav(left: &Path, right: &Path) -> Result<OracleReport, String> {
    let (lb, lp) = read_wav_pcm16(left)?;
    let (rb, rp) = read_wav_pcm16(right)?;
    let mut rep = OracleReport {
        left_host: format!("wav:{}", left.display()),
        right_host: format!("wav:{}", right.display()),
        ticks: 0,
        seed: 0,
        clock: HostClock { origin_ms: 0.0, dt_ms: 0.0 },
        channels: vec![
            ChannelReport { name: "state", status: ChannelStatus::Unavailable, checks: 0, detail: "audio-only comparison".into(), first_tick: None, left: String::new(), right: String::new() },
            ChannelReport { name: "visual", status: ChannelStatus::Unavailable, checks: 0, detail: "audio-only comparison".into(), first_tick: None, left: String::new(), right: String::new() },
            ChannelReport { name: "ui_text", status: ChannelStatus::Unavailable, checks: 0, detail: "audio-only comparison".into(), first_tick: None, left: String::new(), right: String::new() },
        ],
    };
    let n = lp.len().min(rp.len());
    let mut max_abs: i32 = 0;
    let mut diff_samples = 0usize;
    for i in 0..n {
        let d = (lp[i] as i32 - rp[i] as i32).abs();
        if d > 0 {
            diff_samples += 1;
        }
        if d > max_abs {
            max_abs = d;
        }
    }
    let mut sum_sq: f64 = 0.0;
    for (a, b) in lp.iter().zip(rp.iter()) {
        let d = (*a as f64) - (*b as f64);
        sum_sq += d * d;
    }
    let rms_diff = if n == 0 { 0.0 } else { (sum_sq / n as f64).sqrt() };
    let bytes_equal = lb == rb;
    let pass = bytes_equal && lp.len() == rp.len();
    let detail = format!(
        "wav_bytes_equal={bytes_equal} left_bytes={} right_bytes={} left_samples={} right_samples={} diff_samples={diff_samples} max_abs={max_abs} rms_diff={rms_diff:.6}",
        lb.len(), rb.len(), lp.len(), rp.len()
    );
    rep.channels.push(ChannelReport {
        name: "audio",
        status: if pass { ChannelStatus::Pass } else { ChannelStatus::Fail },
        checks: 1,
        detail: detail.clone(),
        first_tick: if pass { None } else { Some(0) },
        left: format!("{} bytes={} pcm={}", left.display(), lb.len(), lp.len()),
        right: format!("{} bytes={} pcm={}", right.display(), rb.len(), rp.len()),
    });
    Ok(rep)
}

// ---------------------------------------------------------------------------
// text / JSON rendering
// ---------------------------------------------------------------------------

pub fn render_report_text(r: &OracleReport) -> String {
    let mut s = String::new();
    s.push_str(&format!("E9 ORACLE {} vs {} ticks={} seed={} clock_origin={} clock_dt={}\n",
        r.left_host, r.right_host, r.ticks, r.seed, r.clock.origin_ms, r.clock.dt_ms));
    for c in &r.channels {
        s.push_str(&format!("  channel={} status={} checks={} detail={}\n", c.name, c.status.name(), c.checks, c.detail));
        if c.status == ChannelStatus::Fail {
            s.push_str(&format!("    left={}\n    right={}\n", c.left, c.right));
        }
    }
    let failed = r.failed_channels();
    s.push_str(&format!("E9 ORACLE RESULT {}\n", if failed.is_empty() { "PASS".to_string() } else { format!("FAIL channels={}", failed.join(",")) }));
    s
}

fn jstr(s: &str) -> String {
    let mut o = String::from("\"");
    for c in s.chars() {
        match c {
            '"' => o.push_str("\\\""),
            '\\' => o.push_str("\\\\"),
            '\n' => o.push_str("\\n"),
            '\r' => o.push_str("\\r"),
            '\t' => o.push_str("\\t"),
            c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
            c => o.push(c),
        }
    }
    o.push('"');
    o
}

pub fn render_report_json(r: &OracleReport) -> String {
    let mut s = String::from("{\n");
    s.push_str(&format!("  \"tool\": \"e9_oracle\",\n  \"leftHost\": {},\n  \"rightHost\": {},\n  \"ticks\": {},\n  \"seed\": {},\n  \"clock\": {{\"originMs\": {}, \"dtMs\": {}}},\n",
        jstr(&r.left_host), jstr(&r.right_host), r.ticks, r.seed, r.clock.origin_ms, r.clock.dt_ms));
    s.push_str("  \"channels\": {\n");
    for (i, c) in r.channels.iter().enumerate() {
        let comma = if i + 1 == r.channels.len() { "" } else { "," };
        s.push_str(&format!("    {}: {{\"status\": {}, \"checks\": {}, \"detail\": {}, \"firstTick\": {}, \"left\": {}, \"right\": {}}}{}\n",
            jstr(c.name), jstr(c.status.name()), c.checks, jstr(&c.detail),
            c.first_tick.map(|t| t.to_string()).unwrap_or_else(|| "null".into()),
            jstr(&c.left), jstr(&c.right), comma));
    }
    s.push_str("  },\n");
    let failed = r.failed_channels();
    s.push_str(&format!("  \"failedChannels\": [{}],\n", failed.iter().map(|x| jstr(x)).collect::<Vec<_>>().join(", ")));
    s.push_str(&format!("  \"pass\": {}\n}}\n", if failed.is_empty() { "true" } else { "false" }));
    s
}

/// Input channel metadata used by the E9b gate/report.  Lua/Star Catcher has
/// no input bindings; Turbo Rush discovery lives in the browser host script.
pub fn channel_metadata() -> BTreeMap<&'static str, &'static str> {
    let mut m = BTreeMap::new();
    m.insert("turbo.state", "canonical DOM/state hash (existing E5 oracle)");
    m.insert("turbo.visual", "existing E5 pixel predicates + block/bbox comparator");
    m.insert("turbo.ui_text", "existing DOM text fields (ordered)");
    m.insert("turbo.audio", "unavailable: game emits no audio");
    m.insert("star_catcher.state", "HUD-sampled canonical state hash");
    m.insert("star_catcher.visual", "unavailable: no framebuffer captured");
    m.insert("star_catcher.ui_text", "ordered normalized HUD tokens");
    m.insert("star_catcher.audio", "unavailable: game emits no audio");
    m.insert("audio_fixture.audio", "WAV bytes + max-abs/RMS over software PCM");
    m
}
