// HTML + CSS extraction for the A12.4 Turbo Rush cart (Rust front end only).
// Builds the static DOM tree, supported CSS rules and per-element inline
// fallbacks that the runtime overlay renderer consumes.

#[derive(Clone, Debug)]
pub struct DomNode {
    pub key: String,
    pub tag: String,
    pub id_attr: String,
    pub cls: String,
    pub style_attr: String,
    pub placeholder: String,
    pub ws_gap: bool,
    pub parent: Option<usize>,
    pub children: Vec<usize>,
    pub text: String,
}

pub struct DomPage {
    pub nodes: Vec<DomNode>,
    pub css_rules: Vec<(String, String)>,
    pub final_styles: Vec<String>,
}

fn decode_entities(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = String::new();
    let mut i = 0usize;
    while i < b.len() {
        if b[i] == b'&' {
            if let Some(semi) = s[i..].find(';') {
                let ent = &s[i + 1..i + semi];
                let rep: Option<String> = if let Some(rest) = ent.strip_prefix("#x").or_else(|| ent.strip_prefix("#X")) {
                    u32::from_str_radix(rest, 16).ok().and_then(char::from_u32).map(|c| c.to_string())
                } else if let Some(rest) = ent.strip_prefix('#') {
                    rest.parse::<u32>().ok().and_then(char::from_u32).map(|c| c.to_string())
                } else {
                    match ent {
                        "amp" => Some("&".into()), "lt" => Some("<".into()), "gt" => Some(">".into()),
                        "quot" => Some("\"".into()), "apos" => Some("'".into()), "nbsp" => Some("\u{a0}".into()),
                        _ => None,
                    }
                };
                if let Some(r) = rep {
                    out.push_str(&r);
                    i += semi + 1;
                    continue;
                }
            }
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

fn parse_attrs(s: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let b = s.as_bytes();
    let mut i = 0usize;
    while i < b.len() {
        while i < b.len() && (b[i].is_ascii_whitespace() || b[i] == b'/') { i += 1; }
        if i >= b.len() { break; }
        let ns = i;
        while i < b.len() && !b[i].is_ascii_whitespace() && !matches!(b[i], b'=' | b'<' | b'>' | b'"' | b'\'' | b'`' | b'/') { i += 1; }
        if i == ns { i += 1; continue; }
        let name = s[ns..i].to_ascii_lowercase();
        while i < b.len() && b[i].is_ascii_whitespace() { i += 1; }
        let mut val = String::new();
        if i < b.len() && b[i] == b'=' {
            i += 1;
            while i < b.len() && b[i].is_ascii_whitespace() { i += 1; }
            if i < b.len() && (b[i] == b'"' || b[i] == b'\'') {
                let q = b[i]; i += 1;
                let vs = i;
                while i < b.len() && b[i] != q { i += 1; }
                val = s[vs..i.min(b.len())].to_string();
                if i < b.len() { i += 1; }
            } else {
                let vs = i;
                while i < b.len() && !b[i].is_ascii_whitespace() && b[i] != b'>' { i += 1; }
                val = s[vs..i].to_string();
            }
        }
        out.push((name, decode_entities(&val)));
    }
    out
}

fn attr_get(attrs: &[(String, String)], k: &str) -> Option<String> {
    attrs.iter().find(|(n, _)| n == k).map(|(_, v)| v.clone())
}

fn find_ci(hay: &str, pat: &str, from: usize) -> Option<usize> {
    let hb = hay.as_bytes(); let pb = pat.as_bytes();
    if pb.is_empty() || from >= hb.len() { return None; }
    let mut i = from;
    while i + pb.len() <= hb.len() {
        let mut ok = true;
        for j in 0..pb.len() { if hb[i + j].to_ascii_lowercase() != pb[j].to_ascii_lowercase() { ok = false; break; } }
        if ok { return Some(i); }
        i += 1;
    }
    None
}

fn extract_tag_bodies(html: &str, tag: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    let open = format!("<{}", tag);
    let close = format!("</{}", tag);
    while let Some(lt) = find_ci(html, &open, pos) {
        let after = html[lt + open.len()..].chars().next();
        if let Some(c) = after { if !(c.is_ascii_whitespace() || c == '>') { pos = lt + open.len(); continue; } }
        let gt = match html[lt..].find('>') { Some(x) => lt + x, None => break };
        if let Some(cl) = find_ci(html, &close, gt + 1) {
            out.push(html[gt + 1..cl].to_string());
            let end = match html[cl..].find('>') { Some(x) => cl + x + 1, None => html.len() };
            pos = end;
        } else { break; }
    }
    out
}

fn strip_blocks(html: &str, tag: &str) -> String {
    let mut out = String::new();
    let mut pos = 0usize;
    let open = format!("<{}", tag);
    let close = format!("</{}", tag);
    while let Some(lt) = find_ci(html, &open, pos) {
        let after = html[lt + open.len()..].chars().next();
        if let Some(c) = after { if !(c.is_ascii_whitespace() || c == '>') { out.push_str(&html[pos..lt + open.len()]); pos = lt + open.len(); continue; } }
        let gt = match html[lt..].find('>') { Some(x) => lt + x, None => break };
        out.push_str(&html[pos..lt]);
        if let Some(cl) = find_ci(html, &close, gt + 1) {
            let end = match html[cl..].find('>') { Some(x) => cl + x + 1, None => html.len() };
            pos = end;
        } else { pos = html.len(); break; }
    }
    out.push_str(&html[pos..]);
    out
}

fn strip_comments(html: &str) -> String {
    let mut out = String::new();
    let mut pos = 0usize;
    while let Some(lt) = html[pos..].find("<!--") {
        let at = pos + lt;
        out.push_str(&html[pos..at]);
        if let Some(e) = html[at + 4..].find("-->") { pos = at + 4 + e + 3; } else { pos = html.len(); break; }
    }
    out.push_str(&html[pos..]);
    out
}

fn is_void(tag: &str) -> bool {
    matches!(tag, "area" | "base" | "br" | "col" | "embed" | "hr" | "img" | "input" | "link" | "meta" | "param" | "source" | "track" | "wbr")
}

fn normalize_text(parts: &str, has_children: bool) -> String {
    let raw = parts.to_string();
    if raw.chars().all(|c| c.is_whitespace()) { return String::new(); }
    if !has_children || !raw.contains('\n') {
        return raw.split_whitespace().collect::<Vec<_>>().join(" ");
    }
    let raw = raw.replace('\r', "");
    let lines: Vec<String> = raw.split('\n').map(|l| l.split_whitespace().collect::<Vec<_>>().join(" ")).collect();
    let out_lines: Vec<String> = lines.into_iter().map(|l| l.trim().to_string()).collect();
    // collapse consecutive empty lines
    let mut res = String::new();
    let mut prev_nl = false;
    for l in out_lines {
        if l.is_empty() {
            if !prev_nl { res.push('\n'); prev_nl = true; }
        } else {
            if !res.is_empty() && !res.ends_with('\n') { res.push('\n'); }
            res.push_str(&l);
            prev_nl = false;
        }
    }
    res.trim().to_string()
}

fn parse_body(body_html: &str, body_attrs: Vec<(String, String)>, nodes: &mut Vec<DomNode>) {
    let body_id = attr_get(&body_attrs, "id").unwrap_or_else(|| "\u{1}body".into());
    let body_cls = attr_get(&body_attrs, "class").unwrap_or_default();
    let body_style = attr_get(&body_attrs, "style").unwrap_or_default();
    nodes.push(DomNode { key: body_id, tag: "body".into(), id_attr: attr_get(&body_attrs, "id").unwrap_or_default(), cls: body_cls, style_attr: body_style, placeholder: String::new(), ws_gap: false, parent: None, children: vec![], text: String::new() });
    let mut stack: Vec<usize> = vec![0];
    let mut seq = 0usize;
    let mut i = 0usize;
    let b = body_html.as_bytes();
    let mut raw_text: Vec<String> = vec![String::new()];
    while i < b.len() {
        let lt = match body_html[i..].find('<') { Some(x) => i + x, None => {
            raw_text[stack.last().copied().unwrap_or(0)].push_str(&decode_entities(&body_html[i..]));
            break;
        } };
        if lt > i {
            raw_text[stack.last().copied().unwrap_or(0)].push_str(&decode_entities(&body_html[i..lt]));
        }
        if body_html[lt..].starts_with("<!--") {
            i = match body_html[lt + 4..].find("-->") { Some(e) => lt + 4 + e + 3, None => body_html.len() };
            continue;
        }
        let gt = match body_html[lt + 1..].find('>') { Some(x) => lt + 1 + x, None => break };
        let mut inner = body_html[lt + 1..gt].trim().to_string();
        i = gt + 1;
        if inner.is_empty() || inner.starts_with('!') { continue; }
        if inner.starts_with('/') {
            let name = inner[1..].trim().split_whitespace().next().unwrap_or("").to_ascii_lowercase();
            for k in (1..stack.len()).rev() {
                if nodes[stack[k]].tag == name { stack.truncate(k); break; }
            }
            continue;
        }
        let self_close = inner.ends_with('/');
        if self_close { inner.pop(); inner = inner.trim_end().to_string(); }
        let tag_end = inner.find(|c: char| c.is_whitespace() || c == '/').unwrap_or(inner.len());
        let tag = inner[..tag_end].to_ascii_lowercase();
        if tag.is_empty() || !tag.chars().next().unwrap().is_ascii_alphabetic() { continue; }
        let attrs = parse_attrs(&inner[tag_end..]);
        let parent = *stack.last().unwrap();
        if tag == "br" {
            raw_text[parent].push('\n');
            continue;
        }
        let real_id = attr_get(&attrs, "id");
        let key = match &real_id { Some(v) => v.clone(), None => { let k = format!("\u{1}n{}", seq); seq += 1; k } };
        let cls = attr_get(&attrs, "class").unwrap_or_default();
        let style_attr = attr_get(&attrs, "style").unwrap_or_default();
        let placeholder = attr_get(&attrs, "placeholder").unwrap_or_default();
        let idx = nodes.len();
        nodes.push(DomNode { key, tag: tag.clone(), id_attr: real_id.unwrap_or_default(), cls, style_attr, placeholder, ws_gap: false, parent: Some(parent), children: vec![], text: String::new() });
        nodes[parent].children.push(idx);
        raw_text.push(String::new());
        if !self_close && !is_void(&tag) { stack.push(idx); }
    }
    for (idx, s) in raw_text.iter().enumerate() {
        if idx < nodes.len() {
            let has_ch = !nodes[idx].children.is_empty();
            if has_ch && s.chars().any(|c| c.is_whitespace()) { nodes[idx].ws_gap = true; }
            nodes[idx].text = normalize_text(s, has_ch);
        }
    }
}

fn split_top(s: &str, sep: char) -> Vec<String> {
    let mut out = Vec::new();
    let mut depth = 0i32;
    let mut q: Option<char> = None;
    let mut cur = String::new();
    let chars: Vec<char> = s.chars().collect();
    let mut prev = '\0';
    for &c in &chars {
        if let Some(qq) = q {
            cur.push(c);
            if c == qq && prev != '\\' { q = None; }
            prev = c;
            continue;
        }
        if c == '"' || c == '\'' { q = Some(c); cur.push(c); prev = c; continue; }
        if c == '(' { depth += 1; }
        else if c == ')' { depth -= 1; }
        if c == sep && depth == 0 {
            out.push(std::mem::take(&mut cur));
        } else { cur.push(c); }
        prev = c;
    }
    if !cur.trim().is_empty() || !out.is_empty() { out.push(cur); }
    out
}

struct RawRule { sel: String, decl: String, order: usize }

fn parse_css_rules(css_in: &str) -> Vec<RawRule> {
    let mut css = String::new();
    let mut pos = 0usize;
    while let Some(a) = css_in[pos..].find("/*") {
        let at = pos + a;
        css.push_str(&css_in[pos..at]);
        if let Some(e) = css_in[at + 2..].find("*/") { pos = at + 2 + e + 2; } else { pos = css_in.len(); break; }
    }
    css.push_str(&css_in[pos..]);
    let c: Vec<char> = css.chars().collect();
    let mut rules = Vec::new();
    let mut i = 0usize;
    let mut order = 0usize;
    let n = c.len();
    while i < n {
        while i < n && c[i].is_whitespace() { i += 1; }
        if i >= n { break; }
        if c[i] == '@' {
            let mut j = i;
            while j < n && c[j] != '{' && c[j] != ';' { j += 1; }
            if j < n && c[j] == ';' { i = j + 1; continue; }
            if j < n && c[j] == '{' {
                let mut depth = 0i32; let mut q: Option<char> = None; let mut prev = '\0';
                let mut k = j;
                while k < n {
                    let ch = c[k];
                    if let Some(qq) = q { if ch == qq && prev != '\\' { q = None; } prev = ch; k += 1; continue; }
                    if ch == '"' || ch == '\'' { q = Some(ch); prev = ch; k += 1; continue; }
                    if ch == '{' { depth += 1; } else if ch == '}' { depth -= 1; if depth == 0 { k += 1; break; } }
                    prev = ch; k += 1;
                }
                i = k; continue;
            }
            break;
        }
        let mut brace = i; let mut q: Option<char> = None; let mut paren = 0i32; let mut prev = '\0';
        while brace < n {
            let ch = c[brace];
            if let Some(qq) = q { if ch == qq && prev != '\\' { q = None; } prev = ch; brace += 1; continue; }
            if ch == '"' || ch == '\'' { q = Some(ch); prev = ch; brace += 1; continue; }
            if ch == '(' { paren += 1; } else if ch == ')' { paren -= 1; }
            else if ch == '{' && paren == 0 { break; }
            prev = ch; brace += 1;
        }
        if brace >= n { break; }
        let sel_text: String = c[i..brace].iter().collect();
        let sel_text = sel_text.trim().to_string();
        let mut end = brace + 1; let mut depth = 1i32; let mut q2: Option<char> = None; let mut prev2 = '\0';
        while end < n && depth > 0 {
            let ch = c[end];
            if let Some(qq) = q2 { if ch == qq && prev2 != '\\' { q2 = None; } prev2 = ch; end += 1; continue; }
            if ch == '"' || ch == '\'' { q2 = Some(ch); prev2 = ch; end += 1; continue; }
            if ch == '{' { depth += 1; } else if ch == '}' { depth -= 1; }
            prev2 = ch; end += 1;
        }
        let decl_end = if end > 0 { end - 1 } else { 0 };
        let decls: String = c[brace + 1..decl_end.min(n)].iter().collect();
        let decls = decls.trim().to_string();
        i = end;
        if sel_text.is_empty() || decls.is_empty() { continue; }
        for sel in split_top(&sel_text, ',') {
            let st = sel.trim().to_string();
            if st.is_empty() { continue; }
            rules.push(RawRule { sel: st, decl: decls.clone(), order });
            order += 1;
        }
    }
    rules
}

#[derive(Clone)]
struct Decl { prop: String, val: String, important: bool }

fn parse_decls(text: &str) -> Vec<Decl> {
    let mut out = Vec::new();
    for part in split_top(text, ';') {
        let k = match part.find(':') { Some(x) => x, None => continue };
        let prop = part[..k].trim().to_ascii_lowercase();
        let mut val = part[k + 1..].trim().to_string();
        if prop.is_empty() || val.is_empty() { continue; }
        let low = val.to_ascii_lowercase();
        let important = low.trim_end().ends_with("!important");
        if important {
            if let Some(p) = low.rfind("!important") { val = val[..p].trim().to_string(); }
        }
        out.push(Decl { prop, val, important });
    }
    out
}

fn render_prop(prop: &str) -> bool {
    matches!(prop,
        "position" | "inset" | "top" | "left" | "right" | "bottom" | "width" | "height" | "min-width" | "max-width" | "min-height" | "max-height" |
        "padding" | "padding-top" | "padding-right" | "padding-bottom" | "padding-left" | "margin" | "margin-top" | "margin-right" | "margin-bottom" | "margin-left" |
        "display" | "flex-direction" | "flex-wrap" | "align-items" | "justify-content" | "gap" | "row-gap" | "column-gap" | "font-family" | "font-size" | "font-weight" |
        "line-height" | "letter-spacing" | "font-style" | "box-sizing" | "color" | "background" | "background-color" | "background-image" | "border" | "border-color" | "border-width" | "border-style" |
        "border-radius" | "border-top" | "border-right" | "border-bottom" | "border-left" | "border-top-left-radius" | "border-top-right-radius" |
        "border-bottom-left-radius" | "border-bottom-right-radius" | "grid-template-columns" | "grid-template-rows" | "align-self" | "align-content" | "text-align" | "text-shadow" | "transform" | "transform-origin" | "opacity" | "z-index" |
        "overflow" | "overflow-x" | "overflow-y" | "overscroll-behavior" | "pointer-events" | "touch-action" | "user-select" | "cursor" | "white-space" | "visibility" | "box-shadow" | "flex" | "flex-grow" | "flex-shrink" | "flex-basis" | "text-transform" | "text-decoration")
}

fn css_prop_relevant(prop: &str) -> bool {
    !prop.is_empty() && !prop.starts_with("--") && !prop.starts_with('-') && render_prop(prop)
}

fn valid_compound(tok: &str) -> bool {
    let b: Vec<char> = tok.chars().collect();
    let mut i = 0usize;
    if i < b.len() && b[i] == '*' { i += 1; }
    else if i < b.len() && b[i].is_ascii_alphabetic() {
        i += 1;
        while i < b.len() && (b[i].is_ascii_alphanumeric() || b[i] == '_' || b[i] == '-') { i += 1; }
    }
    while i < b.len() {
        if b[i] != '#' && b[i] != '.' { return false; }
        i += 1;
        let st = i;
        while i < b.len() && (b[i].is_ascii_alphanumeric() || b[i] == '_' || b[i] == '-') { i += 1; }
        if i == st { return false; }
    }
    true
}

fn selector_supported(sel: &str) -> bool {
    if sel.is_empty() { return false; }
    let mut stripped = sel.to_string();
    loop {
        let mut changed = false;
        if let Some(p) = stripped.find(":nth-child(") {
            if let Some(e) = stripped[p + 11..].find(')') { stripped.replace_range(p..p + 11 + e + 1, ""); changed = true; }
        }
        if !changed {
            if let Some(p) = stripped.find(":first-child") { stripped.replace_range(p..p + 12, ""); changed = true; }
        }
        if !changed {
            if let Some(p) = stripped.find(":last-child") { stripped.replace_range(p..p + 11, ""); changed = true; }
        }
        if !changed { break; }
    }
    if stripped.chars().any(|c| matches!(c, ':' | '[' | ']' | '+' | '~' | '(' | ')')) { return false; }
    for tok in stripped.split_whitespace() {
        if tok == ">" { continue; }
        if !valid_compound(tok) { return false; }
    }
    true
}

fn selector_parts(sel: &str) -> Vec<String> {
    let mut parts = Vec::new();
    let mut cur = String::new();
    let ch: Vec<char> = sel.trim().chars().collect();
    let mut i = 0usize;
    while i < ch.len() {
        if ch[i].is_whitespace() {
            if !cur.is_empty() { parts.push(std::mem::take(&mut cur)); }
            i += 1;
            continue;
        }
        if ch[i] == '>' {
            if !cur.is_empty() { parts.push(std::mem::take(&mut cur)); }
            parts.push(">".into());
            i += 1;
            continue;
        }
        cur.push(ch[i]); i += 1;
    }
    if !cur.is_empty() { parts.push(cur); }
    parts
}

#[derive(Default)]
struct Compound { tag: Option<String>, id: Option<String>, classes: Vec<String>, universal: bool }

fn parse_compound(comp: &str) -> Compound {
    let mut out = Compound::default();
    let b: Vec<char> = comp.chars().collect();
    let mut i = 0usize;
    if i < b.len() && (b[i].is_ascii_alphabetic() || b[i] == '*') {
        if b[i] == '*' { out.universal = true; i += 1; }
        else {
            let st = i;
            i += 1;
            while i < b.len() && (b[i].is_ascii_alphanumeric() || b[i] == '_' || b[i] == '-') { i += 1; }
            out.tag = Some(b[st..i].iter().collect::<String>().to_ascii_lowercase());
        }
    }
    while i < b.len() {
        if b[i] == '#' || b[i] == '.' {
            let kind = b[i]; i += 1;
            let st = i;
            while i < b.len() && (b[i].is_ascii_alphanumeric() || b[i] == '_' || b[i] == '-') { i += 1; }
            let name: String = b[st..i].iter().collect();
            if kind == '#' { out.id = Some(name); } else { out.classes.push(name); }
        } else { i += 1; }
    }
    out
}

fn compound_matches(c: &Compound, n: &DomNode) -> bool {
    if let Some(t) = &c.tag { if *t != n.tag { return false; } }
    if let Some(id) = &c.id { if *id != n.id_attr { return false; } }
    let cls: Vec<&str> = n.cls.split_whitespace().collect();
    for cl in &c.classes { if !cls.contains(&cl.as_str()) { return false; } }
    true
}

fn selector_matches(sel: &str, nodes: &[DomNode], idx: usize) -> bool {
    if !selector_supported(sel) { return false; }
    let parts = selector_parts(sel);
    if parts.is_empty() { return false; }
    let mut pi = parts.len() - 1;
    let mut cur = idx;
    if !compound_matches(&parse_compound(&parts[pi]), &nodes[cur]) { return false; }
    while pi > 0 {
        pi -= 1;
        let mut direct = false;
        if parts[pi] == ">" { direct = true; if pi == 0 { return false; } pi -= 1; }
        let comp = parse_compound(&parts[pi]);
        if direct {
            match nodes[cur].parent { Some(p) => { if !compound_matches(&comp, &nodes[p]) { return false; } cur = p; }, None => return false }
        } else {
            let mut p = nodes[cur].parent;
            let mut found: Option<usize> = None;
            while let Some(pi2) = p {
                if compound_matches(&comp, &nodes[pi2]) { found = Some(pi2); break; }
                p = nodes[pi2].parent;
            }
            match found { Some(f) => cur = f, None => return false }
        }
        if pi == 0 { break; }
    }
    true
}

fn selector_specificity(sel: &str) -> i64 {
    let mut a = 0i64; let mut b = 0i64; let mut c = 0i64;
    for tok in selector_parts(sel) {
        if tok == ">" { continue; }
        let ch: Vec<char> = tok.chars().collect();
        let mut i = 0usize;
        let starts_tag = i < ch.len() && ch[i].is_ascii_alphabetic();
        let mut ids = 0; let mut cl = 0;
        while i < ch.len() {
            if ch[i] == '#' { ids += 1; i += 1; while i < ch.len() && (ch[i].is_ascii_alphanumeric() || ch[i] == '_' || ch[i] == '-') { i += 1; } }
            else if ch[i] == '.' { cl += 1; i += 1; while i < ch.len() && (ch[i].is_ascii_alphanumeric() || ch[i] == '_' || ch[i] == '-') { i += 1; } }
            else { i += 1; }
        }
        a += ids; b += cl; if starts_tag { c += 1; }
    }
    a * 10000 + b * 100 + c
}

fn collect_vars(rules: &[RawRule]) -> Vec<(String, String)> {
    let mut vars: Vec<(String, String)> = Vec::new();
    for r in rules {
        if r.sel == ":root" || r.sel == "html" {
            for d in parse_decls(&r.decl) {
                if d.prop.starts_with("--") {
                    if let Some(e) = vars.iter_mut().find(|(k, _)| *k == d.prop) { e.1 = d.val.clone(); }
                    else { vars.push((d.prop.clone(), d.val.clone())); }
                }
            }
        }
    }
    vars
}

fn subst_vars(v: &str, vars: &[(String, String)], depth: u32) -> String {
    if depth > 8 || !v.contains("var(") { return v.to_string(); }
    let mut out = String::new();
    let mut pos = 0usize;
    while let Some(p) = v[pos..].find("var(") {
        let at = pos + p;
        out.push_str(&v[pos..at]);
        let mut end = at + 4;
        let mut dep = 1i32;
        let b = v.as_bytes();
        while end < b.len() && dep > 0 {
            if b[end] == b'(' { dep += 1; } else if b[end] == b')' { dep -= 1; if dep == 0 { break; } }
            end += 1;
        }
        if end >= b.len() { out.push_str(&v[at..]); return out; }
        let inner = &v[at + 4..end];
        let mut parts = inner.splitn(2, ',');
        let name = parts.next().unwrap_or("").trim().to_string();
        let fb = parts.next().map(|s| s.trim().to_string());
        if let Some((_, val)) = vars.iter().find(|(k, _)| *k == name) { out.push_str(val); }
        else if let Some(f) = fb { out.push_str(&f); }
        else { out.push_str(&v[at..end + 1]); }
        pos = end + 1;
    }
    out.push_str(&v[pos..]);
    if depth < 8 && out.contains("var(") { subst_vars(&out, vars, depth + 1) } else { out }
}

fn fmt_num(x: f64) -> String {
    let s = format!("{:.3}", x);
    let mut s = s.trim_end_matches('0').trim_end_matches('.').to_string();
    if s == "-0" { s = "0".into(); }
    s
}

fn simplify_css_val(v: &str) -> String {
    let mut s = v.to_string();
    loop {
        let low = s.to_ascii_lowercase();
        let p = match low.find("env(") { Some(x) => x, None => break };
        let mut end = p + 4; let mut dep = 1i32; let b = s.as_bytes();
        while end < b.len() && dep > 0 { if b[end] == b'(' { dep += 1; } else if b[end] == b')' { dep -= 1; if dep == 0 { end += 1; break; } } end += 1; }
        if end > s.len() { break; }
        s.replace_range(p..end, "0px");
    }
    // fold simple calc() px sums
    for _ in 0..3 {
        let low = s.to_ascii_lowercase();
        let p = match low.find("calc(") { Some(x) => x, None => break };
        let mut end = p + 5; let mut dep = 1i32; let b = s.as_bytes();
        while end < b.len() && dep > 0 { if b[end] == b'(' { dep += 1; } else if b[end] == b')' { dep -= 1; if dep == 0 { break; } } end += 1; }
        if end >= b.len() { break; }
        let body = &s[p + 5..end];
        let chars: Vec<char> = body.chars().collect();
        let mut i = 0usize;
        let mut ok = true;
        let mut total = 0.0f64;
        let mut first = true;
        while i < chars.len() {
            while i < chars.len() && chars[i].is_whitespace() { i += 1; }
            if i >= chars.len() { break; }
            let mut sign = 1.0;
            if chars[i] == '+' || chars[i] == '-' { if chars[i] == '-' { sign = -1.0; } i += 1; first = false; }
            while i < chars.len() && chars[i].is_whitespace() { i += 1; }
            let st = i;
            while i < chars.len() && (chars[i].is_ascii_digit() || chars[i] == '.') { i += 1; }
            if i == st { ok = false; break; }
            let num: f64 = chars[st..i].iter().collect::<String>().parse().unwrap_or(0.0);
            if i + 1 >= chars.len() || chars[i].to_ascii_lowercase() != 'p' || chars[i + 1].to_ascii_lowercase() != 'x' { ok = false; break; }
            i += 2;
            total += sign * num;
            let _ = first;
        }
        if !ok { break; }
        s.replace_range(p..end + 1, &(fmt_num(total) + "px"));
    }
    let fns = ["clamp(", "min(", "max("];
    for _ in 0..4 {
        let mut changed = false;
        for fname in fns {
            let low = s.to_ascii_lowercase();
            let p = match low.find(fname) { Some(x) => x, None => continue };
            let mut end = p + fname.len(); let mut dep = 1i32; let b = s.as_bytes();
            while end < b.len() && dep > 0 { if b[end] == b'(' { dep += 1; } else if b[end] == b')' { dep -= 1; if dep == 0 { break; } } end += 1; }
            if end >= b.len() { continue; }
            let body = &s[p + fname.len()..end];
            let parts: Vec<&str> = body.split(',').map(|x| x.trim()).collect();
            if parts.len() < 2 { continue; }
            let mut nums = Vec::new(); let mut ok = true;
            for part in &parts {
                let t = part.trim().trim_end_matches("px").trim_end_matches("PX");
                match t.parse::<f64>() { Ok(v) => nums.push(v), Err(_) => { ok = false; break; } }
            }
            if !ok { continue; }
            let out = if fname == "clamp(" {
                if nums.len() < 3 { continue; }
                nums[0].max(nums[1]).min(nums[2])
            } else if fname == "min(" { nums.iter().cloned().fold(f64::INFINITY, f64::min) }
            else { nums.iter().cloned().fold(f64::NEG_INFINITY, f64::max) };
            s.replace_range(p..end + 1, &(fmt_num(out) + "px"));
            changed = true;
            break;
        }
        if !changed { break; }
    }
    s.trim().to_string()
}

pub fn parse_page(html: &str) -> DomPage {
    let css_text = extract_tag_bodies(html, "style").join("\n");
    let mut link_hrefs: Vec<String> = Vec::new();
    let mut pos = 0usize;
    while let Some(lt) = find_ci(html, "<link", pos) {
        let gt = match html[lt..].find('>') { Some(x) => lt + x, None => break };
        let tag = &html[lt..gt];
        let low = tag.to_ascii_lowercase();
        if low.contains("rel=\"stylesheet\"") || low.contains("rel='stylesheet'") || low.contains("rel=stylesheet") {
            if let Some(h) = tag.find("href=") {
                let rest = &tag[h + 5..];
                let val = if rest.starts_with('"') || rest.starts_with('\'') {
                    let q = rest.chars().next().unwrap();
                    rest[1..].split(q).next().unwrap_or("").to_string()
                } else { rest.split_whitespace().next().unwrap_or("").to_string() };
                let v = decode_entities(val.trim());
                if !v.is_empty() { link_hrefs.push(v); }
            }
        }
        pos = gt + 1;
    }
    let body_start = find_ci(html, "<body", 0);
    let (body_attrs, body_html) = match body_start {
        Some(bs) => {
            let gt = html[bs..].find('>').map(|x| bs + x).unwrap_or(html.len());
            let attrs = parse_attrs(html[bs + 5..gt].trim_start_matches('>'));
            let after = &html[gt + 1..];
            let end = find_ci(after, "</body", 0).unwrap_or(after.len());
            (attrs, after[..end].to_string())
        }
        None => (Vec::new(), html.to_string()),
    };
    let body_html = strip_comments(&strip_blocks(&strip_blocks(&body_html, "script"), "style"));
    let mut nodes: Vec<DomNode> = Vec::new();
    parse_body(&body_html, body_attrs, &mut nodes);
    let raw_rules = parse_css_rules(&css_text);
    let vars = collect_vars(&raw_rules);
    let mut supported: Vec<(RawRule, Vec<Decl>)> = Vec::new();
    for r in raw_rules {
        if !selector_supported(&r.sel) { continue; }
        let mut decls: Vec<Decl> = Vec::new();
        for mut d in parse_decls(&r.decl) {
            d.val = simplify_css_val(&subst_vars(&d.val, &vars, 0));
            if !d.prop.is_empty() && !d.val.is_empty() && css_prop_relevant(&d.prop) { decls.push(d); }
        }
        if !decls.is_empty() { supported.push((r, decls)); }
    }
    let mut raw_props: Vec<Vec<(String, String)>> = vec![Vec::new(); nodes.len()];
    for idx in 0..nodes.len() {
        let mut applies: Vec<usize> = (0..supported.len()).filter(|&ri| selector_matches(&supported[ri].0.sel, &nodes, idx)).collect();
        applies.sort_by_key(|&ri| (selector_specificity(&supported[ri].0.sel), supported[ri].0.order));
        let mut props: Vec<(String, String, i64)> = Vec::new();
        for ri in applies {
            let (r, ds) = &supported[ri];
            let spec = selector_specificity(&r.sel);
            for d in ds {
                let score = (if d.important { 1_000_000i64 } else { 0 }) + spec * 1000 + r.order as i64;
                if let Some(prev) = props.iter_mut().find(|(p, _, _)| *p == d.prop) {
                    if score >= prev.2 { prev.1 = d.val.clone(); prev.2 = score; }
                } else { props.push((d.prop.clone(), d.val.clone(), score)); }
            }
        }
        if !nodes[idx].style_attr.is_empty() {
            let mut ord = 1_000_000i64;
            for d in parse_decls(&nodes[idx].style_attr.clone()) {
                if !css_prop_relevant(&d.prop) { continue; }
                let val = simplify_css_val(&subst_vars(&d.val, &vars, 0));
                let score = (if d.important { 100_000_000i64 } else { 0 }) + ord; ord += 1;
                if let Some(prev) = props.iter_mut().find(|(p, _, _)| *p == d.prop) {
                    if score >= prev.2 { prev.1 = val; prev.2 = score; }
                } else { props.push((d.prop.clone(), val, score)); }
            }
        }
        raw_props[idx] = props.into_iter().map(|(p, v, _)| (p, v)).collect();
    }
    let inherited_props = ["color", "font-family", "font-size", "font-weight", "text-align", "text-shadow", "line-height", "letter-spacing", "white-space"];
    let mut final_styles: Vec<String> = vec![String::new(); nodes.len()];
    fn walk(idx: usize, nodes: &[DomNode], raw_props: &[Vec<(String, String)>], inherited: &[(String, String)], inherited_props: &[&str], final_styles: &mut Vec<String>) {
        let mut props: Vec<(String, String)> = Vec::new();
        if !nodes[idx].style_attr.is_empty() {
            for d in parse_decls(&nodes[idx].style_attr) {
                if !css_prop_relevant(&d.prop) { continue; }
                let val = simplify_css_val(&d.val);
                if let Some(prev) = props.iter_mut().find(|(p, _)| *p == d.prop) { prev.1 = val; }
                else { props.push((d.prop, val)); }
            }
        }
        if nodes[idx].children.is_empty() && !nodes[idx].text.is_empty() {
            for p in inherited_props {
                let has = props.iter().any(|(k, _)| k == p) || raw_props[idx].iter().any(|(k, _)| k == p);
                if !has {
                    if let Some((_, v)) = inherited.iter().find(|(k, _)| k == p) { props.push((p.to_string(), v.clone())); }
                }
            }
        }
        final_styles[idx] = props.iter().map(|(p, v)| format!("{}:{}", p, v)).collect::<Vec<_>>().join(";");
        let mut next: Vec<(String, String)> = inherited.to_vec();
        for p in inherited_props {
            if let Some((_, v)) = raw_props[idx].iter().find(|(k, _)| k == p) {
                if let Some(prev) = next.iter_mut().find(|(k, _)| k == p) { prev.1 = v.clone(); }
                else { next.push((p.to_string(), v.clone())); }
            }
        }
        for &ch in &nodes[idx].children { walk(ch, nodes, raw_props, &next, inherited_props, final_styles); }
    }
    for i in 0..nodes.len() { if nodes[i].parent.is_none() { walk(i, &nodes, &raw_props, &[], &inherited_props, &mut final_styles); } }
    let mut css_rules: Vec<(String, String)> = Vec::new();
    for href in &link_hrefs {
        css_rules.push((format!("@import url(\"{}\")", href.replace('"', "\\\"")), ";".into()));
    }
    for (r, ds) in &supported {
        let decl = ds.iter().map(|d| format!("{}:{}{}", d.prop, d.val, if d.important { "!important" } else { "" })).collect::<Vec<_>>().join(";");
        css_rules.push((r.sel.clone(), decl));
    }
    DomPage { nodes, css_rules, final_styles }
}
