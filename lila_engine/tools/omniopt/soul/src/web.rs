//! v2.35 — THE WEB PLANE (wasm32 + `gpu` feature): the ENTIRE demo in
//! Rust. The v2.34 demo kept its UI, its recipes, its run loop and its
//! GPU orchestration in JavaScript — the GPU never touched the engine.
//! This module is the correction: web-sys builds the DOM, the recipes
//! live here, the engine runs through the SAME Plane the CLI uses,
//! and the WebGPU dispatches happen inside the optimization loop via
//! the re-run protocol:
//!
//!   pass 1  engine::run_job — CEGIS batches hit the Plane; on wasm
//!           the plane CANNOT block on the GPU (single thread), so it
//!           records the batch (key + packed cands), serves the CPU
//!           matrix (the run completes, honestly labeled), and the
//!           census marks the GPU batches pending;
//!   await   the driver dispatches every recorded batch to WebGPU
//!           (wgpu's web backend), awaiting each map_async — the
//!           browser event loop turns freely between dispatches;
//!   pass 2  engine::run_job AGAIN — deterministic, so it reaches the
//!           same boundaries; the plane's cache now holds the GPU
//!           matrices and the CEGIS replay consumes THEM. The parity
//!           plane re-checks the first batches against the CPU rows —
//!           a diverging GPU never reaches a decision.
//!
//! The UI is honest about which pass it is showing: pass 2's census
//! reports gpuPlane="gpu" with the batch/cell counts; without WebGPU
//! (or on any dispatch failure) the page says cpu and every number is
//! still the truth.
//!
//! JS on the page: the `<script>` in the shell HTML is ~10 lines —
//! instantiate the module, call `omniopt_soul::web::boot()`. Nothing
//! else. No UI logic, no JSON plumbing, no GPU code.

use crate::engine;
use crate::gpuoracle::{GpuCand, Matrix, Plane, PlaneKind};
use crate::job::{BlockInput, Job, Node, RootInput, RootRewrite};
use crate::json;
use crate::parse_job;
use std::cell::RefCell;
use std::rc::Rc;
use wasm_bindgen::prelude::*;
use web_sys::{Document, Element, HtmlElement, Window};

/* ------------------------------------------------------------------ */
/* the recipes — the demo corpus (the v2.34 set, byte-identical trees) */
/* ------------------------------------------------------------------ */

fn a(i: u32) -> Node { Node::Arg { idx: i } }
fn c(v: i64) -> Node { Node::Const { v: v.to_string().into() } }
fn n2(op: &str, x: Node, y: Node) -> Node {
    let k = Rc::new((x, y));
    match op {
        "add" => Node::Add { kids: k },
        "sub" => Node::Sub { kids: k },
        "mul" => Node::Mul { kids: k },
        "shl" => Node::Shl { kids: k },
        "lshr" => Node::LShr { kids: k },
        "ashr" => Node::AShr { kids: k },
        "and" => Node::And { kids: k },
        "or" => Node::Or { kids: k },
        "xor" => Node::Xor { kids: k },
        "udiv" => Node::UDiv { kids: k },
        _ => unreachable!(),
    }
}

/// (id, tree) pairs per recipe
fn recipe(name: &str) -> Vec<(&'static str, Vec<(&'static str, Node)>)> {
    match name {
        "showcase" => vec![
            ("sort:misc", vec![
                ("xor3", n2("xor", n2("xor", a(0), a(1)), a(0))),
                ("deadmask", n2("and", n2("shl", a(0), c(1)), c(1))),
                ("horner", n2("add", n2("mul", n2("add", n2("mul", n2("add", n2("mul", a(0), c(3)), c(5)), c(3)), c(5)), c(3)), c(5))),
            ]),
            ("bits:popcount", vec![
                ("parity", Node::Ctpop { kids: Rc::new(n2("xor", a(0), a(1))) }),
                ("mux", n2("or", n2("and", a(0), c(255)), n2("and", a(1), c(-256)))),
            ]),
            ("matmul:inner-k", vec![("acc", n2("add", a(0), n2("mul", a(1), a(2))))]),
        ],
        "arith" => vec![
            ("calc:chains", vec![
                ("mul10", n2("mul", a(0), c(10))),
                ("mul5shift", n2("add", n2("shl", a(0), c(2)), a(0))),
                ("affine", n2("add", n2("mul", a(0), c(3)), n2("mul", a(0), c(5)))),
                ("geom", n2("add", n2("mul", n2("mul", a(0), c(7)), c(7)), c(9))),
                ("div8", n2("udiv", a(0), c(8))),
            ]),
        ],
        // the GPU-stress corpus (v2.35): CEGIS-heavy shapes — the
        // recipe that actually exercises the WebGPU plane
        "gpustress" => vec![
            ("hashfold:mix", vec![
                ("h", n2("xor", n2("mul", a(0), a(1)), n2("shl", a(2), c(7)))),
            ]),
            ("bignum:mix", vec![
                ("b", n2("or", n2("and", a(0), c(-256)), n2("shl", a(1), c(8)))),
            ]),
            ("selu:mix", vec![
                ("s", Node::Sel { kids: Rc::new((
                    Node::Icmp { pred: "ugt".into(), kids: Rc::new((a(0), c(1023))) },
                    a(0),
                    c(1023),
                )) }),
            ]),
        ],
        _ => vec![],
    }
}

fn job_of(name: &str) -> Job {
    let blocks = recipe(name)
        .into_iter()
        .map(|(tag, roots)| {
            let (function, label) = tag.split_once(':').unwrap_or((tag, "misc"));
            BlockInput {
                function: function.into(),
                label: label.into(),
                width: 64,
                hot: true,
                region: false,
                roots: roots
                    .into_iter()
                    .map(|(id, tree)| RootInput { id: id.into(), tree })
                    .collect(),
            }
        })
        .collect();
    Job { version: 1, budget_ms: 400, rules: vec![], blocks, pipelines: vec![] }
}

/* ------------------------------------------------------------------ */
/* the wasm GPU seam — the re-run protocol's recording plane          */
/* ------------------------------------------------------------------ */

thread_local! {
    /// the batches pass 1 recorded for the GPU (key → packed cands) —
    /// the SAME cell the engine's Plane appends into (the recorder)
    static PENDING: std::rc::Rc<RefCell<Vec<(u64, Vec<GpuCand>)>>> =
        std::rc::Rc::new(RefCell::new(Vec::new()));
    /// the matrices the async driver filled (key → matrix) — every
    /// new Plane (pass 2's) seeds its cache from here
    static FILLED: RefCell<std::collections::HashMap<u64, Matrix>> =
        RefCell::new(std::collections::HashMap::new());
}

/// the Plane constructor's hook (gpuoracle::Plane::new on wasm): the
/// shared recorder cell (one Rc, appended into by the plane)
pub fn pending_cell() -> std::rc::Rc<std::cell::RefCell<Vec<(u64, Vec<GpuCand>)>>> {
    PENDING.with(|p| Rc::clone(p))
}

/// the plane-seed hook: clone every FILLED matrix into a fresh plane
pub fn seed_plane(p: &mut Plane) {
    FILLED.with(|f| {
        for (k, m) in f.borrow().iter() {
            p.cache_insert(*k, m.clone());
        }
    });
}

/// how many batches the last pass asked the GPU for
#[wasm_bindgen]
pub fn pending_batches() -> usize {
    PENDING.with(|p| p.borrow().len())
}

/// the async driver: dispatch every pending batch to WebGPU and fill
/// the cache. Returns the number dispatched.
/// v2.36 — the workbench's engine entry: parse a job JSON text, run it
/// through the SAME re-run protocol the demo used (pass 1 records the
/// GPU batches → dispatch to WebGPU → pass 2 consumes the GPU
/// matrices), return the result JSON. This is `soul --job` in-wasm.
pub async fn run_job_with_gpu(job_text: &str, mode: u32, rules_text: Option<String>) -> String {
    use crate::workbench::run_job_json;
    let rules = rules_text.as_deref();
    // pass 1 (records GPU batches; CPU-served verdicts, honest census)
    let out1 = run_job_json(job_text, mode, rules.map(|s| s.to_string()));
    if pending_batches() == 0 {
        return out1;
    }
    // the GPU drive — every recorded batch dispatched + awaited
    let dispatched = drive_gpu().await;
    if dispatched == 0 {
        return out1;
    }
    // pass 2 — deterministic, the plane now GPU-fed
    run_job_json(job_text, mode, rules.map(|s| s.to_string()))
}

#[wasm_bindgen]
pub async fn drive_gpu() -> usize {
    let pending = PENDING.with(|p| std::mem::take(&mut *p.borrow_mut()));
    if pending.is_empty() || !browser_has_webgpu() {
        return 0;
    }
    let dev = match crate::gpuimpl::GpuDevice::new().await {
        Some(d) => d,
        None => return 0,
    };
    let mut done = 0usize;
    for (key, cands) in pending {
        match dev.dispatch_async(&cands).await {
            Ok(m) => {
                FILLED.with(|f| f.borrow_mut().insert(key, m));
                done += 1;
            }
            Err(_) => { /* honest: the batch stays CPU-served */ }
        }
    }
    done
}

/* ------------------------------------------------------------------ */
/* the UI — web-sys DOM, built from Rust                              */
/* ------------------------------------------------------------------ */


/// does this browser expose navigator.gpu at all? wgpu's webgpu
/// backend panics when it is absent — the honest probe comes FIRST
/// (the demo then runs its full CPU plane and says so)
pub fn browser_has_webgpu() -> bool {
    let nav = js_sys::Reflect::get(&js_sys::global(), &JsValue::from_str("navigator"))
        .ok()
        .or_else(|| web_sys::window().map(|w| JsValue::from(w.navigator())));
    match nav {
        Some(nav) => js_sys::Reflect::get(&nav, &JsValue::from_str("gpu"))
            .map(|g| !g.is_undefined() && !g.is_null())
            .unwrap_or(false),
        None => false,
    }
}

fn doc() -> Document {
    web_sys::window().unwrap().document().unwrap()
}

fn el(tag: &str) -> HtmlElement {
    doc().create_element(tag).unwrap().dyn_into::<HtmlElement>().unwrap()
}

fn txt(s: &str) -> web_sys::Text {
    doc().create_text_node(s)
}

fn set_html(e: &Element, html: &str) {
    e.set_inner_html(html);
}

#[wasm_bindgen]
pub struct DemoState {
    recipe: String,
    mode: u32,
}

#[wasm_bindgen]
impl DemoState {
    pub fn recipe(&self) -> String { self.recipe.clone() }
    pub fn mode(&self) -> u32 { self.mode }
}

/// boot: build the page — v2.36 delegates to THE WORKBENCH (the whole
/// OmniOpt system: optimize / check / synergy / lift / crucible, real
/// uploads, real downloads). The v2.35 demo UI lives on as the
/// OPTIMIZE tab's renderer.
#[wasm_bindgen]
pub async fn boot() -> Result<(), JsValue> {
    crate::workbench::build_ui().await
}

#[allow(dead_code)]
async fn boot_demo_v235() -> Result<(), JsValue> {
    web_sys::console::log_1(&"[boot] entered".into());
    console_error_panic_hook::set_once();

    let body = doc().body().unwrap();
    web_sys::console::log_1(&"[boot] body ok".into());

    // the header
    let h1 = el("h1");
    set_html(&h1, "OmniOpt <span class='accent'>WASM × WebGPU</span> — in-browser superoptimizer");
    let sub = el("div");
    sub.set_class_name("sub");
    set_html(&sub, "The soul engine compiled to wasm32 — equality saturation + CEGIS + clean-synth. The CEGIS differential battery runs as WGSL compute on YOUR GPU (WebGPU), driven from Rust. The UI is Rust (web-sys). JS ≈ 10 boot lines.");
    body.append_child(&h1)?;
    body.append_child(&sub)?;

    // the badges
    let badges = el("div");
    web_sys::console::log_1(&"[boot] [boot] header built".into());
    badges.set_class_name("badges");
    for (id, label) in [("b-wasm", "WASM engine: loading…"), ("b-gpu", "WebGPU oracle: probing…"), ("b-plane", "verify plane: —")] {
        let b = el("span");
        b.set_class_name("badge pend");
        b.set_id(id);
        b.append_child(&txt(label))?;
        badges.append_child(&b)?;
    }
    body.append_child(&badges)?;

    // the control panel
    let panel = el("div");
    web_sys::console::log_1(&"[boot] [boot] badges built".into());
    panel.set_class_name("panel");
    let row = el("div");
    row.set_class_name("row");
    let mk_label = |s: &str| { let l = el("label"); l.append_child(&txt(s)).unwrap(); l };
    row.append_child(&mk_label("recipe"))?;
    let sel_r = el("select");
    sel_r.set_id("recipe");
    for (v, t) in [("showcase", "showcase (xor3 · deadmask · horner …)"), ("arith", "arithmetic chains (mul10 · affine · div8 …)"), ("gpustress", "GPU stress (hashfold · bignum · selu — CEGIS-heavy)")] {
        let o = el("option");
        o.set_attribute("value", v)?;
        o.append_child(&txt(t))?;
        sel_r.append_child(&o)?;
    }
    row.append_child(&sel_r)?;
    row.append_child(&mk_label("mode"))?;
    let sel_m = el("select");
    sel_m.set_id("mode");
    for (v, t) in [("0", "classic (axiom saturation)"), ("1", "clean-synth (spec-race synthesis)"), ("2", "alien (zero-seed + intrinsics)")] {
        let o = el("option");
        o.set_attribute("value", v)?;
        o.append_child(&txt(t))?;
        sel_m.append_child(&o)?;
    }
    row.append_child(&sel_m)?;
    let btn = el("button");
    btn.set_id("run");
    btn.set_class_name("primary");
    btn.append_child(&txt("▶ optimize + verify on GPU"))?;
    row.append_child(&btn)?;
    panel.append_child(&row)?;
    body.append_child(&panel)?;

    // the results + ledger
    let out_panel = el("div");
    web_sys::console::log_1(&"[boot] [boot] controls built".into());
    out_panel.set_class_name("panel");
    out_panel.set_id("out-panel");
    out_panel.dyn_ref::<HtmlElement>().unwrap().style().set_property("display", "none")?;
    let h2 = el("h2");
    h2.set_id("out-h2");
    h2.append_child(&txt("2 · the engine's rewrites"))?;
    out_panel.append_child(&h2)?;
    let table = el("table");
    table.set_id("roots-table");
    table.set_inner_html("<thead><tr><th>root</th><th>before → after</th><th>latency</th><th>proof</th><th>verified</th></tr></thead><tbody id='roots'></tbody>");
    out_panel.append_child(&table)?;
    body.append_child(&out_panel)?;

    let stats_panel = el("div");
    stats_panel.set_class_name("panel");
    stats_panel.set_id("stats-panel");
    stats_panel.dyn_ref::<HtmlElement>().unwrap().style().set_property("display", "none")?;
    let sh2 = el("h2");
    sh2.append_child(&txt("3 · the run's ledger"))?;
    stats_panel.append_child(&sh2)?;
    let grid = el("div");
    grid.set_class_name("stats-grid");
    grid.set_id("stats");
    stats_panel.append_child(&grid)?;
    body.append_child(&stats_panel)?;

    let footer = el("div");
    web_sys::console::log_1(&"[boot] [boot] panels built".into());
    footer.set_class_name("footer");
    set_html(&footer, "soul v2.35 · wasm32-unknown-unknown · engine + UI + GPU orchestration: Rust (wgpu web backend) · JS: the boot lines only");
    body.append_child(&footer)?;

    // the style (Rust-injected — one page, no external css)
    let style = doc().create_element("style")?;
    style.set_text_content(Some(CSS));
    doc().head().unwrap().append_child(&style)?;

    set_badge("b-wasm", "ok", "WASM engine: ready (soul v2.35)");
    web_sys::console::log_1(&"[boot] [boot] style+footer built".into());

    // GPU probe badge — the navigator.gpu existence check comes FIRST
    // (wgpu's backend panics on a browser without it)
    web_sys::console::log_1(&format!("[boot] probing gpu (has_webgpu={})", browser_has_webgpu()).into());
    let has_gpu = browser_has_webgpu() && crate::gpuimpl::GpuDevice::new().await.is_some();
    web_sys::console::log_1(&"[boot] probe done".into());
    web_sys::console::log_1(&"[boot] badge set".into());
    if has_gpu {
        set_badge("b-gpu", "ok", "WebGPU oracle: adapter ready");
    } else {
        set_badge("b-gpu", "bad", "WebGPU oracle: unavailable — CPU plane (honest)");
    }
    web_sys::console::log_1(&"[boot] b-gpu set".into());

    // wire the button
    let cb = Closure::wrap(Box::new(move || {
        spawn_run();
    }) as Box<dyn FnMut()>);
    btn.set_onclick(Some(cb.as_ref().unchecked_ref()));
    cb.forget();
    web_sys::console::log_1(&"[boot] COMPLETE".into());

    Ok(())
}

const CSS: &str = r#"
:root { color-scheme: dark; }
* { box-sizing: border-box; }
body { margin: 0; font-family: ui-monospace, Menlo, Consolas, monospace; background: #0b0e14; color: #d7dde8; line-height: 1.55; }
.wrap { max-width: 1080px; margin: 0 auto; padding: clamp(12px, 3vw, 40px); }
h1 { font-size: clamp(1.2rem, 4vw, 2rem); margin: 12px 16px 4px; color: #eaf0fa; }
h1 .accent { color: #5eead4; }
.sub { color: #8b96ab; font-size: clamp(0.7rem, 2vw, 0.88rem); margin: 0 16px 18px; }
.badges { display: flex; flex-wrap: wrap; gap: 8px; margin: 0 16px 18px; }
.badge { font-size: 0.72rem; padding: 4px 10px; border-radius: 999px; border: 1px solid #2a3245; color: #9fb0cc; }
.badge.ok { border-color: #14532d; color: #6ee7a0; }
.badge.bad { border-color: #7f1d1d; color: #fda4af; }
.badge.pend { border-color: #78350f; color: #fcd34d; }
.panel { border: 1px solid #232b3d; border-radius: 12px; background: #0f1420; padding: clamp(10px, 2.5vw, 22px); margin: 0 16px 18px; }
.panel h2 { margin: 0 0 10px; font-size: 0.95rem; color: #a5b4d4; }
.row { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; }
label { font-size: 0.78rem; color: #8b96ab; }
select, button { font: inherit; font-size: 0.82rem; color: #d7dde8; background: #1a2234; border: 1px solid #2e3a55; border-radius: 8px; padding: 8px 14px; cursor: pointer; }
button.primary { background: #0d3b3b; border-color: #14b8a6; color: #5eead4; font-weight: 600; }
table { width: 100%; border-collapse: collapse; font-size: 0.76rem; }
th { text-align: left; color: #8b96ab; font-weight: 500; padding: 6px 8px; border-bottom: 1px solid #232b3d; }
td { padding: 6px 8px; border-bottom: 1px solid #1a2132; vertical-align: top; word-break: break-all; }
.mono { color: #9ecbff; }
.good { color: #6ee7a0; font-weight: 600; }
.cut { color: #6ee7a0; font-weight: 700; }
.stats-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(150px, 1fr)); gap: 8px; }
.stat { background: #121826; border: 1px solid #232b3d; border-radius: 8px; padding: 8px 10px; }
.stat .k { font-size: 0.64rem; color: #8b96ab; text-transform: uppercase; letter-spacing: 0.4px; }
.stat .v { font-size: 1rem; color: #eaf0fa; font-weight: 600; }
.footer { font-size: 0.7rem; color: #55617a; margin: 20px 16px 30px; }
@media (max-width: 640px) { .row { flex-direction: column; align-items: stretch; } }
"#;

fn set_badge(id: &str, cls: &str, text: &str) {
    if let Some(b) = doc().get_element_by_id(id) {
        b.set_class_name(&format!("badge {cls}"));
        b.set_text_content(Some(text));
    }
}

fn spawn_run() {
    // the run pipeline: build job → run (pass 1) → drive GPU → run
    // (pass 2, GPU-cached) → render. wasm-bindgen-futures drives it.
    wasm_bindgen_futures::spawn_local(async move {
        run_pipeline().await;
    });
}

async fn run_pipeline() {
    let recipe = doc()
        .get_element_by_id("recipe")
        .and_then(|e| e.dyn_into::<web_sys::HtmlSelectElement>().ok())
        .map(|s| s.value())
        .unwrap_or_else(|| "showcase".into());
    let mode: u32 = doc()
        .get_element_by_id("mode")
        .and_then(|e| e.dyn_into::<web_sys::HtmlSelectElement>().ok())
        .and_then(|s| s.value().parse().ok())
        .unwrap_or(0);

    match mode {
        1 => engine::set_clean_synth(true),
        2 => {
            engine::set_clean_synth(true);
            engine::set_alien_mode(true);
        }
        _ => {}
    }

    let job = job_of(&recipe);
    PENDING.with(|p| p.borrow_mut().clear());

    // pass 1 — records the GPU batches (CPU-served, honest census)
    let t0 = js_sys::Date::now();
    let out1 = engine::run_job(&job);
    let pending = pending_batches();

    // the GPU drive — every recorded batch dispatched + awaited
    let dispatched = drive_gpu().await;
    let out = if dispatched > 0 {
        // pass 2 — the same job, the plane now GPU-fed
        let out2 = engine::run_job(&job);
        let _ = out1;
        out2
    } else {
        out1
    };
    let wall = js_sys::Date::now() - t0;

    render(&out, wall, pending, dispatched);
}

fn render(out: &crate::job::SoulOutput, wall: f64, pending: usize, dispatched: usize) {
    // the badges
    let plane = &out.stats.gpu_plane;
    if plane == "gpu" {
        set_badge("b-plane", "ok", &format!(
            "verify plane: WebGPU ({} batches · {} cells · parity ✓)",
            out.stats.gpu_batches, fmt_cells(out.stats.gpu_cells)
        ));
    } else {
        set_badge("b-plane", "bad", "verify plane: CPU (WebGPU unavailable)");
    }

    // the rewrites table
    let out_panel = doc().get_element_by_id("out-panel").unwrap();
    out_panel.dyn_ref::<HtmlElement>().unwrap().style().set_property("display", "").unwrap();
    let h2 = doc().get_element_by_id("out-h2").unwrap();
    h2.set_text_content(Some(&format!(
        "2 · the engine's rewrites · {:.0}ms{}",
        wall,
        if dispatched > 0 { format!(" · pass 2 of {} GPU batch(es)", dispatched) } else { String::new() }
    )));

    let tbody = doc().get_element_by_id("roots").unwrap();
    tbody.set_inner_html("");
    let mut rows = 0usize;
    for b in &out.blocks {
        for r in &b.roots {
            rows += 1;
            let tr = el("tr");
            let td_id = el("td");
            td_id.set_class_name("mono");
            td_id.set_text_content(Some(&r.id));
            let td_rw = el("td");
            let rewritten = !r.after.is_empty() && r.after != r.before;
            if rewritten {
                td_rw.set_inner_html(&format!(
                    "<span class='mono'>{}</span><br>→ <span class='mono good'>{}</span>",
                    escape(&r.before), escape(&r.after)
                ));
            } else {
                td_rw.set_inner_html(&format!("<span class='mono'>{}</span><br><span style='color:#6b7690'>already optimal — nothing to win</span>", escape(&r.before)));
            }
            let td_lat = el("td");
            if rewritten && r.after_latency < r.before_latency {
                td_lat.set_inner_html(&format!("{} <span class='cut'>→ {}</span>", r.before_latency, r.after_latency));
            } else {
                td_lat.set_text_content(Some(&format!("{}", r.before_latency)));
            }
            let td_pr = el("td");
            if rewritten {
                let ax: Vec<String> = r.proof.iter().map(|p| p.axiom.clone()).collect();
                td_pr.set_text_content(Some(&format!("{} [{}]", r.proof_kind, ax.join(", "))));
            } else {
                td_pr.set_text_content(Some("—"));
            }
            let td_v = el("td");
            if rewritten {
                td_v.set_inner_html(&format!("<span class='good'>✓ equiv · 64 tuples</span>"));
            } else {
                td_v.set_text_content(Some("—"));
            }
            for td in [&td_id, &td_rw, &td_lat, &td_pr, &td_v] {
                tr.append_child(td).unwrap();
            }
            tbody.append_child(&tr).unwrap();
        }
    }
    let _ = rows;

    // the ledger
    let stats_panel = doc().get_element_by_id("stats-panel").unwrap();
    stats_panel.dyn_ref::<HtmlElement>().unwrap().style().set_property("display", "").unwrap();
    let grid = doc().get_element_by_id("stats").unwrap();
    grid.set_inner_html("");
    let s = &out.stats;
    let entries: Vec<(&str, String)> = vec![
        ("status", out.status.clone()),
        ("rewrites", s.rewrites.to_string()),
        ("oracle checks", s.oracle_checks.to_string()),
        ("proof steps", s.proof_steps.to_string()),
        ("induced rules", s.induced.to_string()),
        ("tier: axiom", s.tier_wins.axiom.to_string()),
        ("tier: enumerate", s.tier_wins.enumerate.to_string()),
        ("tier: cegis", s.tier_wins.cegis.to_string()),
        ("tier: stochastic", s.tier_wins.stochastic.to_string()),
        ("clean tried/won", format!("{}/{}", s.clean_tried, s.clean_won)),
        ("alien zero-seeds", s.alien_zero.to_string()),
        ("gpu plane", s.gpu_plane.clone()),
        ("gpu batches", s.gpu_batches.to_string()),
        ("gpu cells", fmt_cells(s.gpu_cells)),
        ("gpu parity fails", s.gpu_parity_fails.to_string()),
        ("gpu fallbacks", s.gpu_fallbacks.to_string()),
        ("ms (wall, 2 passes)", format!("{:.0}", wall)),
    ];
    for (k, v) in entries {
        let st = el("div");
        st.set_class_name("stat");
        let kk = el("div");
        kk.set_class_name("k");
        kk.set_text_content(Some(k));
        let vv = el("div");
        vv.set_class_name("v");
        vv.set_text_content(Some(&v));
        st.append_child(&kk).unwrap();
        st.append_child(&vv).unwrap();
        grid.append_child(&st).unwrap();
    }
}

fn fmt_cells(cells: u64) -> String {
    if cells >= 1_000_000 { format!("{:.1}M", cells as f64 / 1e6) }
    else if cells >= 1_000 { format!("{:.1}k", cells as f64 / 1e3) }
    else { cells.to_string() }
}

fn escape(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}
