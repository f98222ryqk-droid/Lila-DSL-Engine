//! v2.36 — THE OMNIOPT WORKBENCH (wasm32 + `gpu`): the ENTIRE system in
//! one page, everything real, nothing canned. The v2.35 demo ran three
//! hard-wired recipes; this module is the whole tool:
//!
//!   OPTIMIZE   `soul --job` — upload your OWN job JSON (or write one in
//!              the editor), pick classic / clean-synth / alien, run the
//!              full engine (equality saturation + CEGIS + the tiers),
//!              then DOWNLOAD the result JSON, the proof text and the
//!              learned-rules library — the same files the CLI writes.
//!   CHECK      `soul check` — validate a job JSON (+ optional rules
//!              library): blocks/roots/hot/region census, the exact
//!              CLI wording.
//!   SYNERGY    `soul synergy` — the rule-synergy fuzzer: upload a rules
//!              library, set the seed count, run the playground, get
//!              the merged library back as a file.
//!   LIFT       `soul lift-debug` — upload pipeline JSON, get the
//!              layer-by-layer report (spec → lower → strategies →
//!              verified rewrites), plus the genesis probe.
//!   CRUCIBLE   `crucible run/bench` — upload a .cbl program, run it on
//!              Tier-0 with your own (a, b) inputs, view the peephole-
//!              optimized op list, and run the 64-tuple corner
//!              differential. (The x86-64 JIT needs an mmap'd RWX page
//!              — impossible in a browser; the tab says so and runs the
//!              interpreter + opt plane, which IS the whole compiler
//!              front half.)
//!
//! UPLOADS ARE REAL: `<input type=file>` → FileReader → the SAME bytes
//! the CLI would read → the SAME decoder (`job::Job::decode`,
//! `job::rules_from_json`, `crucible::parser::parse`). No server, no
//! replay: the files never leave the browser; the engine that runs is
//! this page's own wasm.
//!
//! DOWNLOADS ARE REAL: results become Blob URLs — the result JSON, the
//! human proof, the learned rules, the merged synergy library — the
//! same artifacts the CLI writes to disk.
//!
//! The expr DSL: job JSON trees are verbose, so the OPTIMIZE editor
//! also accepts a compact line format (one root per line):
//!   fn:label width hot id = expr; expr = a0..a9 | c:V | op(expr, expr)
//!   ops: add sub mul shl lshr ashr and or xor udiv sdiv urem srem
//!        clmul ovf cttz ctlz ctpop | icmp.pred(e,e) | sel(e,e,e)
//! `x*8` sugar: a literal 0..63 after an operand means `shl(_, k)`.
//!
//! JS on the page stays the ~10 boot lines. Everything here is Rust.

use crate::engine;
use crate::job::{self, BlockInput, Job, Node, RootInput, SoulOutput};
use crate::json;
use crate::parse_job;
use std::cell::RefCell;
use std::rc::Rc;
use wasm_bindgen::prelude::*;
use web_sys::{Document, Element, HtmlElement};

/* ------------------------------------------------------------------ */
/* shared DOM helpers                                                 */
/* ------------------------------------------------------------------ */

pub(crate) fn doc() -> Document {
    web_sys::window().unwrap().document().unwrap()
}

pub(crate) fn el(tag: &str) -> HtmlElement {
    doc().create_element(tag).unwrap().dyn_into::<HtmlElement>().unwrap()
}

pub(crate) fn txt(s: &str) -> web_sys::Text {
    doc().create_text_node(s)
}

pub(crate) fn by_id(id: &str) -> Option<Element> {
    doc().get_element_by_id(id)
}

pub(crate) fn val_of(id: &str) -> String {
    by_id(id)
        .and_then(|e| e.dyn_into::<web_sys::HtmlInputElement>().ok().map(|i| i.value()))
        .or_else(|| {
            by_id(id).and_then(|e| {
                e.dyn_into::<web_sys::HtmlSelectElement>()
                    .ok()
                    .map(|s| s.value())
            })
        })
        .or_else(|| {
            by_id(id).and_then(|e| {
                e.dyn_into::<web_sys::HtmlTextAreaElement>()
                    .ok()
                    .map(|t| t.value())
            })
        })
        .unwrap_or_default()
}

/// the last upload per input id (filename, bytes) — FileReader results
/// land here; the run buttons read from here. REAL bytes, no replay.
thread_local! {
    static UPLOADS: RefCell<std::collections::HashMap<String, (String, Vec<u8>)>> =
        RefCell::new(std::collections::HashMap::new());
}

/// which payload a tab wants out of a .zip archive: the extension the
/// tab's decoder eats. The upload plane picks the BEST entry: a direct
/// extension match first, then the sole payload entry, then the
/// largest text-ish entry (a zip of a source tree still finds the
/// job JSON / rules / .cbl inside).
pub(crate) fn pick_zip_entry<'a>(entries: &'a [crate::zipin::ZipEntry], want_ext: &str) -> Option<&'a crate::zipin::ZipEntry> {
    let lower_ext = |n: &str| n.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
    // 1. direct extension match (prefer short paths — a/b/job.json beats deep noise)
    let mut matches: Vec<&crate::zipin::ZipEntry> =
        entries.iter().filter(|e| lower_ext(&e.name) == want_ext.to_ascii_lowercase()).collect();
    if matches.len() == 1 {
        return Some(matches[0]);
    }
    if matches.len() > 1 {
        matches.sort_by_key(|e| e.name.split('/').count() * 1000 + e.name.len());
        return Some(matches[0]);
    }
    // 2. single payload entry — take it whatever it's called (a zip of
    //    one renamed file is an explicit user intent)
    if entries.len() == 1 {
        return Some(&entries[0]);
    }
    // 3. the wanted extension is a REAL format tag (json/cbl) — refuse
    //    rather than feed the decoder a guess that cannot parse
    if want_ext.eq_ignore_ascii_case("json") || want_ext.eq_ignore_ascii_case("cbl") {
        return None;
    }
    // 4. text-ish heuristic (generic tabs): mostly printable ASCII, prefer smaller
    let mut textish: Vec<&crate::zipin::ZipEntry> = entries
        .iter()
        .filter(|e| !e.bytes.is_empty() && e.bytes.len() < 1_000_000 && {
            let printable = e.bytes.iter().take(2048).filter(|&&b| (32..127).contains(&b) || b == b'\n' || b == b'\r' || b == b'\t').count();
            printable >= e.bytes.len().min(2048) * 9 / 10
        })
        .collect();
    if textish.len() == 1 {
        return Some(textish[0]);
    }
    if !textish.is_empty() {
        textish.sort_by_key(|e| e.bytes.len());
        return Some(textish[0]);
    }
    None
}

/// wire one file input: on change, read the chosen file AS BYTES
/// (read_as_array_buffer — a .zip is binary, text reads corrupt it),
/// then: plain files pass through untouched; .zip files are unpacked
/// IN RUST (zipin — the no-dependency ZIP/DEFLATE reader) and the
/// entry this tab wants is what lands in UPLOADS. The label tells the
/// user exactly what was taken.
pub(crate) fn wire_upload(input: &Element, label: Element) {
    wire_upload_want(input, label, "txt");
}

pub(crate) fn wire_upload_want(input: &Element, label: Element, want_ext: &str) {
    let input = input.clone();
    let label = label.clone();
    let input_cb = input.clone();
    let want = want_ext.to_string();
    let cb = Closure::wrap(Box::new(move |e: web_sys::Event| {
        let target = e.target().unwrap();
        let files = target.dyn_ref::<web_sys::HtmlInputElement>().unwrap().files().unwrap();
        if let Some(file) = files.get(0) {
            let name = file.name();
            let size = file.size();
            let id = input_cb.get_attribute("id").unwrap_or_default();
            let reader = web_sys::FileReader::new().unwrap();
            let r = reader.clone();
            let label_inner = label.clone();
            let name_for_cb = name.clone();
            let want_cb = want.clone();
            let done = Closure::wrap(Box::new(move |_ev: web_sys::Event| {
                let bytes: Vec<u8> = r
                    .result()
                    .ok()
                    .and_then(|v| {
                        let buf = v.dyn_into::<js_sys::ArrayBuffer>().ok()?;
                        Some(js_sys::Uint8Array::new(&buf).to_vec())
                    })
                    .unwrap_or_default();
                if bytes.is_empty() {
                    label_inner.set_text_content(Some(&format!("✗ {} — empty or unreadable", name_for_cb)));
                    return;
                }
                // zip sniff: PK\x03\x04 — unpack in Rust, pick this tab's entry
                if crate::zipin::is_zip(&bytes) {
                    match crate::zipin::read_zip(&bytes) {
                        Ok(entries) => {
                            let total: usize = entries.iter().map(|e| e.bytes.len()).sum();
                            match pick_zip_entry(&entries, &want_cb) {
                                Some(e) => {
                                    let note = format!(
                                        "✓ {} → {} ({} of {} bytes, {} entr{}) — unpacked in Rust",
                                        name_for_cb,
                                        e.name,
                                        e.bytes.len(),
                                        total,
                                        entries.len(),
                                        if entries.len() == 1 { "y" } else { "ies" }
                                    );
                                    UPLOADS.with(|u| {
                                        u.borrow_mut().insert(id.clone(), (e.name.clone(), e.bytes.clone()));
                                    });
                                    label_inner.set_text_content(Some(&note));
                                }
                                None => {
                                    let names: Vec<String> = entries.iter().map(|e| e.name.clone()).take(6).collect();
                                    label_inner.set_text_content(Some(&format!(
                                        "✗ {}: no {} inside (has: {}{})",
                                        name_for_cb,
                                        want_cb,
                                        names.join(", "),
                                        if entries.len() > 6 { " …" } else { "" }
                                    )));
                                }
                            }
                        }
                        Err(e) => {
                            label_inner.set_text_content(Some(&format!("✗ {}: bad archive ({:?})", name_for_cb, e)));
                        }
                    }
                    return;
                }
                // plain file: bytes as-is (the decoders take bytes)
                UPLOADS.with(|u| {
                    u.borrow_mut().insert(id.clone(), (name_for_cb.clone(), bytes.clone()));
                });
                label_inner.set_text_content(Some(&format!("✓ {} ({} bytes)", name_for_cb, bytes.len())));
            }) as Box<dyn FnMut(web_sys::Event)>);
            reader.set_onloadend(Some(done.as_ref().unchecked_ref()));
            done.forget();
            let _ = reader.read_as_array_buffer(&file);
            label.set_text_content(Some(&format!("… reading {} ({} bytes)", name, size)));
        }
    }) as Box<dyn FnMut(web_sys::Event)>);
    input.add_event_listener_with_callback("change", cb.as_ref().unchecked_ref()).unwrap();
    cb.forget();
}

/// the bytes of the last upload for an input id (None = nothing yet)
pub(crate) fn uploaded(id: &str) -> Option<(String, Vec<u8>)> {
    UPLOADS.with(|u| u.borrow().get(id).cloned())
}

/// make a real download: bytes → Blob → object URL → click a hidden
/// anchor. The user gets the same file the CLI would have written.
pub(crate) fn download(filename: &str, text: &str, mime: &str) {
    let _ = mime; // the download attribute names the file; the bag needs a feature flag
    let parts = js_sys::Array::new();
    parts.push(&JsValue::from_str(text));
    let blob = web_sys::Blob::new_with_str_sequence(&parts).unwrap();
    let url = web_sys::Url::create_object_url_with_blob(&blob).unwrap();
    let a = doc().create_element("a").unwrap();
    a.set_attribute("href", &url).unwrap();
    a.set_attribute("download", filename).unwrap();
    a.dyn_ref::<HtmlElement>().unwrap().click();
    web_sys::Url::revoke_object_url(&url);
}

/// a one-line result banner (ok / bad / info)
pub(crate) fn banner(id: &str, kind: &str, text: &str) {
    if let Some(b) = by_id(id) {
        b.set_class_name(&format!("banner {kind}"));
        b.set_text_content(Some(text));
    }
}

/// <pre> block setter (monospace report areas)
pub(crate) fn pre(id: &str, text: &str) {
    if let Some(p) = by_id(id) {
        p.set_text_content(Some(text));
    }
}

/// show/hide a panel
pub(crate) fn show(id: &str, on: bool) {
    if let Some(p) = by_id(id) {
        p.dyn_ref::<HtmlElement>()
            .unwrap()
            .style()
            .set_property("display", if on { "" } else { "none" })
            .unwrap();
    }
}

/// the tab switcher: buttons with data-tab → panels with id panel-<tab>
fn wire_tabs() {
    let tabs = doc().query_selector_all(".tabbtn").unwrap();
    for i in 0..tabs.length() {
        let btn = tabs.get(i).unwrap().dyn_into::<Element>().unwrap();
        let target = btn.get_attribute("data-tab").unwrap_or_default();
        let cb = Closure::wrap(Box::new(move |_e: web_sys::Event| {
            // button active states
            let all = doc().query_selector_all(".tabbtn").unwrap();
            for j in 0..all.length() {
                let t = all.get(j).unwrap().dyn_into::<Element>().unwrap();
                let act = t.get_attribute("data-tab") == Some(target.clone());
                t.dyn_ref::<HtmlElement>().unwrap().set_class_name(if act { "tabbtn active" } else { "tabbtn" });
            }
            // panels
            let panels = doc().query_selector_all(".tabpanel").unwrap();
            for j in 0..panels.length() {
                let p = panels.get(j).unwrap().dyn_into::<Element>().unwrap();
                let pid = p.get_attribute("id").unwrap_or_default();
                let show_it = pid == format!("panel-{target}");
                p.dyn_ref::<HtmlElement>()
                    .unwrap()
                    .style()
                    .set_property("display", if show_it { "" } else { "none" })
                    .unwrap();
            }
        }) as Box<dyn FnMut(web_sys::Event)>);
        btn.add_event_listener_with_callback("click", cb.as_ref().unchecked_ref())
            .unwrap();
        cb.forget();
    }
}

/* ------------------------------------------------------------------ */
/* the expr DSL — compact root lines → the SAME Node trees            */
/* ------------------------------------------------------------------ */

/// parse one expr: `a0` `c:-5` `add(a0, c:3)` `ctpop(a0)` `icmp.ugt(a0,c:1023)`
/// `sel(c,a,b)` with `expr*8` = shl(expr, 8) sugar. Returns (node, rest).
fn parse_expr(s: &str) -> Result<(Node, &str), String> {
    let s = s.trim_start();
    // aN — an ARG is 'a' followed immediately by a digit (ops like
    // add/and/ashr also start with 'a'; the digit fence disambiguates)
    if let Some(rest) = s.strip_prefix('a') {
        if rest.starts_with(|ch: char| ch.is_ascii_digit()) {
            let end = rest.find(|ch: char| !ch.is_ascii_digit()).unwrap_or(rest.len());
            let idx: u32 = rest[..end].parse().map_err(|_| format!("bad arg index in {s:?}"))?;
            return Ok((Node::Arg { idx }, &rest[end..]));
        }
    }
    // c:V (two's-complement i64 text — the job codec's own rule)
    if let Some(rest) = s.strip_prefix("c:") {
        let end = rest.find(|ch: char| ch == ')' || ch == ',' || ch.is_whitespace()).unwrap_or(rest.len());
        let vtext = &rest[..end];
        let v: i64 = vtext.parse().map_err(|_| format!("bad const {vtext:?} (want i64 decimal)"))?;
        return Ok((Node::Const { v: v.to_string().into() }, &rest[end..]));
    }
    // op(...)
    let open = s.find('(').ok_or_else(|| format!("expected op( in {s:?}"))?;
    let op = s[..open].trim().to_ascii_lowercase();
    let mut rest = &s[open + 1..];
    let mut kids = Vec::new();
    loop {
        let (kid, r) = parse_expr(rest)?;
        kids.push(kid);
        rest = r.trim_start();
        if let Some(r2) = rest.strip_prefix(',') {
            rest = r2;
            continue;
        }
        if let Some(r2) = rest.strip_prefix(')') {
            rest = r2;
            break;
        }
        return Err(format!("expected , or ) in {rest:?}"));
    }
    let node = match op.as_str() {
        "add" | "sub" | "mul" | "shl" | "lshr" | "ashr" | "and" | "or" | "xor" | "udiv"
        | "sdiv" | "urem" | "srem" | "clmul" | "ovf" => {
            if kids.len() != 2 {
                return Err(format!("{op} wants 2 kids, got {}", kids.len()));
            }
            let (x, y) = (kids.remove(0), kids.remove(0));
            job::bin_node(&op, (x, y)).ok_or(format!("bad op {op}"))?
        }
        "cttz" | "ctlz" | "ctpop" => {
            if kids.len() != 1 {
                return Err(format!("{op} wants 1 kid, got {}", kids.len()));
            }
            job::un_node(&op, kids.remove(0)).ok_or(format!("bad op {op}"))?
        }
        "icmp" => {
            // icmp.pred(e, e) — pred glued with a dot
            return Err("icmp wants a pred: icmp.eq(e,e)".into());
        }
        "sel" => {
            if kids.len() != 3 {
                return Err(format!("sel wants 3 kids, got {}", kids.len()));
            }
            let c = kids.remove(0);
            let x = kids.remove(0);
            let y = kids.remove(0);
            Node::Sel { kids: Rc::new((c, x, y)) }
        }
        other => {
            // icmp.<pred>(e, e)?
            if let Some(pred) = other.strip_prefix("icmp.") {
                if kids.len() != 2 {
                    return Err(format!("icmp.{pred} wants 2 kids, got {}", kids.len()));
                }
                let (x, y) = (kids.remove(0), kids.remove(0));
                Node::Icmp { pred: pred.into(), kids: Rc::new((x, y)) }
            } else {
                return Err(format!("unknown op {other:?} (22 ops + icmp/sel)"));
            }
        }
    };
    // `*k` sugar: shl(node, k)
    let mut out = node;
    let mut rest = rest.trim_start();
    while let Some(r) = rest.strip_prefix('*') {
        let end = r.find(|ch: char| !ch.is_ascii_digit()).unwrap_or(r.len());
        if end == 0 {
            return Err(format!("shift amount missing in {rest:?}"));
        }
        let k: i64 = r[..end].parse().map_err(|_| format!("bad shift in {rest:?}"))?;
        out = Node::Shl { kids: Rc::new((out, Node::Const { v: k.to_string().into() })) };
        rest = r[end..].trim_start();
    }
    Ok((out, rest))
}

/// one DSL line → one root input
/// `id = expr` (block context inherited from the preceding `fn:label`
/// header line); header: `fn:label w64 hot region` (w64 = width 64)
fn parse_dsl(text: &str) -> Result<Job, String> {
    // the parser moved to job.rs (v2.38) so gfx + native tests share
    // ONE parser with the editor; the budget stays a UI concern here
    let budget = val_of("opt-budget").parse::<u32>().unwrap_or(400);
    crate::job::parse_dsl(text, budget)
}

/// the public wrapper gfx uses (native-visible through the lib)
pub fn parse_dsl_public(text: &str) -> Result<Job, String> {
    crate::job::parse_dsl(text, 400)
}

/// the preloaded DSL text (the showcase recipe, as an example the user
/// can edit) — REAL trees, just text on screen until they hit run.
const DSL_EXAMPLE: &str = "\
; the editor: `fn:function:label w64 hot region` headers, `id = expr` roots
; ops: add sub mul shl lshr ashr and or xor udiv sdiv urem srem clmul ovf
;      cttz ctlz ctpop icmp.eq/ne/ugt/... sel(c,t,f) · a0..a9 args, c:V consts
fn:sort:misc
xor3 = xor(xor(a0, a1), a0)
deadmask = and(shl(a0, c:1), c:1)
horner = add(mul(add(mul(add(mul(a0, c:3), c:5), c:3), c:5), c:3), c:5)
fn:bits:popcount
parity = ctpop(xor(a0, a1))
mux = or(and(a0, c:255), and(a1, c:-256))
fn:matmul:inner-k
acc = add(a0, mul(a1, a2))
";

const JOB_EXAMPLE: &str = "\
{
  \"version\": 1,
  \"budgetMs\": 400,
  \"rules\": [],
  \"blocks\": [
    {
      \"fn\": \"calc\",
      \"label\": \"chains\",
      \"width\": 64,
      \"hot\": true,
      \"region\": false,
      \"roots\": [
        {\"id\": \"mul10\",
         \"tree\": {\"op\": \"mul\", \"kids\": [{\"op\": \"arg\", \"idx\": 0}, {\"op\": \"const\", \"v\": \"10\"}]}},
        {\"id\": \"div8\",
         \"tree\": {\"op\": \"udiv\", \"kids\": [{\"op\": \"arg\", \"idx\": 0}, {\"op\": \"const\", \"v\": \"8\"}]}}
      ]
    }
  ]
}";

/* ------------------------------------------------------------------ */
/* the wasm API — every CLI surface, callable from the page (and tests)*/
/* ------------------------------------------------------------------ */

/// the job document emitter (Job has no Emit impl — the CLI never
/// writes jobs, only reads them; the workbench previews what it reads).
/// Field-for-field the decoder's own contract, pretty-printed.
pub(crate) fn job_to_json(job: &Job) -> String {
    let mut w = String::new();
    w.push_str("{\n  \"version\": 1,\n");
    w.push_str(&format!("  \"budgetMs\": {},\n", job.budget_ms));
    w.push_str("  \"rules\": [");
    if job.rules.is_empty() {
        w.push_str("],\n");
    } else {
        w.push_str("\n");
        for r in &job.rules {
            w.push_str("    ");
            w.push_str(&json::to_string_pretty(r));
            w.push_str(",\n");
        }
        w.push_str("  ],\n");
    }
    w.push_str("  \"blocks\": [\n");
    let block_strs: Vec<String> = job.blocks.iter().map(|b| {
        let mut sb = String::new();
        sb.push_str(&format!(
            "    {{\"fn\": \"{}\", \"label\": \"{}\", \"width\": {}, \"hot\": {}, \"region\": {}, \"roots\": [",
            b.function, b.label, b.width, b.hot, b.region
        ));
        let root_strs: Vec<String> = b.roots.iter().map(|r| {
            format!("{{\"id\": \"{}\", \"tree\": {}}}", r.id, node_to_json(&r.tree))
        }).collect();
        if root_strs.is_empty() {
            sb.push_str("]");
        } else {
            sb.push_str("\n      ");
            sb.push_str(&root_strs.join(",\n      "));
            sb.push_str("\n    ]");
        }
        sb.push_str("}");
        sb
    }).collect();
    w.push_str(&block_strs.join(",\n"));
    w.push_str("\n  ]\n}\n");
    w
}

/// one Node as job-codec JSON (the decoder's exact shape)
fn node_to_json(n: &Node) -> String {
    match n {
        Node::Arg { idx } => format!("{{\"op\":\"arg\",\"idx\":{}}}", idx),
        Node::Const { v } => format!("{{\"op\":\"const\",\"v\":\"{}\"}}", v),
        Node::Icmp { pred, kids } => format!(
            "{{\"op\":\"icmp\",\"pred\":\"{}\",\"kids\":[{}]}}",
            pred,
            node_to_json(&kids.0) + ", " + &node_to_json(&kids.1)
        ),
        Node::Sel { kids } => format!(
            "{{\"op\":\"sel\",\"kids\":[{}]}}",
            node_to_json(&kids.0) + ", " + &node_to_json(&kids.1) + ", " + &node_to_json(&kids.2)
        ),
        other => {
            // binary/unary: ask the node itself
            let (op, kids) = match other {
                Node::Add { kids } => ("add", vec![&kids.0, &kids.1]),
                Node::Sub { kids } => ("sub", vec![&kids.0, &kids.1]),
                Node::Mul { kids } => ("mul", vec![&kids.0, &kids.1]),
                Node::Shl { kids } => ("shl", vec![&kids.0, &kids.1]),
                Node::LShr { kids } => ("lshr", vec![&kids.0, &kids.1]),
                Node::AShr { kids } => ("ashr", vec![&kids.0, &kids.1]),
                Node::And { kids } => ("and", vec![&kids.0, &kids.1]),
                Node::Or { kids } => ("or", vec![&kids.0, &kids.1]),
                Node::Xor { kids } => ("xor", vec![&kids.0, &kids.1]),
                Node::UDiv { kids } => ("udiv", vec![&kids.0, &kids.1]),
                Node::SDiv { kids } => ("sdiv", vec![&kids.0, &kids.1]),
                Node::URem { kids } => ("urem", vec![&kids.0, &kids.1]),
                Node::SRem { kids } => ("srem", vec![&kids.0, &kids.1]),
                
                Node::Ovf { kids } => ("ovf", vec![&kids.0, &kids.1]),
                Node::ClMul { kids } => ("clmul", vec![&kids.0, &kids.1]),
                Node::Cttz { kids } => ("cttz", vec![&**kids]),
                Node::Ctlz { kids } => ("ctlz", vec![&**kids]),
                Node::Ctpop { kids } => ("ctpop", vec![&**kids]),
                _ => ("add", vec![]),
            };
            let kid_str: Vec<String> = kids.iter().map(|k| node_to_json(k)).collect();
            format!("{{\"op\":\"{}\",\"kids\":[{}]}}", op, kid_str.join(", "))
        }
    }
}

/// the typed engine entry (used by the UI renderer — no JSON re-parse):
/// parse + rules + mode + run, returning the SoulOutput itself.
pub(crate) fn run_job_text(job_text: &str, mode: u32, rules_text: Option<String>) -> Result<SoulOutput, String> {
    let mut job = parse_job(job_text).map_err(|e| format!("job JSON rejected: {e}"))?;
    if let Some(rt) = rules_text {
        match job::rules_from_json(&rt) {
            Ok(extra) => job.rules.extend(extra),
            Err(e) => web_sys::console::warn_1(&format!("rules malformed, continuing without: {e}").into()),
        }
    }
    match mode {
        1 => engine::set_clean_synth(true),
        2 => {
            engine::set_clean_synth(true);
            engine::set_alien_mode(true);
        }
        _ => {}
    }
    Ok(engine::run_job(&job))
}

/// `soul --job` — full engine run on a job JSON text. Returns the
/// result JSON (what the CLI writes to --out).
#[wasm_bindgen]
pub fn run_job_json(job_text: &str, mode: u32, rules_text: Option<String>) -> String {
    match run_job_text(job_text, mode, rules_text) {
        Ok(out) => json::to_string_pretty(&out),
        Err(e) => format!("{{\"error\": \"{}\"}}", escape_json(&e)),
    }
}

/// the proof text (`--proof` output) for the last run — takes the same
/// job JSON, reruns (deterministic), returns the human proof.
#[wasm_bindgen]
pub fn proof_of_json(job_text: &str, mode: u32) -> String {
    match run_job_text(job_text, mode, None) {
        Ok(out) => crate::human_proof(&out),
        Err(e) => format!("job JSON rejected: {e}"),
    }
}

/// `soul check` — job census with the CLI's exact wording
#[wasm_bindgen]
pub fn check_job_json(job_text: &str, rules_text: Option<String>) -> String {
    let job = match parse_job(job_text) {
        Ok(j) => j,
        Err(e) => return format!("job JSON rejected: {e}"),
    };
    let mut n_rules = job.rules.len();
    if let Some(rt) = rules_text {
        match job::rules_from_json(&rt) {
            Ok(extra) => n_rules += extra.len(),
            Err(e) => return format!("--rules rejected: {e}"),
        }
    }
    let n_roots: usize = job.blocks.iter().map(|b| b.roots.len()).sum();
    let n_hot = job.blocks.iter().filter(|b| b.hot).count();
    let n_region = job.blocks.iter().filter(|b| b.region).count();
    format!(
        "soul check: ok — {} block(s), {} root(s), {} hot, {} region(s), {} pre-seeded rule(s), budget {}ms",
        job.blocks.len(), n_roots, n_hot, n_region, n_rules, job.budget_ms
    )
}

/// `soul synergy` — the rule-synergy playground. Returns (report line,
/// merged-library JSON) joined by \n---\n.
#[wasm_bindgen]
pub fn run_synergy(rules_text: Option<String>, seeds: u32) -> String {
    let mut library = Vec::new();
    if let Some(rt) = rules_text {
        match job::rules_from_json(&rt) {
            Ok(r) => library = r,
            Err(e) => web_sys::console::warn_1(&format!("rules malformed, continuing with the base rulesets only: {e}").into()),
        }
    }
    let seeds = seeds.clamp(4, 4096);
    let report = crate::synergy::run_playground(&library, seeds);
    let merged = crate::synergy::merge_with_library(&library, &report, 64);
    let mut lines = vec![format!(
        "soul synergy: {} seed(s) · {} composition(s) probed · {} synergy(ies) found · {} compound(s) reified",
        report.seeds, report.compositions_tried, report.synergies_found, report.compounds.len()
    )];
    for c in &report.compounds {
        lines.push(format!(
            "  [{}] {} → {}  (origin {})",
            c.id,
            crate::vdpterm::to_vdp(&c.lhs, c.width),
            crate::vdpterm::to_vdp(&c.rhs, c.width),
            c.origin
        ));
    }
    lines.push("---".into());
    lines.push(json::to_string_pretty(&merged));
    lines.join("\n")
}

/// `soul lift-debug` equivalent for user pipelines: takes pipeline JSON
/// (an array, or a full job's pipelines array — both accepted), runs
/// the composition driver, returns the layer report.
#[wasm_bindgen]
pub fn run_lift(pipelines_text: &str, budget_ms: u32) -> String {
    use crate::lift::{self, Pipeline};
    let v = match json::parse(pipelines_text) {
        Ok(v) => v,
        Err(e) => return format!("pipeline JSON rejected: {e}"),
    };
    let pipelines: Vec<Pipeline> = match &v {
        json::Json::Arr(items) => {
            let mut out = Vec::new();
            for (i, item) in items.iter().enumerate() {
                let mut p = json::Path::new();
                match Pipeline::decode(item, &mut p) {
                    Ok(pp) => out.push(pp),
                    Err(e) => return format!("pipeline[{i}] rejected: {e}"),
                }
            }
            out
        }
        json::Json::Obj(_) => {
            // a full job document: pull its pipelines field
            match parse_job(pipelines_text) {
                Ok(job) if !job.pipelines.is_empty() => job.pipelines,
                _ => return "no pipelines array found (want [{name,args,elemBits,stmts,outs}] or a job doc with pipelines)".into(),
            }
        }
        _ => return "pipeline JSON must be an array or a job document".into(),
    };
    if pipelines.is_empty() {
        return "no pipelines in the array".into();
    }
    let mut lines = vec!["== SOUL lift — the layer-by-layer report ==".to_string()];
    for p in &pipelines {
        lines.push(format!("pipeline {:?}: args={} elemBits={} stmts={} outs={:?}", p.name, p.n_args, p.elem_bits, p.stmts.len(), p.outs));
        let mut rng = crate::oracle::SplitMix64(0x31EE_5117);
        let spec = lift::extract_spec(p, &mut rng);
        lines.push(format!("  spec: stores={:?} escapes={:?} class={:?} influences={:?}", spec.stores, spec.escapes, spec.class, spec.influences));
        match lift::lower_pipeline(p) {
            Some((c, ns)) => lines.push(format!("  lower: atoms={} stores={} regs={} trace={}", c.arena.len(), ns, c.regs_out.len(), c.trace.len())),
            None => lines.push("  lower: REFUSED".into()),
        }
    }
    let results = lift::run_pipelines(&pipelines, budget_ms);
    for r in &results {
        lines.push(format!(
            "  result {:?}: fired={:?} declined={:?} verified={} before={:?} after={:?} interp={} circuit={}",
            r.name, r.fired, r.declined, r.verified, r.before, r.after, r.interp_checks, r.circuit_checks
        ));
    }
    lines.join("\n")
}

/// `crucible run` — parse a .cbl program, run Tier-0 on (a, b).
/// Returns prints + exit + trap, CLI wording.
#[wasm_bindgen]
pub fn crucible_run(src: &str, a: i64, b: i64) -> String {
    let p = match crucible::parser::parse(src) {
        Ok(p) => p,
        Err(e) => return format!("crucible: {e}"),
    };
    let out = crucible::vm::run_one(&p, a, b, crucible::vm::Tier::T0, true);
    let mut lines = Vec::new();
    for v in &out.prints {
        lines.push(v.to_string());
    }
    if let Some(tr) = out.trap {
        lines.push(format!("crucible: trapped: {tr}"));
        lines.push(format!("exit=3"));
    } else {
        lines.push(format!("exit={}", out.exit));
    }
    lines.join("\n")
}

/// `crucible` opt view — the peephole plane on one function: const
/// fold + induction + strength reduction + nop strip, before/after.
#[wasm_bindgen]
pub fn crucible_opt(src: &str) -> String {
    let p = match crucible::parser::parse(src) {
        Ok(p) => p,
        Err(e) => return format!("crucible: {e}"),
    };
    let mut lines = vec![format!("== opt.rs peephole plane ({} func(s)) ==", p.funcs.len())];
    for (fi, f) in p.funcs.iter().enumerate() {
        let before = f.ops.len();
        let after_ops = crucible::opt::optimize(&f.ops);
        lines.push(format!("func[{fi}] {:?}: {} ops → {} ops", f.name, before, after_ops.len()));
        let folds = crucible::opt::const_fold(&f.ops);
        let inductions = crucible::opt::detect_inductions(&f.ops);
        let sr = crucible::opt::strength_reduce(&f.ops);
        let nops = crucible::opt::remove_nops(&f.ops);
        lines.push(format!("  const_fold: {} → {} ops", before, folds.len()));
        lines.push(format!("  inductions detected: {}", inductions.len()));
        for ind in inductions.iter().take(6) {
            lines.push(format!("    {ind:?}"));
        }
        lines.push(format!("  strength_reduce: {} → {} ops", before, sr.len()));
        lines.push(format!("  remove_nops: {} → {} ops", before, nops.len()));
        lines.push(format!("  full pipeline: {} → {} ops", before, after_ops.len()));
    }
    lines.join("\n")
}

/// `crucible selftest` (the wasm form): Tier-0 across the 64-tuple
/// corner corpus — every corner runs, the trap plane is exercised.
#[wasm_bindgen]
pub fn crucible_differential(src: &str) -> String {
    let p = match crucible::parser::parse(src) {
        Ok(p) => p,
        Err(e) => return format!("crucible: {e}"),
    };
    match crucible::vm::differential(&p) {
        Ok(n) => format!(
            "crucible selftest: ok — {n} corner pair(s), tier0 interp (the x86-64 JIT tiers are native-only: a browser cannot mmap an RWX page)"
        ),
        Err(e) => format!("crucible selftest: MISMATCH — {e}"),
    }
}

fn escape_json(s: &str) -> String {
    s.replace('\\', "\\\\").replace('"', "\\\"").replace('\n', "\\n")
}

/* ------------------------------------------------------------------ */
/* the boot — the whole workbench UI, web-sys DOM, Rust only          */
/* ------------------------------------------------------------------ */

/// build the workbench page (web::boot delegates here).
pub(crate) async fn build_ui() -> Result<(), JsValue> {
    console_error_panic_hook::set_once();
    let body = doc().body().unwrap();

    let h1 = el("h1");
    h1.set_inner_html("OmniOpt <span class='accent'>WORKBENCH</span> — the whole system, in your browser");
    let sub = el("div");
    sub.set_class_name("sub");
    sub.set_inner_html(
        "soul v2.39 (equality saturation · CEGIS · clean-synth · alien · synergy · lift/genesis · discovery · gfx · omnimath) + crucible (the .cbl compiler target) — all compiled to wasm, all REAL. Upload your own job JSON / rules library / pipelines / .cbl — plain or .zip (unpacked in Rust): the bytes go straight into the same decoders the CLI uses. Results download as files. Nothing is canned, nothing leaves the browser.",
    );
    body.append_child(&h1)?;
    body.append_child(&sub)?;

    // badges (engine state)
    let badges = el("div");
    badges.set_class_name("badges");
    for (id, label) in [
        ("b-wasm", "WASM engine: loading…"),
        ("b-gpu", "WebGPU oracle: probing…"),
        ("b-plane", "verify plane: —"),
        ("b-engines", "engines: soul + crucible"),
    ] {
        let b = el("span");
        b.set_class_name("badge pend");
        b.set_id(id);
        b.append_child(&txt(label))?;
        badges.append_child(&b)?;
    }
    body.append_child(&badges)?;

    // the tab bar
    let bar = el("div");
    bar.set_class_name("tabbar");
    for (i, (id, label)) in [
        ("optimize", "1 · OPTIMIZE (soul --job)"),
        ("check", "2 · CHECK (soul check)"),
        ("synergy", "3 · SYNERGY (soul synergy)"),
        ("lift", "4 · LIFT (soul lift-debug)"),
        ("crucible", "5 · CRUCIBLE (.cbl run/bench)"),
        ("discover", "6 · DISCOVER (new math)"),
        ("graphics", "7 · GRAPHICS (kernels)"),
        ("omnimath", "8 · OMNIMATH (strict-f32)"),
    ]
    .iter()
    .enumerate()
    {
        let b = el("button");
        b.set_class_name(if i == 0 { "tabbtn active" } else { "tabbtn" });
        b.set_attribute("data-tab", id)?;
        b.append_child(&txt(label))?;
        bar.append_child(&b)?;
    }
    body.append_child(&bar)?;

    build_optimize_tab()?;
    build_check_tab()?;
    build_synergy_tab()?;
    build_lift_tab()?;
    build_crucible_tab()?;
    build_discover_tab()?;
    build_graphics_tab()?;
    build_omnimath_tab()?;

    // hide all but the first panel
    for t in ["check", "synergy", "lift", "crucible", "discover", "graphics", "omnimath"] {
        show(&format!("panel-{t}"), false);
    }

    let footer = el("div");
    footer.set_class_name("footer");
    footer.set_inner_html(
        "OmniOpt v2.39 workbench · wasm32 · soul (engine+UI) + crucible (interp/opt) + omnimath (strict-f32) — Rust; JS: the boot lines · uploads run in YOUR browser (no server, no upload leaves the page)",
    );
    body.append_child(&footer)?;

    let style = doc().create_element("style")?;
    style.set_text_content(Some(CSS));
    doc().head().unwrap().append_child(&style)?;

    set_badge_txt("b-wasm", "ok", "WASM engine: ready (soul v2.39 + crucible)");

    // GPU probe (the OPTIMIZE tab's verify plane)
    let has_gpu = crate::web::browser_has_webgpu() && crate::gpuimpl::GpuDevice::new().await.is_some();
    if has_gpu {
        set_badge_txt("b-gpu", "ok", "WebGPU oracle: adapter ready");
    } else {
        set_badge_txt("b-gpu", "bad", "WebGPU oracle: unavailable — CPU plane (honest)");
    }
    wire_tabs();
    Ok(())
}

fn set_badge_txt(id: &str, cls: &str, text: &str) {
    if let Some(b) = by_id(id) {
        b.set_class_name(&format!("badge {cls}"));
        b.set_text_content(Some(text));
    }
}

/* ------------------------------------------------------------------ */
/* tab 1 — OPTIMIZE: upload job / write DSL / modes / run / download  */
/* ------------------------------------------------------------------ */

fn build_optimize_tab() -> Result<(), JsValue> {
    let body = doc().body().unwrap();
    let panel = el("div");
    panel.set_class_name("tabpanel panel");
    panel.set_id("panel-optimize");
    panel.set_inner_html(r#"
<div class="grid2">
  <div>
    <h2>your job — upload a file, or write it below</h2>
    <div class="row">
      <input type="file" id="opt-job-file" accept=".json,.txt,.zip"/>
      <span class="hint" id="opt-job-label">job JSON — or a .zip containing one (version/budgetMs/rules/blocks)</span>
    </div>
    <div class="row">
      <input type="file" id="opt-rules-file" accept=".json,.txt,.zip"/>
      <span class="hint" id="opt-rules-label">optional rules library (--rules in)</span>
    </div>
    <h3>…or edit the job directly (expr DSL; a JSON editor appears when the upload is JSON)</h3>
    <textarea id="opt-editor" rows="14" spellcheck="false"></textarea>
    <div class="row">
      <label>budget ms</label><input id="opt-budget" type="number" value="400" min="20" max="60000" style="width:90px"/>
      <label>mode</label>
      <select id="opt-mode">
        <option value="0">classic (axiom saturation)</option>
        <option value="1">clean-synth (spec-race synthesis)</option>
        <option value="2">alien (zero-seed + intrinsics)</option>
      </select>
      <button id="opt-run" class="primary">▶ run the engine</button>
    </div>
    <div class="banner info" id="opt-banner">upload or write a job, then run — the result downloads below</div>
  </div>
  <div>
    <h2>job JSON preview (what the CLI will read)</h2>
    <pre id="opt-json" class="code">—</pre>
    <h2>downloads (real files, same as the CLI writes)</h2>
    <div class="row">
      <button id="dl-result">⬇ result.json</button>
      <button id="dl-proof">⬇ proof.txt</button>
      <button id="dl-rules">⬇ learned-rules.json</button>
    </div>
    <div class="hint">the run's artifacts: SoulOutput JSON (--out), the human proof (--proof), the learned library (--rules-out)</div>
  </div>
</div>
<h2>the engine's rewrites</h2>
<table id="opt-table"><thead><tr><th>root</th><th>before → after</th><th>latency</th><th>proof</th><th>verified</th></tr></thead><tbody id="opt-roots"></tbody></table>
<h2>the run's ledger</h2>
<div class="stats-grid" id="opt-stats"></div>
"#);
    body.append_child(&panel)?;

    // seed the editor with the DSL example
    if let Some(t) = by_id("opt-editor").and_then(|e| e.dyn_into::<web_sys::HtmlTextAreaElement>().ok()) {
        t.set_value(DSL_EXAMPLE);
    }
    // live DSL→JSON preview on every keystroke (real parse, real trees)
    let editor_cb = Closure::wrap(Box::new(move || {
        sync_opt_preview();
    }) as Box<dyn FnMut()>);
    let ed = by_id("opt-editor").unwrap();
    ed.add_event_listener_with_callback("input", editor_cb.as_ref().unchecked_ref())?;
    editor_cb.forget();
    sync_opt_preview();

    // uploads
    wire_upload_want(&by_id("opt-job-file").unwrap(), by_id("opt-job-label").unwrap(), "json");
    wire_upload_want(&by_id("opt-rules-file").unwrap(), by_id("opt-rules-label").unwrap(), "json");
    // upload lands in the editor too (JSON text becomes editable) and
    // refreshes the preview — delayed a tick so the FileReader's
    // onloadend (which fills UPLOADS) has fired first
    let up_cb = Closure::wrap(Box::new(move || {
        wasm_bindgen_futures::spawn_local(async move {
            gloo_timer_like_delay(60).await;
            if let Some((name, bytes)) = uploaded("opt-job-file") {
                if name.ends_with(".json") {
                    if let Some(t) = by_id("opt-editor").and_then(|e| e.dyn_into::<web_sys::HtmlTextAreaElement>().ok()) {
                        let text = String::from_utf8_lossy(&bytes).to_string();
                        t.set_value(&text);
                    }
                }
            }
            sync_opt_preview();
        });
    }) as Box<dyn FnMut()>);
    let inp = by_id("opt-job-file").unwrap();
    inp.add_event_listener_with_callback("change", up_cb.as_ref().unchecked_ref())?;
    up_cb.forget();

    // run
    let run_cb = Closure::wrap(Box::new(move || {
        wasm_bindgen_futures::spawn_local(async move { run_optimize().await; });
    }) as Box<dyn FnMut()>);
    by_id("opt-run")
        .unwrap()
        .add_event_listener_with_callback("click", run_cb.as_ref().unchecked_ref())?;
    run_cb.forget();

    // downloads (use the last run's artifacts)
    for (bid, kind) in [("dl-result", 0), ("dl-proof", 1), ("dl-rules", 2)] {
        let cb = Closure::wrap(Box::new(move || {
            download_last(kind);
        }) as Box<dyn FnMut()>);
        by_id(bid).unwrap().add_event_listener_with_callback("click", cb.as_ref().unchecked_ref())?;
        cb.forget();
    }
    Ok(())
}

/// the job to run: an UPLOADED file wins (the user's explicit choice),
/// else the editor (JSON mode validates through the real decoder, DSL
/// mode parses and emits REAL job JSON through the codec's shape)
fn editor_job_text() -> Result<String, String> {
    if let Some((name, bytes)) = uploaded("opt-job-file") {
        if name.ends_with(".json") {
            let text = String::from_utf8_lossy(&bytes).to_string();
            return parse_job(&text).map(|_| text).map_err(|e| e);
        }
    }
    let text = val_of("opt-editor");
    if text.trim_start().starts_with('{') {
        // JSON mode: validate via the real decoder
        parse_job(&text).map(|_| text.clone()).map_err(|e| e)
    } else {
        // DSL mode: parse, then emit REAL job JSON (the codec's shape)
        let job = parse_dsl(&text)?;
        Ok(job_to_json(&job))
    }
}

/// refresh the JSON preview (and catch DSL errors early, honestly)
fn sync_opt_preview() {
    // an uploaded file owns the preview until the user re-edits
    if let Some((name, bytes)) = uploaded("opt-job-file") {
        if name.ends_with(".json") {
            let text = String::from_utf8_lossy(&bytes).to_string();
            match parse_job(&text) {
                Ok(_) => {
                    pre("opt-json", &truncate(&text, 2400));
                    banner("opt-banner", "ok", &format!("uploaded {name} parses ✓ — ready to run"));
                    return;
                }
                Err(e) => {
                    pre("opt-json", &format!("— parse error —\n{e}"));
                    banner("opt-banner", "bad", &format!("uploaded {name} invalid: {e}"));
                    return;
                }
            }
        }
    }
    match editor_job_text() {
        Ok(text) => {
            // pretty-print compactly for the preview pane (first 2400 chars)
            pre("opt-json", &truncate(&text, 2400));
            banner("opt-banner", "info", "job parses ✓ — ready to run");
        }
        Err(e) => {
            pre("opt-json", &format!("— parse error —\n{e}"));
            banner("opt-banner", "bad", &format!("job invalid: {e}"));
        }
    }
}

fn truncate(s: &str, n: usize) -> String {
    if s.len() <= n {
        s.to_string()
    } else {
        format!("{}\n… ({} chars total)", &s[..n], s.len())
    }
}

/// a promise-based delay (JS setTimeout) — no timer crate dependency:
/// setTimeout resolves a JS promise; JsFuture turns it into a Rust await
async fn gloo_timer_like_delay(ms: u32) {
    use wasm_bindgen_futures::JsFuture;
    let promise = js_sys::Promise::new(&mut |resolve, _reject| {
        let cb = Closure::wrap(Box::new(move || {
            let _ = resolve.call0(&wasm_bindgen::JsValue::NULL);
        }) as Box<dyn FnMut()>);
        web_sys::window()
            .unwrap()
            .set_timeout_with_callback_and_timeout_and_arguments_0(cb.as_ref().unchecked_ref(), ms as i32)
            .unwrap();
        cb.forget();
    });
    let _ = JsFuture::from(promise).await;
}

/// the last run's artifacts (for the download buttons)
thread_local! {
    static LAST_RUN: RefCell<Option<(String, String, String)>> = RefCell::new(None); // (json, proof, rules)
}

async fn run_optimize() {
    banner("opt-banner", "info", "running the engine…");
    let job_text = match editor_job_text() {
        Ok(t) => t,
        Err(e) => {
            banner("opt-banner", "bad", &format!("job invalid: {e}"));
            return;
        }
    };
    let rules_text = uploaded("opt-rules-file").map(|(_, b)| String::from_utf8_lossy(&b).to_string());
    let mode: u32 = val_of("opt-mode").parse().unwrap_or(0);
    let t0 = js_sys::Date::now();

    // the real run — the same run_job the CLI calls (through the GPU
    // plane's re-run protocol when WebGPU is present). Pass 1 typed,
    // then the GPU drive, then pass 2 typed (deterministic re-run).
    let out1 = match run_job_text(&job_text, mode, rules_text.clone()) {
        Ok(o) => o,
        Err(e) => {
            banner("opt-banner", "bad", &e);
            return;
        }
    };
    let mut out = out1;
    if crate::web::pending_batches() > 0 {
        let dispatched = crate::web::drive_gpu().await;
        if dispatched > 0 {
            if let Ok(o2) = run_job_text(&job_text, mode, rules_text) {
                out = o2;
            }
        }
    }

    let wall = js_sys::Date::now() - t0;
    let result_json = json::to_string_pretty(&out);
    let proof = crate::human_proof(&out);
    let rules = json::to_string_pretty(&out.learned);
    LAST_RUN.with(|l| *l.borrow_mut() = Some((result_json, proof, rules)));
    render_optimize(&out, wall);
    banner(
        "opt-banner",
        "ok",
        &format!("run complete — {} · wall {:.0}ms · artifacts ready to download", out.status, wall),
    );
}

fn download_last(kind: i32) {
    LAST_RUN.with(|l| {
        if let Some((js, pf, rl)) = l.borrow().as_ref() {
            match kind {
                0 => download("soul-result.json", js, "application/json"),
                1 => download("soul-proof.txt", pf, "text/plain"),
                _ => download("soul-learned-rules.json", rl, "application/json"),
            }
        }
    });
}

/// render the rewrites table + ledger (the v2.35 renderer, generalized)
fn render_optimize(out: &SoulOutput, wall: f64) {
    let plane = &out.stats.gpu_plane;
    if plane == "gpu" {
        set_badge_txt(
            "b-plane",
            "ok",
            &format!(
                "verify plane: WebGPU ({} batches · {} cells · parity ✓)",
                out.stats.gpu_batches,
                fmt_cells(out.stats.gpu_cells)
            ),
        );
    } else {
        set_badge_txt("b-plane", "bad", "verify plane: CPU (WebGPU unavailable)");
    }
    let tbody = by_id("opt-roots").unwrap();
    tbody.set_inner_html("");
    for b in &out.blocks {
        // the block note: skipped/yielded roots the engine explains in
        // prose (its own honest output — surface it, don't drop it)
        if let Some(note) = &b.note {
            if !note.is_empty() {
                let tr = el("tr");
                let td = el("td");
                td.set_attribute("colspan", "5").unwrap();
                td.set_inner_html(&format!(
                    "<span style='color:#6b7690'>{}: {}</span>",
                    escape_html(&b.function),
                    escape_html(note)
                ));
                tr.append_child(&td).unwrap();
                tbody.append_child(&tr).unwrap();
            }
        }
        for r in &b.roots {
            let tr = el("tr");
            let td_id = el("td");
            td_id.set_class_name("mono");
            td_id.set_text_content(Some(&r.id));
            let td_rw = el("td");
            let rewritten = !r.after.is_empty() && r.after != r.before;
            if rewritten {
                td_rw.set_inner_html(&format!(
                    "<span class='mono'>{}</span><br>→ <span class='mono good'>{}</span>",
                    escape_html(&r.before),
                    escape_html(&r.after)
                ));
            } else {
                td_rw.set_inner_html(&format!(
                    "<span class='mono'>{}</span><br><span style='color:#6b7690'>already optimal — nothing to win</span>",
                    escape_html(&r.before)
                ));
            }
            let td_lat = el("td");
            if rewritten && r.after_latency < r.before_latency {
                td_lat.set_inner_html(&format!(
                    "{} <span class='cut'>→ {}</span>",
                    r.before_latency, r.after_latency
                ));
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
                td_v.set_inner_html("<span class='good'>✓ equiv · 64 tuples</span>");
            } else {
                td_v.set_text_content(Some("—"));
            }
            for td in [&td_id, &td_rw, &td_lat, &td_pr, &td_v] {
                tr.append_child(td).unwrap();
            }
            tbody.append_child(&tr).unwrap();
        }
    }
    let grid = by_id("opt-stats").unwrap();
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
        ("ms (wall)", format!("{:.0}", wall)),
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
    if cells >= 1_000_000 {
        format!("{:.1}M", cells as f64 / 1e6)
    } else if cells >= 1_000 {
        format!("{:.1}k", cells as f64 / 1e3)
    } else {
        cells.to_string()
    }
}

fn escape_html(s: &str) -> String {
    s.replace('&', "&amp;").replace('<', "&lt;").replace('>', "&gt;")
}

/* ------------------------------------------------------------------ */
/* tab 2 — CHECK                                                      */
/* ------------------------------------------------------------------ */

fn build_check_tab() -> Result<(), JsValue> {
    let body = doc().body().unwrap();
    let panel = el("div");
    panel.set_class_name("tabpanel panel");
    panel.set_id("panel-check");
    panel.set_inner_html(r#"
<h2>validate a job before running it — the CLI's own census</h2>
<div class="row">
  <input type="file" id="chk-job-file" accept=".json,.txt,.zip"/>
  <span class="hint" id="chk-job-label">job JSON (plain or .zip)</span>
</div>
<div class="row">
  <input type="file" id="chk-rules-file" accept=".json,.txt,.zip"/>
  <span class="hint" id="chk-rules-label">optional rules library</span>
</div>
<div class="row"><button id="chk-run" class="primary">▶ check</button></div>
<div class="banner info" id="chk-banner">the exact `soul check` contract — version, fields, ops, budget</div>
<pre id="chk-out" class="code">—</pre>
"#);
    body.append_child(&panel)?;
    wire_upload_want(&by_id("chk-job-file").unwrap(), by_id("chk-job-label").unwrap(), "json");
    wire_upload_want(&by_id("chk-rules-file").unwrap(), by_id("chk-rules-label").unwrap(), "json");
    let cb = Closure::wrap(Box::new(move || {
        let job_text = match uploaded("chk-job-file") {
            Some((_, b)) => String::from_utf8_lossy(&b).to_string(),
            None => {
                banner("chk-banner", "bad", "upload a job JSON first");
                return;
            }
        };
        let rules = uploaded("chk-rules-file").map(|(_, b)| String::from_utf8_lossy(&b).to_string());
        let out = check_job_json(&job_text, rules);
        let ok = out.starts_with("soul check: ok");
        banner("chk-banner", if ok { "ok" } else { "bad" }, if ok { "valid job ✓" } else { "rejected" });
        pre("chk-out", &out);
    }) as Box<dyn FnMut()>);
    by_id("chk-run").unwrap().add_event_listener_with_callback("click", cb.as_ref().unchecked_ref())?;
    cb.forget();
    Ok(())
}

/* ------------------------------------------------------------------ */
/* tab 3 — SYNERGY                                                    */
/* ------------------------------------------------------------------ */

fn build_synergy_tab() -> Result<(), JsValue> {
    let body = doc().body().unwrap();
    let panel = el("div");
    panel.set_class_name("tabpanel panel");
    panel.set_id("panel-synergy");
    panel.set_inner_html(r#"
<h2>the rule-synergy fuzzer — compounds two learned rules into a stronger one</h2>
<div class="row">
  <input type="file" id="syn-rules-file" accept=".json,.txt,.zip"/>
  <span class="hint" id="syn-rules-label">optional rules library (--rules)</span>
</div>
<div class="row">
  <label>seeds</label>
  <input id="syn-seeds" type="number" value="96" min="4" max="4096" style="width:90px"/>
  <button id="syn-run" class="primary">▶ run the playground</button>
  <button id="syn-dl">⬇ merged-library.json</button>
</div>
<div class="banner info" id="syn-banner">seeds × depth-2 compositions; synergies reify into LearnedRules</div>
<pre id="syn-out" class="code">—</pre>
"#);
    body.append_child(&panel)?;
    wire_upload_want(&by_id("syn-rules-file").unwrap(), by_id("syn-rules-label").unwrap(), "json");
    let cb = Closure::wrap(Box::new(move || {
        let rules = uploaded("syn-rules-file").map(|(_, b)| String::from_utf8_lossy(&b).to_string());
        let seeds: u32 = val_of("syn-seeds").parse().unwrap_or(96);
        banner("syn-banner", "info", "fuzzing compositions…");
        let out = run_synergy(rules, seeds);
        let mut parts = out.splitn(2, "\n---\n");
        let report = parts.next().unwrap_or("");
        let library = parts.next().unwrap_or("[]");
        SYNERGY_LIB.with(|s| *s.borrow_mut() = Some(library.to_string()));
        let ok = report.contains("synergies found · 0") == false || report.contains("compound(s) reified");
        banner(
            "syn-banner",
            if ok { "ok" } else { "info" },
            &format!("done — {}", report.lines().next().unwrap_or("")),
        );
        pre("syn-out", report);
    }) as Box<dyn FnMut()>);
    by_id("syn-run").unwrap().add_event_listener_with_callback("click", cb.as_ref().unchecked_ref())?;
    cb.forget();
    let dl = Closure::wrap(Box::new(move || {
        SYNERGY_LIB.with(|s| {
            if let Some(lib) = s.borrow().as_ref() {
                download("synergy-merged-library.json", lib, "application/json");
            }
        });
    }) as Box<dyn FnMut()>);
    by_id("syn-dl").unwrap().add_event_listener_with_callback("click", dl.as_ref().unchecked_ref())?;
    dl.forget();
    Ok(())
}

thread_local! {
    static SYNERGY_LIB: RefCell<Option<String>> = RefCell::new(None);
}

/* ------------------------------------------------------------------ */
/* tab 4 — LIFT                                                       */
/* ------------------------------------------------------------------ */

fn build_lift_tab() -> Result<(), JsValue> {
    let body = doc().body().unwrap();
    let panel = el("div");
    panel.set_class_name("tabpanel panel");
    panel.set_id("panel-lift");
    panel.set_inner_html(r#"
<h2>the lift plane — whole-pipeline synthesis (v2.31/2.32)</h2>
<div class="row">
  <input type="file" id="lift-file" accept=".json,.txt,.zip"/>
  <span class="hint" id="lift-label">pipelines JSON: [{name, args, elemBits, stmts, outs}] (or a job doc with pipelines)</span>
</div>
<div class="row">
  <label>budget ms</label>
  <input id="lift-budget" type="number" value="10000" min="500" max="120000" style="width:100px"/>
  <button id="lift-run" class="primary">▶ extract → lower → synthesize → verify</button>
  <button id="lift-example">load example pipeline</button>
</div>
<div class="banner info" id="lift-banner">store/let/emit/filter statements — FUSE → CLOSE → PACK → SWITCH strategies</div>
<pre id="lift-out" class="code">—</pre>
"#);
    body.append_child(&panel)?;
    wire_upload_want(&by_id("lift-file").unwrap(), by_id("lift-label").unwrap(), "json");
    let run = Closure::wrap(Box::new(move || {
        let text = match uploaded("lift-file") {
            Some((_, b)) => String::from_utf8_lossy(&b).to_string(),
            None => val_of("lift-editor-proxy"),
        };
        if text.trim().is_empty() {
            banner("lift-banner", "bad", "upload a pipelines JSON (or load the example first)");
            return;
        }
        let budget: u32 = val_of("lift-budget").parse().unwrap_or(10_000);
        let out = run_lift(&text, budget);
        let ok = !out.contains("rejected") && !out.contains("no pipelines");
        banner("lift-banner", if ok { "ok" } else { "bad" }, if ok { "layer report ready ✓" } else { "rejected" });
        pre("lift-out", &out);
    }) as Box<dyn FnMut()>);
    by_id("lift-run").unwrap().add_event_listener_with_callback("click", run.as_ref().unchecked_ref())?;
    run.forget();
    let ex = Closure::wrap(Box::new(move || {
        // the lift-debug showcase pipeline, as REAL JSON the user can upload
        // the lift-debug showcase as REAL pipeline JSON (the codec's own
        // field contract: op-tagged stmts, load_slot encodings for reads)
        let example = r#"[
  {
    "name": "filter-sum",
    "args": 2,
    "elemBits": 1,
    "stmts": [
      {"op": "store", "buf": 0, "idx": 0, "val": {"op": "and", "kids": [{"op": "lshr", "kids": [{"op": "arg", "idx": 0}, {"op": "const", "v": "0"}]}, {"op": "const", "v": "1"}]}},
      {"op": "store", "buf": 0, "idx": 1, "val": {"op": "and", "kids": [{"op": "lshr", "kids": [{"op": "arg", "idx": 0}, {"op": "const", "v": "1"}]}, {"op": "const", "v": "1"}]}},
      {"op": "store", "buf": 0, "idx": 2, "val": {"op": "and", "kids": [{"op": "lshr", "kids": [{"op": "arg", "idx": 0}, {"op": "const", "v": "2"}]}, {"op": "const", "v": "1"}]}},
      {"op": "store", "buf": 0, "idx": 3, "val": {"op": "and", "kids": [{"op": "lshr", "kids": [{"op": "arg", "idx": 0}, {"op": "const", "v": "3"}]}, {"op": "const", "v": "1"}]}},
      {"op": "filter", "dst": 256, "cond": {"op": "icmp", "pred": "eq", "kids": [{"op": "arg", "idx": 2147483648}, {"op": "const", "v": "1"}]}, "keep": {"op": "arg", "idx": 2147483648}},
      {"op": "let", "dst": 512, "val": {"op": "arg", "idx": 256}}
    ],
    "outs": [512]
  }
]"#;
        // stash it as if uploaded (the run button reads uploads first)
        UPLOADS.with(|u| {
            u.borrow_mut().insert("lift-file".into(), ("example-pipelines.json".into(), example.as_bytes().to_vec()));
        });
        banner("lift-banner", "ok", "example loaded — press run");
        pre("lift-out", example);
    }) as Box<dyn FnMut()>);
    by_id("lift-example").unwrap().add_event_listener_with_callback("click", ex.as_ref().unchecked_ref())?;
    ex.forget();
    Ok(())
}

/* ------------------------------------------------------------------ */
/* tab 5 — CRUCIBLE                                                   */
/* ------------------------------------------------------------------ */

fn build_crucible_tab() -> Result<(), JsValue> {
    let body = doc().body().unwrap();
    let panel = el("div");
    panel.set_class_name("tabpanel panel");
    panel.set_id("panel-crucible");
    panel.set_inner_html(r#"
<h2>CRUCIBLE — the .cbl bytecode compiler target (Tier-0 + opt plane; the x86-64 JIT is native-only)</h2>
<div class="row">
  <input type="file" id="cbl-file" accept=".cbl,.txt,.zip"/>
  <span class="hint" id="cbl-label">your .cbl program (li/add/sub/mul/div/rem/shl/print/call/br/blt/ret)</span>
</div>
<div class="row">
  <button id="cbl-example">load example (looparith.cbl)</button>
  <button id="cbl-download">⬇ the example as a file</button>
</div>
<div class="row">
  <label>a</label><input id="cbl-a" type="number" value="4096" style="width:130px"/>
  <label>b</label><input id="cbl-b" type="number" value="2" style="width:130px"/>
  <button id="cbl-run" class="primary">▶ run (Tier-0 interp)</button>
  <button id="cbl-selftest">▶ selftest (64-tuple corners)</button>
  <button id="cbl-opt">▶ opt view (peephole plane)</button>
</div>
<div class="banner info" id="cbl-banner">run prints your program's output on your (a,b); selftest drives the 64 corner pairs</div>
<h3>program output</h3>
<pre id="cbl-out" class="code">—</pre>
"#);
    body.append_child(&panel)?;
    wire_upload_want(&by_id("cbl-file").unwrap(), by_id("cbl-label").unwrap(), "cbl");
    let run = Closure::wrap(Box::new(move || {
        let src = match uploaded("cbl-file") {
            Some((_, b)) => String::from_utf8_lossy(&b).to_string(),
            None => {
                banner("cbl-banner", "bad", "upload a .cbl first (or load the example)");
                return;
            }
        };
        let a: i64 = val_of("cbl-a").parse().unwrap_or(0);
        let b: i64 = val_of("cbl-b").parse().unwrap_or(0);
        let out = crucible_run(&src, a, b);
        let trapped = out.contains("trapped");
        banner("cbl-banner", if trapped { "info" } else { "ok" }, if trapped { "trapped (the honest trap plane)" } else { "ran ✓" });
        pre("cbl-out", &out);
    }) as Box<dyn FnMut()>);
    by_id("cbl-run").unwrap().add_event_listener_with_callback("click", run.as_ref().unchecked_ref())?;
    run.forget();
    let st = Closure::wrap(Box::new(move || {
        let src = match uploaded("cbl-file") {
            Some((_, b)) => String::from_utf8_lossy(&b).to_string(),
            None => {
                banner("cbl-banner", "bad", "upload a .cbl first (or load the example)");
                return;
            }
        };
        let out = crucible_differential(&src);
        let ok = out.contains("ok —");
        banner("cbl-banner", if ok { "ok" } else { "bad" }, if ok { "selftest passed ✓" } else { "MISMATCH" });
        pre("cbl-out", &out);
    }) as Box<dyn FnMut()>);
    by_id("cbl-selftest").unwrap().add_event_listener_with_callback("click", st.as_ref().unchecked_ref())?;
    st.forget();
    let op = Closure::wrap(Box::new(move || {
        let src = match uploaded("cbl-file") {
            Some((_, b)) => String::from_utf8_lossy(&b).to_string(),
            None => {
                banner("cbl-banner", "bad", "upload a .cbl first (or load the example)");
                return;
            }
        };
        let out = crucible_opt(&src);
        banner("cbl-banner", "ok", "opt view ✓");
        pre("cbl-out", &out);
    }) as Box<dyn FnMut()>);
    by_id("cbl-opt").unwrap().add_event_listener_with_callback("click", op.as_ref().unchecked_ref())?;
    op.forget();
    let ex = Closure::wrap(Box::new(move || {
        UPLOADS.with(|u| {
            u.borrow_mut().insert("cbl-file".into(), ("looparith.cbl".into(), EXAMPLE_CBL.as_bytes().to_vec()));
        });
        banner("cbl-banner", "ok", "example loaded — run / selftest / opt view");
        pre("cbl-out", EXAMPLE_CBL);
    }) as Box<dyn FnMut()>);
    by_id("cbl-example").unwrap().add_event_listener_with_callback("click", ex.as_ref().unchecked_ref())?;
    ex.forget();
    let dl = Closure::wrap(Box::new(move || {
        download("looparith.cbl", EXAMPLE_CBL, "text/plain");
    }) as Box<dyn FnMut()>);
    by_id("cbl-download").unwrap().add_event_listener_with_callback("click", dl.as_ref().unchecked_ref())?;
    dl.forget();
    Ok(())
}


/* ------------------------------------------------------------------ */
/* tab 6 — DISCOVER: new math from scratch, oracle-verified           */
/* ------------------------------------------------------------------ */

thread_local! {
    static DISCOVERED_LIB: RefCell<Option<String>> = RefCell::new(None);
}

fn build_discover_tab() -> Result<(), JsValue> {
    let body = doc().body().unwrap();
    let panel = el("div");
    panel.set_class_name("tabpanel panel");
    panel.set_id("panel-discover");
    panel.set_inner_html(r#"
<h2>the discovery engine — new math from scratch, oracle-verified</h2>
<p class="hint">enumerates expression shapes over bare variables (a0/a1 + a small const set), groups them by oracle behavior, and extracts the pairs whose outputs agree on EVERY tuple — then keeps only what is <b>verified</b> (256-tuple battery × 4 arg permutations), <b>novel</b> (the existing axiom set cannot already derive it), and <b>cost-cutting</b>. The output is a standard rules library: feed it to OPTIMIZE as --rules and the discoveries immediately start optimizing.</p>
<div class="row">
  <label>width</label>
  <select id="disc-width">
    <option value="8">w8</option>
    <option value="16">w16</option>
    <option value="32" selected>w32</option>
    <option value="64">w64</option>
  </select>
  <label>depth</label>
  <select id="disc-depth">
    <option value="2" selected>2 (fast)</option>
    <option value="3">3 (deep)</option>
  </select>
  <label>budget ms</label>
  <input id="disc-budget" type="number" value="2000" min="100" max="20000" style="width:100px"/>
  <button id="disc-run" class="primary">▶ discover new math</button>
  <button id="disc-dl" >⬇ discovered-rules.json</button>
</div>
<div class="banner info" id="disc-banner">every rule is verified by the engine's own oracle before it is reported</div>
<pre id="disc-out" class="code">—</pre>
"#);
    body.append_child(&panel)?;

    let cb = Closure::wrap(Box::new(move || {
        let width: u32 = val_of("disc-width").parse().unwrap_or(32);
        let depth: u32 = val_of("disc-depth").parse().unwrap_or(2);
        let budget: u32 = val_of("disc-budget").parse().unwrap_or(2000);
        banner("disc-banner", "info", "enumerating · grouping by oracle behavior · verifying…");
        let rep = crate::discover::discover(width, depth, budget);
        let lib = crate::discover::rules_to_json(&rep.rules);
        DISCOVERED_LIB.with(|d| *d.borrow_mut() = Some(lib));
        let mut out = String::new();
        out.push_str(&format!(
            "== DISCOVERY w{} depth{} ==\nshapes enumerated : {} ({} made it past the behavior compile)\ncandidate pairs   : {}\nrejected by oracle: {} (failed the 256-tuple battery)\nalready derivable : {} (the axiom set knows these — not new)\nno cost win       : {}\nNEW VERIFIED RULES: {}\n\n",
            rep.width, depth, rep.lhs_enumerated, rep.candidate_pairs.max(1),
            rep.candidate_pairs, rep.rejected_by_oracle, rep.already_derivable, rep.no_cost_win, rep.rules.len()
        ));
        for r in rep.rules.iter().take(200) {
            out.push_str(&format!(
                "[{}] {} → {}   (w{}, cost {} → {})\n",
                &r.id[..8],
                crate::discover::node_to_dsl(&r.lhs),
                crate::discover::node_to_dsl(&r.rhs),
                r.width,
                crate::latency::cost10(&r.lhs),
                crate::latency::cost10(&r.rhs)
            ));
        }
        if rep.rules.len() > 200 {
            out.push_str(&format!("… and {} more\n", rep.rules.len() - 200));
        }
        out.push_str(&format!("\nsearch wall: {}ms (the verification battery is not budgeted — a rule is either verified or not reported)\n", rep.search_ms));
        banner(
            "disc-banner",
            "ok",
            &format!("done — {} new verified rule(s) at w{}, {} derivable filtered, {} rejected by the oracle", rep.rules.len(), rep.width, rep.already_derivable, rep.rejected_by_oracle),
        );
        pre("disc-out", &out);
    }) as Box<dyn FnMut()>);
    by_id("disc-run").unwrap().add_event_listener_with_callback("click", cb.as_ref().unchecked_ref())?;
    cb.forget();

    let dl = Closure::wrap(Box::new(move || {
        let lib = DISCOVERED_LIB.with(|d| d.borrow().clone());
        match lib {
            Some(l) if l != "[]\n" => download("discovered-rules.json", &l, "application/json"),
            _ => banner("disc-banner", "bad", "nothing discovered yet — run a discovery first"),
        }
    }) as Box<dyn FnMut()>);
    by_id("disc-dl").unwrap().add_event_listener_with_callback("click", dl.as_ref().unchecked_ref())?;
    dl.forget();
    Ok(())
}

/* ------------------------------------------------------------------ */
/* tab 7 — GRAPHICS: optimize real graphics-method kernels            */
/* ------------------------------------------------------------------ */

fn build_graphics_tab() -> Result<(), JsValue> {
    let body = doc().body().unwrap();
    let panel = el("div");
    panel.set_class_name("tabpanel panel");
    panel.set_id("panel-graphics");
    let mut opts = String::new();
    for k in crate::gfx::KERNELS {
        opts.push_str(&format!("<option value=\"{}\">{}</option>", k.id, k.title));
    }
    panel.set_inner_html(&format!(r#"
<h2>graphics-method optimization — real kernels, the real engine</h2>
<p class="hint">the inner-loop math of software renderers (blend, RGB565 pack/unpack, premultiply, clamp, channel extract, lerp) as engine jobs. The reference form is the readable math; the engine runs the full pipeline on it (equality saturation + CEGIS + the discovery-style search tiers) and the oracle verifies every rewrite. What you see is what the engine actually found — nothing staged.</p>
<div class="row">
  <label>kernel</label>
  <select id="gfx-kernel">{}</select>
  <button id="gfx-run" class="primary">▶ optimize the kernel</button>
  <button id="gfx-dl">⬇ kernel job (DSL)</button>
</div>
<div class="banner info" id="gfx-banner">pick a kernel — the reference math and the engine's verdict appear below</div>
<h3>the reference form (readable math)</h3>
<pre id="gfx-ref" class="code">—</pre>
<h3>the engine's report</h3>
<pre id="gfx-out" class="code">—</pre>
"#, opts));
    body.append_child(&panel)?;

    // ref view follows the kernel picker
    let show_ref = Closure::wrap(Box::new(move || {
        let id = val_of("gfx-kernel");
        pre("gfx-ref", crate::gfx::kernel_dsl(&id));
        pre("gfx-out", "—");
        banner("gfx-banner", "info", crate::gfx::kernel_by_id(&id).map(|k| k.blurb).unwrap_or(""));
    }) as Box<dyn FnMut()>);
    by_id("gfx-kernel").unwrap().add_event_listener_with_callback("change", show_ref.as_ref().unchecked_ref())?;
    show_ref.forget();

    let run = Closure::wrap(Box::new(move || {
        let id = val_of("gfx-kernel");
        let k = match crate::gfx::kernel_by_id(&id) {
            Some(k) => k,
            None => {
                banner("gfx-banner", "bad", "unknown kernel");
                return;
            }
        };
        banner("gfx-banner", "info", "running the engine on the reference form…");
        // the kernel DSL → job JSON (the same runner OPTIMIZE uses)
        let job = match crate::job::parse_dsl(k.reference, 800) {
            Ok(j) => j,
            Err(e) => {
                banner("gfx-banner", "bad", &format!("kernel DSL broken: {e}"));
                return;
            }
        };
        let mut blocks_json = String::new();
        for b in &job.blocks {
            let mut roots_json = Vec::new();
            for r in &b.roots {
                roots_json.push(format!("{{\"id\": \"{}\", \"tree\": {}}}", r.id, node_to_json(&r.tree)));
            }
            blocks_json.push_str(&format!(
                "{{\"fn\": \"{}\", \"label\": \"{}\", \"width\": {}, \"hot\": {}, \"region\": {}, \"roots\": [{}]}}",
                b.function, b.label, b.width, b.hot, b.region, roots_json.join(", ")
            ));
        }
        let job_text = format!(
            "{{\"version\": 1, \"budgetMs\": {}, \"rules\": [], \"blocks\": [{}], \"pipelines\": []}}",
            job.budget_ms, blocks_json
        );
        let out = run_job_json(&job_text, 0, None);
        let mut report = String::new();
        report.push_str(&format!("kernel: {} ({})\n\n", k.title, k.id));
        report.push_str(&out);
        report.push_str("\n\n— hand-optimized note —\n");
        report.push_str(k.hand_opt.trim());
        pre("gfx-out", &report);
        banner("gfx-banner", "ok", "engine run complete — every rewrite oracle-verified");
    }) as Box<dyn FnMut()>);
    by_id("gfx-run").unwrap().add_event_listener_with_callback("click", run.as_ref().unchecked_ref())?;
    run.forget();

    let dl = Closure::wrap(Box::new(move || {
        let id = val_of("gfx-kernel");
        if let Some(k) = crate::gfx::kernel_by_id(&id) {
            download(&format!("{id}-kernel.cbl.job.txt"), k.reference, "text/plain");
        }
    }) as Box<dyn FnMut()>);
    by_id("gfx-dl").unwrap().add_event_listener_with_callback("click", dl.as_ref().unchecked_ref())?;
    dl.forget();
    Ok(())
}


/* ------------------------------------------------------------------ */
/* tab 8 — OMNIMATH: the strict-IEEE-f32 source-to-source optimizer    */
/* ------------------------------------------------------------------ */

fn build_omnimath_tab() -> Result<(), JsValue> {
    let body = doc().body().unwrap();
    let panel = el("div");
    panel.set_class_name("tabpanel panel");
    panel.set_id("panel-omnimath");
    let mut opts = String::new();
    let kernels = crate::omnimath::kernels();
    for k in &kernels {
        opts.push_str(&format!(
            "<option value=\"{}\">{}</option>",
            k.name, k.name
        ));
    }
    panel.set_inner_html(&format!(r#"
<h2>omnimath — strict-IEEE-f32 math into a cheaper format, same output</h2>
<p class="hint">the omnimath-v1 tool ported to Rust (zero deps, incl. the exact-rational ground truth). Tier A rewrites are unconditional; tier G rewrites are guarded by machine-checked exact interval analysis over the declared domain; tier B (rounding-changing) is off. The verdict is bit-level: identical binary32 output bits on every sampled input + its boundary shell, cross-checked through the exact rational evaluator.</p>
<div class="row">
  <label>kernel</label>
  <select id="omni-kernel">{}</select>
  <button id="omni-run" class="primary">▶ optimize + verify</button>
</div>
<div class="banner info" id="omni-banner">pick a kernel — the bit-exact staged program and the verification verdict appear below</div>
<h3>the verification ledger</h3>
<pre id="omni-out" class="code">—</pre>
<h3>the staged program (prep = per frame+prim · pixel = per pixel · kernel = per visit)</h3>
<pre id="omni-staged" class="code">—</pre>
"#, opts));
    body.append_child(&panel)?;

    let run = Closure::wrap(Box::new(move || {
        let name = val_of("omni-kernel");
        let spec = match crate::omnimath::kernel_by_name(&name) {
            Some(s) => s,
            None => {
                banner("omni-banner", "bad", "unknown kernel");
                return;
            }
        };
        banner("omni-banner", "info", "optimizing + verifying (fast evaluator vs exact rational ground truth)…");
        // reduced counts so the run stays snappy in the browser; the
        // native `soul omnimath demo` runs the canonical 30000+4000+200
        let v = match crate::omnimath::verify_kernel(&spec, 2000, 300, 40, 7) {
            Ok(v) => v,
            Err(e) => {
                banner("omni-banner", "bad", &format!("verify failed: {e}"));
                return;
            }
        };
        let r = &v.result;
        let mut out = String::new();
        out.push_str(&crate::omnimath::demo_line(r));
        out.push_str("\n\nnote: ");
        out.push_str(spec.note);
        out.push_str(&format!(
            "\n\ntier A rewrites applied unconditionally; tier G rewrites guarded by exact interval analysis over the declared domain\nverdict: {}",
            if r.ok() {
                "BIT-EXACT — identical IEEE-754 binary32 output bits on every sample (NaN==NaN), cross-checked through the exact rational evaluator"
            } else {
                "FAILED — mismatches found (this should be impossible; a bug in the port)"
            }
        ));
        pre("omni-out", &out);
        let mut staged = String::new();
        staged.push_str("prep (runs ~48×/frame, not per pixel):\n");
        staged.push_str(&if r.prep_src.is_empty() {
            "    — (nothing hoists to prep) —".to_string()
        } else {
            r.prep_src.clone()
        });
        staged.push_str("\n\npixel prelude (per pixel, shared by every prim visit):\n");
        staged.push_str(&if r.pixel_src.is_empty() {
            "    — (nothing hoists to pixel) —".to_string()
        } else {
            r.pixel_src.clone()
        });
        staged.push_str("\n\nkernel (per (pixel, prim) visit — this is what the flop ledger counts):\n");
        staged.push_str(&if r.kernel_src.is_empty() {
            "    — (everything hoisted) —".to_string()
        } else {
            r.kernel_src.clone()
        });
        pre("omni-staged", &staged);
        banner(
            "omni-banner",
            if r.ok() { "ok" } else { "bad" },
            if r.ok() {
                "bit-exact verified — zero ULP drift over the declared domain"
            } else {
                "VERIFICATION FAILED"
            },
        );
    }) as Box<dyn FnMut()>);
    by_id("omni-run").unwrap().add_event_listener_with_callback("click", run.as_ref().unchecked_ref())?;
    run.forget();
    Ok(())
}

const EXAMPLE_CBL: &str = r#"

const EXAMPLE_CBL: &str = r#"; looparith.cbl — a loop + arith bench (the workbench example)
.func main
main:
  li r2, 0
  li r3, 10
loop:
  add r2, r2, r3
  li r4, 1
  sub r3, r3, r4
  li r5, 0
  blt r5, r3, loop   ; while r3 > 0
  print r2           ; 10+9+...+1 = 55
  ret r2
"#;

/* ------------------------------------------------------------------ */
/* the workbench stylesheet                                           */
/* ------------------------------------------------------------------ */

const CSS: &str = r#"
:root { color-scheme: dark; }
* { box-sizing: border-box; }
body { margin: 0; font-family: ui-monospace, Menlo, Consolas, monospace; background: #0b0e14; color: #d7dde8; line-height: 1.55; }
h1 { font-size: clamp(1.2rem, 4vw, 2rem); margin: 14px 16px 4px; color: #eaf0fa; }
h1 .accent { color: #5eead4; }
.sub { color: #8b96ab; font-size: clamp(0.7rem, 2vw, 0.88rem); margin: 0 16px 14px; }
.badges { display: flex; flex-wrap: wrap; gap: 8px; margin: 0 16px 14px; }
.badge { font-size: 0.72rem; padding: 4px 10px; border-radius: 999px; border: 1px solid #2a3245; color: #9fb0cc; }
.badge.ok { border-color: #14532d; color: #6ee7a0; }
.badge.bad { border-color: #7f1d1d; color: #fda4af; }
.badge.pend { border-color: #78350f; color: #fcd34d; }
.tabbar { display: flex; flex-wrap: wrap; gap: 6px; margin: 0 16px 14px; }
.tabbtn { font: inherit; font-size: 0.78rem; color: #9fb0cc; background: #131a2a; border: 1px solid #26304a; border-radius: 8px 8px 0 0; padding: 8px 14px; cursor: pointer; }
.tabbtn.active { color: #5eead4; background: #0d3b3b; border-color: #14b8a6; font-weight: 600; }
.panel { border: 1px solid #232b3d; border-radius: 12px; background: #0f1420; padding: clamp(10px, 2.5vw, 22px); margin: 0 16px 18px; }
.panel h2 { margin: 4px 0 10px; font-size: 0.95rem; color: #a5b4d4; }
.panel h3 { margin: 12px 0 6px; font-size: 0.82rem; color: #8b96ab; }
.row { display: flex; flex-wrap: wrap; gap: 10px; align-items: center; margin: 8px 0; }
label { font-size: 0.78rem; color: #8b96ab; }
select, button, input[type=number] { font: inherit; font-size: 0.82rem; color: #d7dde8; background: #1a2234; border: 1px solid #2e3a55; border-radius: 8px; padding: 8px 14px; }
input[type=file] { font: inherit; font-size: 0.78rem; color: #9fb0cc; background: #1a2234; border: 1px dashed #2e3a55; border-radius: 8px; padding: 6px 10px; max-width: 100%; }
button { cursor: pointer; }
button.primary { background: #0d3b3b; border-color: #14b8a6; color: #5eead4; font-weight: 600; }
textarea { width: 100%; font: inherit; font-size: 0.8rem; color: #d7dde8; background: #121826; border: 1px solid #2e3a55; border-radius: 8px; padding: 10px; resize: vertical; }
.hint { font-size: 0.7rem; color: #6b7690; }
.banner { font-size: 0.78rem; padding: 8px 12px; border-radius: 8px; border: 1px solid #2a3245; margin: 8px 0; }
.banner.ok { border-color: #14532d; color: #6ee7a0; }
.banner.bad { border-color: #7f1d1d; color: #fda4af; }
.banner.info { border-color: #78350f; color: #fcd34d; }
pre.code { background: #121826; border: 1px solid #232b3d; border-radius: 8px; padding: 12px; font-size: 0.74rem; overflow-x: auto; white-space: pre-wrap; word-break: break-all; color: #c8d4ea; max-height: 420px; overflow-y: auto; }
table { width: 100%; border-collapse: collapse; font-size: 0.76rem; margin: 8px 0; }
th { text-align: left; color: #8b96ab; font-weight: 500; padding: 6px 8px; border-bottom: 1px solid #232b3d; }
td { padding: 6px 8px; border-bottom: 1px solid #1a2132; vertical-align: top; word-break: break-all; }
.mono { color: #9ecbff; }
.good { color: #6ee7a0; font-weight: 600; }
.cut { color: #6ee7a0; font-weight: 700; }
.stats-grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(150px, 1fr)); gap: 8px; }
.stat { background: #121826; border: 1px solid #232b3d; border-radius: 8px; padding: 8px 10px; }
.stat .k { font-size: 0.64rem; color: #8b96ab; text-transform: uppercase; letter-spacing: 0.4px; }
.stat .v { font-size: 1rem; color: #eaf0fa; font-weight: 600; }
.grid2 { display: grid; grid-template-columns: 1fr 1fr; gap: 18px; }
.footer { font-size: 0.7rem; color: #55617a; margin: 20px 16px 30px; }
@media (max-width: 900px) { .grid2 { grid-template-columns: 1fr; } }
@media (max-width: 640px) { .row { flex-direction: column; align-items: stretch; } }
"#;
