//! Slice 13b: compile-time auto-tile TileMap bake (`.lilatile`).
//!
//! Source is a small TOML tile-map description:
//!   width = N, height = N, tile_size = pixels (converted to Q24.8)
//!   layer = ["ASCII rows"] or [flat integer tile ids]
//!   [[tile]] ch = ".", solid = false, sprites = [16 sprite ids, one per N/E/S/W mask]
//!
//! The 4-bit neighbour mask is N=1, E=2, S=4, W=8 (bit set when the neighbour
//! cell has the same raw tile id; out of bounds is not the same). The baked
//! `.lilatile` stores header dims + Q24.8 tile size, the raw layer tile ids,
//! a solid byte per cell, and the resolved sprite id per cell, all integer.

pub const MAGIC: &[u8; 4] = b"LTL1";
pub const VERSION: u8 = 1;
pub const MAX_DIM: u32 = 64;
pub const MAX_CELLS: u32 = MAX_DIM * MAX_DIM;
pub const MAX_TILES: usize = 16;
pub const MAX_SPRITE_ID: i32 = 15;

pub const E_TILE_BAD_DIM: &str = "E_TILE_BAD_DIM";
pub const E_TILE_BAD_CHAR: &str = "E_TILE_BAD_CHAR";
pub const E_TILE_BAD_TILESET: &str = "E_TILE_BAD_TILESET";
pub const E_TILE_SIZE_MISMATCH: &str = "E_TILE_SIZE_MISMATCH";
pub const E_TILE_BAD_TOML: &str = "E_TILE_BAD_TOML";
pub const E_TILE_BAD_FILE: &str = "E_TILE_BAD_FILE";

#[derive(Debug, Clone)]
pub struct TileMap {
    pub width: u32,
    pub height: u32,
    pub tile_size: i32, // Q24.8 pixels
    pub n_tiles: u8,
    pub layer: Vec<u8>,    // raw tile id per cell, row major
    pub solid: Vec<u8>,    // 0/1 per cell
    pub resolved: Vec<u8>, // resolved sprite id per cell
}

impl TileMap {
    pub fn cells(&self) -> usize {
        (self.width as usize) * (self.height as usize)
    }
}

#[derive(Debug, Clone, Default)]
struct TileBuilder {
    ch: Option<char>,
    solid: bool,
    sprites: Option<Vec<i32>>,
}

fn err(code: &str, msg: impl Into<String>) -> String {
    format!("error[{}]: {}", code, msg.into())
}

fn strip_comment(line: &str) -> &str {
    let mut in_str = false;
    let mut esc = false;
    for (i, ch) in line.char_indices() {
        if esc {
            esc = false;
            continue;
        }
        if ch == '\\' && in_str {
            esc = true;
        } else if ch == '"' {
            in_str = !in_str;
        } else if ch == '#' && !in_str {
            return &line[..i];
        }
    }
    line
}

fn balanced(s: &str) -> bool {
    let mut depth: i32 = 0;
    let mut in_str = false;
    let mut esc = false;
    for ch in s.chars() {
        if esc {
            esc = false;
            continue;
        }
        if ch == '\\' && in_str {
            esc = true;
        } else if ch == '"' {
            in_str = !in_str;
        } else if !in_str {
            if ch == '[' {
                depth += 1;
            } else if ch == ']' {
                depth -= 1;
            }
        }
    }
    depth <= 0 && !in_str
}

fn string_array(v: &str, name: &str) -> Result<Vec<String>, String> {
    let inner = v
        .trim()
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .ok_or_else(|| err(E_TILE_BAD_TOML, format!("{} must be [ ... ]", name)))?;
    let mut out = Vec::new();
    let mut cur = String::new();
    let mut in_str = false;
    let mut esc = false;
    let mut had = false;
    for ch in inner.chars() {
        if esc {
            cur.push(ch);
            esc = false;
            continue;
        }
        if ch == '\\' && in_str {
            esc = true;
            continue;
        }
        if ch == '"' {
            if in_str {
                out.push(std::mem::take(&mut cur));
                had = false;
            } else {
                had = true;
            }
            in_str = !in_str;
            continue;
        }
        if in_str {
            cur.push(ch);
        } else if ch == ',' && had {
            had = false;
        } else if !ch.is_whitespace() && ch != ',' {
            return Err(err(E_TILE_BAD_TOML, format!("{}: unexpected '{}'", name, ch)));
        }
    }
    if in_str {
        return Err(err(E_TILE_BAD_TOML, format!("{}: unterminated string", name)));
    }
    Ok(out)
}

fn int_array(v: &str, name: &str) -> Result<Vec<i32>, String> {
    let inner = v
        .trim()
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .ok_or_else(|| err(E_TILE_BAD_TOML, format!("{} must be [ ... ]", name)))?;
    let mut out = Vec::new();
    for tok in inner.split(',') {
        let t = tok.trim();
        if t.is_empty() {
            continue;
        }
        let n: i32 = t
            .parse()
            .map_err(|_| err(E_TILE_BAD_TOML, format!("{}: '{}' is not an integer", name, t)))?;
        out.push(n);
    }
    Ok(out)
}

fn parse_q24_8_pixels(v: &str) -> Result<i32, String> {
    let f: f64 = v
        .trim()
        .parse()
        .map_err(|_| err(E_TILE_BAD_TOML, format!("tile_size '{}' is not a number", v)))?;
    if !f.is_finite() || f <= 0.0 {
        return Err(err(E_TILE_BAD_TOML, "tile_size must be positive"));
    }
    let q = (f * 256.0).round();
    if q > i32::MAX as f64 {
        return Err(err(E_TILE_BAD_TOML, "tile_size overflows Q24.8"));
    }
    Ok(q as i32)
}

/// Parse the TOML source and bake the resolved sprite ids. When
/// `sabotage_mask_zero` is true the neighbour mask is forced to 0 for every
/// cell (anti-vacuous gate leg).
pub fn bake_toml(text: &str, name: &str, sabotage_mask_zero: bool) -> Result<TileMap, String> {
    let lines: Vec<String> = text.lines().map(|l| strip_comment(l).to_string()).collect();
    let mut width: Option<u32> = None;
    let mut height: Option<u32> = None;
    let mut tile_size: Option<i32> = None;
    let mut layer_val: Option<String> = None;
    let mut builders: Vec<TileBuilder> = Vec::new();
    let mut in_tile = false;

    let mut i = 0usize;
    while i < lines.len() {
        let mut t = lines[i].trim().to_string();
        i += 1;
        if t.is_empty() {
            continue;
        }
        if t == "[[tile]]" {
            builders.push(TileBuilder::default());
            in_tile = true;
            continue;
        }
        if t.starts_with('[') && !t.starts_with("[[") {
            return Err(err(E_TILE_BAD_TOML, format!("{}: unknown table '{}'", name, t)));
        }
        let eq = match t.find('=') {
            Some(p) => p,
            None => return Err(err(E_TILE_BAD_TOML, format!("{}: expected key = value, got '{}'", name, t))),
        };
        let key = t[..eq].trim().to_string();
        let mut val = t[eq + 1..].trim().to_string();
        if val.starts_with('[') {
            while !balanced(&val) {
                if i >= lines.len() {
                    return Err(err(E_TILE_BAD_TOML, format!("{}: {} missing closing ]", name, key)));
                }
                val.push('\n');
                val.push_str(lines[i].trim());
                i += 1;
            }
        }
        if in_tile {
            let tb = builders.last_mut().unwrap();
            match key.as_str() {
                "ch" => {
                    let s = val.trim().trim_matches('"');
                    let mut chs = s.chars();
                    let ch = chs.next().ok_or_else(|| err(E_TILE_BAD_TILESET, format!("{}: empty tile ch", name)))?;
                    if chs.next().is_some() {
                        return Err(err(E_TILE_BAD_TILESET, format!("{}: tile ch '{}' must be one char", name, s)));
                    }
                    tb.ch = Some(ch);
                }
                "solid" => {
                    tb.solid = match val.as_str() {
                        "true" => true,
                        "false" => false,
                        _ => return Err(err(E_TILE_BAD_TILESET, format!("{}: solid must be true or false", name))),
                    };
                }
                "sprites" => {
                    tb.sprites = Some(int_array(&val, "sprites")?);
                }
                _ => return Err(err(E_TILE_BAD_TILESET, format!("{}: unknown tile field '{}'", name, key))),
            }
        } else {
            match key.as_str() {
                "width" => {
                    let v: u32 = val.parse().map_err(|_| err(E_TILE_BAD_DIM, format!("{}: width '{}' is not an integer", name, val)))?;
                    width = Some(v);
                }
                "height" => {
                    let v: u32 = val.parse().map_err(|_| err(E_TILE_BAD_DIM, format!("{}: height '{}' is not an integer", name, val)))?;
                    height = Some(v);
                }
                "tile_size" => {
                    tile_size = Some(parse_q24_8_pixels(&val).map_err(|e| format!("{}: {}", name, e))?);
                }
                "layer" => {
                    layer_val = Some(val.clone());
                }
                _ => return Err(err(E_TILE_BAD_TOML, format!("{}: unknown key '{}'", name, key))),
            }
        }
    }

    let width = width.ok_or_else(|| err(E_TILE_BAD_DIM, format!("{}: missing width", name)))?;
    let height = height.ok_or_else(|| err(E_TILE_BAD_DIM, format!("{}: missing height", name)))?;
    if width == 0 || height == 0 || width > MAX_DIM || height > MAX_DIM {
        return Err(err(
            E_TILE_BAD_DIM,
            format!("{}: grid {}x{} is outside cap 1..={} per side ({} cells)", name, width, height, MAX_DIM, MAX_CELLS),
        ));
    }
    let cells = (width as usize) * (height as usize);
    let tile_size = tile_size.ok_or_else(|| err(E_TILE_BAD_TOML, format!("{}: missing tile_size", name)))?;
    let layer_val = layer_val.ok_or_else(|| err(E_TILE_SIZE_MISMATCH, format!("{}: missing layer", name)))?;

    if builders.is_empty() || builders.len() > MAX_TILES {
        return Err(err(
            E_TILE_BAD_TILESET,
            format!("{}: tileset has {} entries, need 1..={}", name, builders.len(), MAX_TILES),
        ));
    }
    let n_tiles = builders.len();
    let mut solid_tile = Vec::with_capacity(n_tiles);
    let mut sprite_table: Vec<[u8; 16]> = Vec::with_capacity(n_tiles);
    let mut chars: Vec<Option<char>> = Vec::with_capacity(n_tiles);
    for (ti, tb) in builders.iter().enumerate() {
        let sprites = tb.sprites.as_ref().ok_or_else(|| {
            err(E_TILE_BAD_TILESET, format!("{}: tile {} missing sprites", name, ti))
        })?;
        if sprites.len() != 16 {
            return Err(err(
                E_TILE_BAD_TILESET,
                format!("{}: tile {} has {} sprites, need 16 (one per 4-bit mask)", name, ti, sprites.len()),
            ));
        }
        let mut arr = [0u8; 16];
        for (mi, &sid) in sprites.iter().enumerate() {
            if sid < 0 || sid > MAX_SPRITE_ID {
                return Err(err(
                    E_TILE_BAD_TILESET,
                    format!("{}: tile {} mask {} sprite id {} outside 0..={}", name, ti, mi, sid, MAX_SPRITE_ID),
                ));
            }
            arr[mi] = sid as u8;
        }
        solid_tile.push(if tb.solid { 1u8 } else { 0u8 });
        sprite_table.push(arr);
        chars.push(tb.ch);
    }

    let raw_layer: Vec<u8>;
    if layer_val.trim_start().starts_with('[') && layer_val.contains('"') {
        // ASCII layer: one string per row.
        let rows = string_array(&layer_val, "layer")?;
        if rows.len() != height as usize {
            return Err(err(
                E_TILE_SIZE_MISMATCH,
                format!("{}: ASCII layer has {} rows, height is {}", name, rows.len(), height),
            ));
        }
        let mut out = Vec::with_capacity(cells);
        for (r, row) in rows.iter().enumerate() {
            let gl: Vec<char> = row.chars().collect();
            if gl.len() != width as usize {
                return Err(err(
                    E_TILE_SIZE_MISMATCH,
                    format!("{}: ASCII layer row {} has {} cells, width is {}", name, r, gl.len(), width),
                ));
            }
            for ch in gl {
                let ti = chars
                    .iter()
                    .position(|c| *c == Some(ch))
                    .ok_or_else(|| err(E_TILE_BAD_CHAR, format!("{}: layer char '{}' has no tileset entry", name, ch)))?;
                out.push(ti as u8);
            }
        }
        raw_layer = out;
    } else {
        // Integer layer: flat tile ids.
        let ids = int_array(&layer_val, "layer")?;
        if ids.len() != cells {
            return Err(err(
                E_TILE_SIZE_MISMATCH,
                format!("{}: integer layer has {} cells, need {} for {}x{}", name, ids.len(), cells, width, height),
            ));
        }
        let mut out = Vec::with_capacity(cells);
        for (ci, &id) in ids.iter().enumerate() {
            if id < 0 || id as usize >= n_tiles {
                return Err(err(
                    E_TILE_BAD_CHAR,
                    format!("{}: layer cell {} tile id {} has no tileset entry", name, ci, id),
                ));
            }
            out.push(id as u8);
        }
        raw_layer = out;
    }

    let mut solid = vec![0u8; cells];
    let mut resolved = vec![0u8; cells];
    let w = width as i32;
    let h = height as i32;
    for cy in 0..h {
        for cx in 0..w {
            let idx = (cy as usize) * (width as usize) + (cx as usize);
            let tid = raw_layer[idx];
            solid[idx] = solid_tile[tid as usize];
            let mut mask: usize = 0;
            if !sabotage_mask_zero {
                if cy > 0 && raw_layer[((cy - 1) as usize) * (width as usize) + cx as usize] == tid {
                    mask |= 1; // N
                }
                if cx + 1 < w && raw_layer[(cy as usize) * (width as usize) + (cx + 1) as usize] == tid {
                    mask |= 2; // E
                }
                if cy + 1 < h && raw_layer[((cy + 1) as usize) * (width as usize) + cx as usize] == tid {
                    mask |= 4; // S
                }
                if cx > 0 && raw_layer[(cy as usize) * (width as usize) + (cx - 1) as usize] == tid {
                    mask |= 8; // W
                }
            }
            resolved[idx] = sprite_table[tid as usize][mask];
        }
    }

    Ok(TileMap {
        width,
        height,
        tile_size,
        n_tiles: n_tiles as u8,
        layer: raw_layer,
        solid,
        resolved,
    })
}

pub fn parse_toml(text: &str, name: &str) -> Result<TileMap, String> {
    bake_toml(text, name, false)
}

pub fn write_lilatile(t: &TileMap) -> Vec<u8> {
    let n = t.layer.len();
    let mut out = Vec::with_capacity(16 + 3 * n);
    out.extend_from_slice(MAGIC);
    out.push(VERSION);
    out.push(t.n_tiles);
    out.extend_from_slice(&(t.width as u16).to_le_bytes());
    out.extend_from_slice(&(t.height as u16).to_le_bytes());
    out.extend_from_slice(&t.tile_size.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&t.layer);
    out.extend_from_slice(&t.solid);
    out.extend_from_slice(&t.resolved);
    out
}

pub fn read_lilatile(bytes: &[u8]) -> Result<TileMap, String> {
    if bytes.len() < 16 || &bytes[0..4] != MAGIC {
        return Err(err(E_TILE_BAD_FILE, "not a .lilatile file (missing LTL1 magic at offset 0)"));
    }
    if bytes[4] != VERSION {
        return Err(err(E_TILE_BAD_FILE, format!("unsupported .lilatile version {}", bytes[4])));
    }
    let n_tiles = bytes[5];
    let width = u16::from_le_bytes([bytes[6], bytes[7]]) as u32;
    let height = u16::from_le_bytes([bytes[8], bytes[9]]) as u32;
    let tile_size = i32::from_le_bytes([bytes[10], bytes[11], bytes[12], bytes[13]]);
    if width == 0 || height == 0 || width > MAX_DIM || height > MAX_DIM {
        return Err(err(E_TILE_BAD_DIM, format!(".lilatile grid {}x{} outside cap {}", width, height, MAX_DIM)));
    }
    if n_tiles == 0 || n_tiles as usize > MAX_TILES {
        return Err(err(E_TILE_BAD_TILESET, format!(".lilatile tileset count {} outside 1..={}", n_tiles, MAX_TILES)));
    }
    if tile_size <= 0 {
        return Err(err(E_TILE_BAD_FILE, ".lilatile tile_size must be positive Q24.8"));
    }
    let cells = (width as usize) * (height as usize);
    let need = 16 + 3 * cells;
    if bytes.len() != need {
        return Err(err(E_TILE_BAD_FILE, format!(".lilatile is {} bytes, need {} for {} cells", bytes.len(), need, cells)));
    }
    let layer = bytes[16..16 + cells].to_vec();
    let solid = bytes[16 + cells..16 + 2 * cells].to_vec();
    let resolved = bytes[16 + 2 * cells..16 + 3 * cells].to_vec();
    if layer.iter().any(|&v| v >= n_tiles) {
        return Err(err(E_TILE_BAD_CHAR, ".lilatile raw layer has a tile id with no tileset entry"));
    }
    if solid.iter().any(|&v| v > 1) {
        return Err(err(E_TILE_BAD_FILE, ".lilatile solid bytes must be 0 or 1"));
    }
    if resolved.iter().any(|&v| v as i32 > MAX_SPRITE_ID) {
        return Err(err(E_TILE_BAD_TILESET, ".lilatile resolved sprite id outside 0..=15"));
    }
    Ok(TileMap { width, height, tile_size, n_tiles, layer, solid, resolved })
}

/// Lower a baked .lilatile into ordinary LILA hidden integer arrays and
/// `__tilemap_init`, which calls `tile_load(__tile_data)` at engine init.
pub fn lower_snippet(t: &TileMap) -> String {
    let mut data: Vec<i32> = Vec::with_capacity(4 + 3 * t.cells());
    data.push(t.width as i32);
    data.push(t.height as i32);
    data.push(t.tile_size);
    data.push(t.n_tiles as i32);
    data.extend(t.layer.iter().map(|&v| v as i32));
    data.extend(t.solid.iter().map(|&v| v as i32));
    data.extend(t.resolved.iter().map(|&v| v as i32));
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from the baked .lilatile — do not edit.\n");
    out.push_str("global {\n");
    out.push_str(&format!("  arr u32[{}] __tile_data\n", data.len().max(4)));
    out.push_str("}\n");
    out.push_str("fn __tilemap_init() {\n");
    for (i, v) in data.iter().enumerate() {
        out.push_str(&format!("  __tile_data[{}] = {};\n", i, v));
    }
    out.push_str("  let tile_ok = tile_load(__tile_data);\n");
    out.push_str("  let tile_keep = tile_ok;\n");
    out.push_str("}\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture(name: &str) -> &'static str {
        match name {
            "bad_dim" => include_str!("../../tests/tilemap/errors/bad_dim.toml"),
            "bad_char" => include_str!("../../tests/tilemap/errors/bad_char.toml"),
            "bad_tileset" => include_str!("../../tests/tilemap/errors/bad_tileset.toml"),
            "size_mismatch" => include_str!("../../tests/tilemap/errors/size_mismatch.toml"),
            "ok" => include_str!("../../tests/tilemap/tilemap.toml"),
            _ => panic!("unknown fixture"),
        }
    }

    #[test]
    fn tile_bake_ok_has_expected_masks() {
        let t = parse_toml(fixture("ok"), "ok").unwrap();
        assert_eq!((t.width, t.height), (6, 6));
        assert_eq!(t.tile_size, 16 * 256);
        // cell (2,3) is A with only N same => mask 1 => sprite 2.
        let idx = 3 * 6 + 2;
        assert_eq!(t.layer[idx], 1);
        assert_eq!(t.resolved[idx], 2);
        // cell (2,2) is A with only S same => mask 4 => sprite 10.
        assert_eq!(t.resolved[2 * 6 + 2], 10);
        // isolated A cells share mask 0 => same sprite 1.
        assert_eq!(t.resolved[1], 1);
        assert_eq!(t.resolved[5 * 6 + 5], 1);
        // solid tile at (4,4).
        assert_eq!(t.solid[4 * 6 + 4], 1);
        assert_eq!(t.solid[0], 0);
        let bytes = write_lilatile(&t);
        let t2 = read_lilatile(&bytes).unwrap();
        assert_eq!(bytes, write_lilatile(&t2));
    }

    #[test]
    fn tile_integer_layer_bakes_same_as_ascii() {
        let src = "width = 2\nheight = 2\ntile_size = 8.0\nlayer = [1, 0, 1, 0]\n[[tile]]\nch = \".\"\nsolid = false\nsprites = [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]\n[[tile]]\nch = \"A\"\nsolid = true\nsprites = [1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,0]\n";
        let t = parse_toml(src, "int").unwrap();
        assert_eq!(t.layer, vec![1, 0, 1, 0]);
        // top-left A has S same -> mask 4 -> sprite 5; bottom-left A has N same -> mask 1 -> sprite 2.
        assert_eq!(t.resolved[0], 5);
        assert_eq!(t.resolved[2], 2);
        assert_eq!(t.solid, vec![1, 0, 1, 0]);
    }

    #[test]
    fn tile_sabotage_forces_mask_zero() {
        let ok = parse_toml(fixture("ok"), "ok").unwrap();
        let sab = bake_toml(fixture("ok"), "ok", true).unwrap();
        assert_eq!(sab.resolved[3 * 6 + 2], 1); // was 2
        assert_ne!(ok.resolved, sab.resolved);
        assert_eq!(ok.solid, sab.solid);
    }

    #[test]
    fn tile_bad_dim_fixture() {
        let e = parse_toml(fixture("bad_dim"), "bad_dim").unwrap_err();
        assert!(e.contains(E_TILE_BAD_DIM), "{}", e);
    }

    #[test]
    fn tile_bad_char_fixture() {
        let e = parse_toml(fixture("bad_char"), "bad_char").unwrap_err();
        assert!(e.contains(E_TILE_BAD_CHAR), "{}", e);
    }

    #[test]
    fn tile_bad_tileset_fixture() {
        let e = parse_toml(fixture("bad_tileset"), "bad_tileset").unwrap_err();
        assert!(e.contains(E_TILE_BAD_TILESET), "{}", e);
    }

    #[test]
    fn tile_size_mismatch_fixture() {
        let e = parse_toml(fixture("size_mismatch"), "size_mismatch").unwrap_err();
        assert!(e.contains(E_TILE_SIZE_MISMATCH), "{}", e);
    }
}
