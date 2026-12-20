//! Slice 8a: compile-time NavMesh bake from a `.lilascene` scene.
//!
//! The bake reads walkable geometry from static physics boxes and collider
//! shapes, then writes a compact grid NavMesh: one convex quad cell per
//! walkable grid column/row with height, slope flag and up to four neighbour
//! links (north, east, south, west). No runtime code lives here.
//!
//! The bake is deterministic and host-independent: geometry is quantized to
//! Q32.32, the grid is sorted by (row, col), and the canonical dump text is
//! stable. `.linav` is the packed binary form; read -> dump is byte-identical.

use crate::scene_format::{Fix32, Scene};

pub const E_NAV_BAD_INPUT: &str = "E_NAV_BAD_INPUT";
pub const E_NAV_NO_SURFACE: &str = "E_NAV_NO_SURFACE";
pub const E_NAV_CELL_TOO_SMALL: &str = "E_NAV_CELL_TOO_SMALL";
pub const E_NAV_MESH_TOO_LARGE: &str = "E_NAV_MESH_TOO_LARGE";
pub const E_NAV_UNREACHABLE_AREA: &str = "E_NAV_UNREACHABLE_AREA";
pub const E_NAV_SLOPE: &str = "E_NAV_SLOPE";
pub const E_NAV_KNOB_OFF: &str = "E_NAV_KNOB_OFF";

pub const ERROR_CODES: &[&str] = &[
    E_NAV_BAD_INPUT,
    E_NAV_NO_SURFACE,
    E_NAV_CELL_TOO_SMALL,
    E_NAV_MESH_TOO_LARGE,
    E_NAV_UNREACHABLE_AREA,
    E_NAV_SLOPE,
    E_NAV_KNOB_OFF,
];

pub const MAX_GRID_CELLS: usize = 4096;
pub const MAX_GRID_SIDE: u32 = 128;
pub const MAX_LINKS_STEP: f64 = 0.5;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NavError {
    pub code: &'static str,
    pub msg: String,
}

impl NavError {
    fn new(code: &'static str, msg: impl Into<String>) -> Self {
        NavError { code, msg: msg.into() }
    }
    pub fn render(&self) -> String {
        format!("error[{}]: {}", self.code, self.msg)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NavParams {
    pub cell: Fix32,
    pub radius: Fix32,
    pub height: Fix32,
    pub slope: Fix32,
}

impl Default for NavParams {
    fn default() -> Self {
        NavParams {
            cell: Fix32::from_f64(1.0, 0, "cell").unwrap(),
            radius: Fix32::from_f64(0.25, 0, "radius").unwrap(),
            height: Fix32::from_f64(2.0, 0, "height").unwrap(),
            slope: Fix32::from_f64(45.0, 0, "slope").unwrap(),
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NavCell {
    pub col: u32,
    pub row: u32,
    pub height: Fix32,
    pub slope: bool,
    /// Neighbour cell index for N, E, S, W; -1 means no link.
    pub links: [i32; 4],
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NavMesh {
    pub cols: u32,
    pub rows: u32,
    pub origins: [Fix32; 2],
    pub params: NavParams,
    pub cells: Vec<NavCell>,
}

/// The NAVMESH feature knob is off by default. `lilac nav` refuses to bake
/// unless the build enables it (`LILAC_NAVMESH=1`, matching `navmesh=1` in
/// `engine_profiles.sh`).
pub fn navmesh_knob_on() -> bool {
    matches!(
        std::env::var("LILAC_NAVMESH").ok().as_deref(),
        Some("1") | Some("on") | Some("true") | Some("ON") | Some("TRUE")
    )
}

#[derive(Clone, Debug)]
struct Surface {
    minx: f64,
    maxx: f64,
    minz: f64,
    maxz: f64,
    top: f64,
    slope_deg: f64,
    name: String,
}

fn f32_of(f: Fix32) -> f64 {
    f.0 as f64 / 4294967296.0
}

fn quant(v: f64) -> f64 {
    (v * 4294967296.0).round() / 4294967296.0
}

fn surfaces_from_scene(scene: &Scene) -> Result<Vec<Surface>, NavError> {
    let mut out: Vec<Surface> = Vec::new();
    for n in &scene.nodes {
        let px = f32_of(n.position[0]);
        let py = f32_of(n.position[1]);
        let pz = f32_of(n.position[2]);
        let rot_x = f32_of(n.rotation[0]).abs();
        let rot_z = f32_of(n.rotation[2]).abs();
        let slope_deg = rot_x.max(rot_z);
        if let Some(ph) = &n.physics {
            if ph.kind == crate::scene_format::BodyKind::Static {
                let hx = f32_of(ph.half[0]);
                let hy = f32_of(ph.half[1]);
                let hz = f32_of(ph.half[2]);
                out.push(Surface {
                    minx: quant(px - hx),
                    maxx: quant(px + hx),
                    minz: quant(pz - hz),
                    maxz: quant(pz + hz),
                    top: quant(py + hy),
                    slope_deg,
                    name: n.name.clone(),
                });
            }
        }
        // Collider shapes are walkable too when they are not already a
        // static physics box. Their footprint comes from the node scale.
        let collider = n.gameplay.as_ref().and_then(|g| g.collider);
        let is_static_body = n
            .physics
            .as_ref()
            .map(|p| p.kind == crate::scene_format::BodyKind::Static)
            .unwrap_or(false);
        let is_dynamic = n
            .physics
            .as_ref()
            .map(|p| p.kind == crate::scene_format::BodyKind::Dynamic)
            .unwrap_or(false);
        if !is_static_body && !is_dynamic {
            if let Some(c) = collider {
                use crate::scene_format::Collider;
                if matches!(c, Collider::Box | Collider::Capsule | Collider::Circle) {
                    let hx = f32_of(n.scale[0]).abs() * 0.5;
                    let hz = f32_of(n.scale[2]).abs() * 0.5;
                    if hx > 0.0 && hz > 0.0 {
                        out.push(Surface {
                            minx: quant(px - hx),
                            maxx: quant(px + hx),
                            minz: quant(pz - hz),
                            maxz: quant(pz + hz),
                            top: quant(py + 0.5),
                            slope_deg,
                            name: n.name.clone(),
                        });
                    }
                }
            }
        }
    }
    Ok(out)
}

fn validate_params(p: &NavParams) -> Result<(f64, f64, f64, f64), NavError> {
    let cell = f32_of(p.cell);
    let radius = f32_of(p.radius);
    let height = f32_of(p.height);
    let slope = f32_of(p.slope);
    if !cell.is_finite() || cell <= 0.0 {
        return Err(NavError::new(E_NAV_BAD_INPUT, format!("cell size must be > 0, got {}", cell)));
    }
    if !radius.is_finite() || radius < 0.0 {
        return Err(NavError::new(E_NAV_BAD_INPUT, format!("agent radius must be >= 0, got {}", radius)));
    }
    if !height.is_finite() || height <= 0.0 {
        return Err(NavError::new(E_NAV_BAD_INPUT, format!("agent height must be > 0, got {}", height)));
    }
    if !slope.is_finite() || slope < 0.0 || slope > 90.0 {
        return Err(NavError::new(E_NAV_BAD_INPUT, format!("max slope must be in 0..=90, got {}", slope)));
    }
    if 2.0 * radius > cell + 1e-9 {
        return Err(NavError::new(
            E_NAV_CELL_TOO_SMALL,
            format!("cell size {} is smaller than agent diameter {}", cell, 2.0 * radius),
        ));
    }
    Ok((cell, radius, height, slope))
}

pub fn bake_scene(scene: &Scene, params: &NavParams) -> Result<NavMesh, NavError> {
    let (cell, radius, height, max_slope) = validate_params(params)?;
    let surfaces = surfaces_from_scene(scene)?;
    if surfaces.is_empty() {
        return Err(NavError::new(E_NAV_NO_SURFACE, "scene has no static box or collider surface"));
    }
    for s in &surfaces {
        if s.slope_deg > max_slope + 1e-9 {
            return Err(NavError::new(
                E_NAV_SLOPE,
                format!(
                    "surface '{}' slope {:.3} deg exceeds agent limit {:.3} deg",
                    s.name, s.slope_deg, max_slope
                ),
            ));
        }
    }
    let minx = surfaces.iter().fold(f64::INFINITY, |a, s| a.min(s.minx));
    let maxx = surfaces.iter().fold(f64::NEG_INFINITY, |a, s| a.max(s.maxx));
    let minz = surfaces.iter().fold(f64::INFINITY, |a, s| a.min(s.minz));
    let maxz = surfaces.iter().fold(f64::NEG_INFINITY, |a, s| a.max(s.maxz));
    if maxx <= minx || maxz <= minz {
        return Err(NavError::new(E_NAV_NO_SURFACE, "walkable surfaces have no area"));
    }
    let cols = ((maxx - minx) / cell - 1e-9).ceil().max(1.0) as u32;
    let rows = ((maxz - minz) / cell - 1e-9).ceil().max(1.0) as u32;
    let grid_cells = cols as usize * rows as usize;
    if cols > MAX_GRID_SIDE || rows > MAX_GRID_SIDE || grid_cells > MAX_GRID_CELLS {
        return Err(NavError::new(
            E_NAV_MESH_TOO_LARGE,
            format!(
                "grid {}x{} = {} cells exceeds limit {} cells (max side {})",
                cols, rows, grid_cells, MAX_GRID_CELLS, MAX_GRID_SIDE
            ),
        ));
    }

    // Eroded footprints; a surface narrower than 2*radius cannot hold a cell.
    struct Eroded<'a> {
        s: &'a Surface,
        minx: f64,
        maxx: f64,
        minz: f64,
        maxz: f64,
    }
    let mut eroded: Vec<Eroded> = Vec::new();
    for s in &surfaces {
        let (a, b, c, d) = (s.minx + radius, s.maxx - radius, s.minz + radius, s.maxz - radius);
        if b >= a - 1e-9 && d >= c - 1e-9 {
            eroded.push(Eroded { s, minx: a, maxx: b, minz: c, maxz: d });
        }
    }
    if eroded.is_empty() {
        return Err(NavError::new(
            E_NAV_NO_SURFACE,
            format!("agent radius {} leaves no walkable surface", radius),
        ));
    }

    let mut grid: Vec<Option<(f64, bool)>> = vec![None; grid_cells];
    for row in 0..rows {
        let cz = minz + (row as f64 + 0.5) * cell;
        for col in 0..cols {
            let cx = minx + (col as f64 + 0.5) * cell;
            let mut low = f64::INFINITY;
            let mut high = f64::NEG_INFINITY;
            let mut high_slope = false;
            let mut any = false;
            for e in &eroded {
                if cx >= e.minx - 1e-9
                    && cx <= e.maxx + 1e-9
                    && cz >= e.minz - 1e-9
                    && cz <= e.maxz + 1e-9
                {
                    any = true;
                    if e.s.top < low {
                        low = e.s.top;
                    }
                    if e.s.top > high + 1e-9 {
                        high = e.s.top;
                        high_slope = e.s.slope_deg > 1e-9;
                    } else if (e.s.top - high).abs() <= 1e-9 && e.s.slope_deg > 1e-9 {
                        high_slope = true;
                    }
                }
            }
            if !any {
                continue;
            }
            let tall = high - low > height + 1e-9 && high > low + MAX_LINKS_STEP + 1e-9;
            if tall {
                continue;
            }
            grid[(row * cols + col) as usize] = Some((quant(high), high_slope));
        }
    }

    // Walkable cells sorted by (row, col).
    let mut cells: Vec<NavCell> = Vec::new();
    let mut index_of: Vec<i32> = vec![-1; grid_cells];
    for row in 0..rows {
        for col in 0..cols {
            let gi = (row * cols + col) as usize;
            if let Some((h, slope)) = grid[gi] {
                let idx = cells.len() as i32;
                index_of[gi] = idx;
                cells.push(NavCell {
                    col,
                    row,
                    height: Fix32::from_f64(h, 0, "height").map_err(|e| {
                        NavError::new(E_NAV_BAD_INPUT, format!("cell height: {}", e.msg))
                    })?,
                    slope,
                    links: [-1; 4],
                });
            }
        }
    }
    if cells.is_empty() {
        return Err(NavError::new(E_NAV_NO_SURFACE, "no walkable cell after radius erosion"));
    }

    // Neighbour links: N (row-1), E (col+1), S (row+1), W (col-1).
    let dirs: [(i32, i32); 4] = [(0, -1), (1, 0), (0, 1), (-1, 0)];
    for row in 0..rows {
        for col in 0..cols {
            let gi = (row * cols + col) as usize;
            let idx = index_of[gi];
            if idx < 0 {
                continue;
            }
            let h = f32_of(cells[idx as usize].height);
            let mut links = [-1i32; 4];
            for (d, (dc, dr)) in dirs.iter().enumerate() {
                let nc = col as i32 + dc;
                let nr = row as i32 + dr;
                if nc < 0 || nr < 0 || nc >= cols as i32 || nr >= rows as i32 {
                    continue;
                }
                let ni = index_of[(nr as u32 * cols + nc as u32) as usize];
                if ni >= 0 {
                    let nh = f32_of(cells[ni as usize].height);
                    if (nh - h).abs() <= MAX_LINKS_STEP + 1e-9 {
                        links[d] = ni;
                    }
                }
            }
            cells[idx as usize].links = links;
        }
    }

    // Connectivity: more than one connected component means an unreachable
    // area exists in the baked mesh.
    let mut seen = vec![false; cells.len()];
    let mut components = 0u32;
    for start in 0..cells.len() {
        if seen[start] {
            continue;
        }
        components += 1;
        let mut stack = vec![start];
        seen[start] = true;
        while let Some(ci) = stack.pop() {
            for &l in &cells[ci].links {
                if l >= 0 {
                    let li = l as usize;
                    if !seen[li] {
                        seen[li] = true;
                        stack.push(li);
                    }
                }
            }
        }
    }
    if components > 1 {
        return Err(NavError::new(
            E_NAV_UNREACHABLE_AREA,
            format!("baked mesh has {} disconnected walkable components", components),
        ));
    }

    Ok(NavMesh {
        cols,
        rows,
        origins: [
            Fix32::from_f64(minx, 0, "origin x").map_err(|e| NavError::new(E_NAV_BAD_INPUT, e.msg))?,
            Fix32::from_f64(minz, 0, "origin z").map_err(|e| NavError::new(E_NAV_BAD_INPUT, e.msg))?,
        ],
        params: params.clone(),
        cells,
    })
}

/// Canonical dump text: header plus one line per walkable cell, sorted by
/// (row, col). Stable across bake -> write -> read -> dump.
pub fn dump_navmesh(m: &NavMesh) -> String {
    let mut out = String::new();
    out.push_str(&format!(
        "nav v1 cols={} rows={} cell={} origin=({},{}) radius={} height={} slope={} cells={}\n",
        m.cols,
        m.rows,
        m.params.cell.text(),
        m.origins[0].text(),
        m.origins[1].text(),
        m.params.radius.text(),
        m.params.height.text(),
        m.params.slope.text(),
        m.cells.len()
    ));
    for c in &m.cells {
        out.push_str(&format!(
            "cell r={} c={} y={} slope={} links=({},{},{},{})\n",
            c.row, c.col, c.height.text(), c.slope as u8,
            c.links[0], c.links[1], c.links[2], c.links[3]
        ));
    }
    out
}

pub fn write_linav(m: &NavMesh) -> Vec<u8> {
    let mut out: Vec<u8> = Vec::new();
    out.extend_from_slice(b"LINV");
    out.extend_from_slice(&1u32.to_le_bytes());
    out.extend_from_slice(&m.cols.to_le_bytes());
    out.extend_from_slice(&m.rows.to_le_bytes());
    for f in [
        m.origins[0], m.origins[1], m.params.cell, m.params.radius,
        m.params.height, m.params.slope,
    ] {
        out.extend_from_slice(&f.0.to_le_bytes());
    }
    out.extend_from_slice(&(m.cells.len() as u32).to_le_bytes());
    for c in &m.cells {
        out.extend_from_slice(&c.col.to_le_bytes());
        out.extend_from_slice(&c.row.to_le_bytes());
        out.extend_from_slice(&c.height.0.to_le_bytes());
        out.push(c.slope as u8);
        for l in c.links {
            out.extend_from_slice(&l.to_le_bytes());
        }
    }
    out
}

fn rd_u32(b: &[u8], pos: &mut usize) -> Result<u32, NavError> {
    if *pos + 4 > b.len() {
        return Err(NavError::new(E_NAV_BAD_INPUT, "truncated .linav header"));
    }
    let v = u32::from_le_bytes([b[*pos], b[*pos + 1], b[*pos + 2], b[*pos + 3]]);
    *pos += 4;
    Ok(v)
}

fn rd_i32(b: &[u8], pos: &mut usize) -> Result<i32, NavError> {
    Ok(rd_u32(b, pos)? as i32)
}

fn rd_i64(b: &[u8], pos: &mut usize) -> Result<i64, NavError> {
    if *pos + 8 > b.len() {
        return Err(NavError::new(E_NAV_BAD_INPUT, "truncated .linav file"));
    }
    let mut a = [0u8; 8];
    a.copy_from_slice(&b[*pos..*pos + 8]);
    *pos += 8;
    Ok(i64::from_le_bytes(a))
}

pub fn read_linav(bytes: &[u8]) -> Result<NavMesh, NavError> {
    if bytes.len() < 8 || &bytes[0..4] != b"LINV" {
        return Err(NavError::new(E_NAV_BAD_INPUT, "not a .linav file (missing LINV magic)"));
    }
    let mut pos = 4usize;
    let ver = rd_u32(bytes, &mut pos)?;
    if ver != 1 {
        return Err(NavError::new(E_NAV_BAD_INPUT, format!("unsupported .linav version {}", ver)));
    }
    let cols = rd_u32(bytes, &mut pos)?;
    let rows = rd_u32(bytes, &mut pos)?;
    let ox = rd_i64(bytes, &mut pos)?;
    let oz = rd_i64(bytes, &mut pos)?;
    let cell = rd_i64(bytes, &mut pos)?;
    let radius = rd_i64(bytes, &mut pos)?;
    let height = rd_i64(bytes, &mut pos)?;
    let slope = rd_i64(bytes, &mut pos)?;
    let n = rd_u32(bytes, &mut pos)? as usize;
    if n > MAX_GRID_CELLS {
        return Err(NavError::new(E_NAV_MESH_TOO_LARGE, format!("cell count {} exceeds limit", n)));
    }
    let mut cells = Vec::with_capacity(n);
    for _ in 0..n {
        let col = rd_u32(bytes, &mut pos)?;
        let row = rd_u32(bytes, &mut pos)?;
        let h = rd_i64(bytes, &mut pos)?;
        if pos >= bytes.len() {
            return Err(NavError::new(E_NAV_BAD_INPUT, "truncated .linav cell"));
        }
        let slope_flag = bytes[pos] != 0;
        pos += 1;
        let mut links = [-1i32; 4];
        for l in links.iter_mut() {
            *l = rd_i32(bytes, &mut pos)?;
        }
        cells.push(NavCell { col, row, height: Fix32(h), slope: slope_flag, links });
    }
    if pos != bytes.len() {
        return Err(NavError::new(E_NAV_BAD_INPUT, "trailing bytes in .linav file"));
    }
    Ok(NavMesh {
        cols,
        rows,
        origins: [Fix32(ox), Fix32(oz)],
        params: NavParams {
            cell: Fix32(cell),
            radius: Fix32(radius),
            height: Fix32(height),
            slope: Fix32(slope),
        },
        cells,
    })
}

fn q8_text(raw_fix: Fix32) -> String {
    let raw = ((raw_fix.0 as f64) / 16777216.0).round() as i32;
    format!("{:.2}", raw as f64 / 256.0)
}

fn f32_lit(v: Fix32) -> String {
    let f = (v.0 as f64 / 4294967296.0) as f32;
    format!("{:?}f", f)
}

/// Slice 8b: lower a loaded .linav into ordinary LILA. The mesh and agent
/// state live in hashed global arrays; `__nav_init` (run at engine init like
/// the other generated entry points) binds them to the runtime NavMesh module.
pub fn lower_snippet(m: &NavMesh) -> String {
    let mut out = String::new();
    out.push_str("// GENERATED by lilac from the named .linav — do not edit.\n");
    out.push_str("global {\n");
    out.push_str(&format!("  arr f32[{}] __nav_cells\n", m.cells.len() * 9));
    out.push_str("  arr f32[2624] __nav_state\n");
    out.push_str("}\n");
    out.push_str("fn __nav_init() {\n");
    for (i, cell) in m.cells.iter().enumerate() {
        let base = i * 9;
        out.push_str(&format!("  __nav_cells[{}] = {:.1}f; __nav_cells[{}] = {:.1}f;\n", base, cell.col as f32, base + 1, cell.row as f32));
        out.push_str(&format!("  __nav_cells[{}] = {}; __nav_cells[{}] = {};\n", base + 2, f32_lit(cell.height), base + 3, if cell.slope { "1.0f" } else { "0.0f" }));
        for (li, l) in cell.links.iter().enumerate() {
            out.push_str(&format!("  __nav_cells[{}] = {:.1}f;\n", base + 4 + li, *l as f32));
        }
    }
    out.push_str(&format!(
        "  let nav_ok = nav_load({}, {}, {}, {}, {}, {}, {}, {}, {}, __nav_cells, __nav_state);\n",
        m.cols, m.rows,
        q8_text(m.origins[0]), q8_text(m.origins[1]),
        q8_text(m.params.cell), q8_text(m.params.radius),
        q8_text(m.params.height), q8_text(m.params.slope),
        m.cells.len()
    ));
    out.push_str("  let nav_keep = nav_ok;\n}\n");
    out
}

/// Gate sabotage hook: shift the first baked cell's height up by 1.0 and
/// return the landed line the gate must see before the dump check fails.
pub fn corrupt_cell_height(m: &mut NavMesh) -> Option<String> {
    let c = m.cells.first_mut()?;
    c.height = Fix32(c.height.0.saturating_add(1i64 << 32));
    Some(format!(
        "SABOTAGE nav-cell-height landed r={} c={} delta=1.0",
        c.row, c.col
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::scene_format::parse_scene;

    const FLOOR_WALL: &str = r#"
format = "lilascene"
version = 1
name = "flat_wall"
[[node]]
name = "Floor"
type = "3D"
position = [0.0, 0.0, 0.0]
rotation = [0.0, 0.0, 0.0]
scale = [1.0, 1.0, 1.0]
body = "static"
half = [5.0, 0.5, 5.0]
[[node]]
name = "Wall"
type = "3D"
position = [0.0, 2.0, 0.0]
rotation = [0.0, 0.0, 0.0]
scale = [1.0, 1.0, 1.0]
body = "static"
half = [1.0, 2.0, 1.0]
"#;

    #[test]
    fn bakes_floor_and_wall_gap() {
        let s = parse_scene(FLOOR_WALL).unwrap();
        let m = bake_scene(&s, &NavParams::default()).unwrap();
        assert_eq!((m.cols, m.rows), (10, 10));
        assert_eq!(m.cells.len(), 96);
        // cells at wall centers are missing, but rows beyond the wall remain
        assert!(m.cells.iter().all(|c| !(c.col == 4 || c.col == 5) || !(c.row == 4 || c.row == 5)));
        assert!(m.cells.iter().any(|c| c.row == 0));
        assert!(m.cells.iter().any(|c| c.row == 9));
    }

    #[test]
    fn linav_roundtrip_dump_identical() {
        let s = parse_scene(FLOOR_WALL).unwrap();
        let m = bake_scene(&s, &NavParams::default()).unwrap();
        let bytes = write_linav(&m);
        let back = read_linav(&bytes).unwrap();
        assert_eq!(dump_navmesh(&m), dump_navmesh(&back));
        let mut bad = back.clone();
        let line = corrupt_cell_height(&mut bad).unwrap();
        assert!(line.contains("SABOTAGE nav-cell-height landed"));
        assert_ne!(dump_navmesh(&m), dump_navmesh(&bad));
    }

    fn err(text: &str, p: NavParams) -> &'static str {
        let s = parse_scene(text).unwrap();
        bake_scene(&s, &p).unwrap_err().code
    }

    #[test]
    fn named_errors_fire() {
        let p = NavParams::default();
        assert_eq!(err("version = 1\n[[node]]\nname=\"A\"\ntype=\"3D\"\nposition=[0,0,0]\nrotation=[0,0,0]\nscale=[1,1,1]\n", p.clone()), E_NAV_NO_SURFACE);
        let mut small = p.clone();
        small.radius = Fix32::from_f64(2.0, 0, "r").unwrap();
        assert_eq!(err(FLOOR_WALL, small), E_NAV_CELL_TOO_SMALL);
        let mut bad = p.clone();
        bad.cell = Fix32(0);
        assert_eq!(err(FLOOR_WALL, bad), E_NAV_BAD_INPUT);
        let big = FLOOR_WALL.replace("half = [5.0, 0.5, 5.0]", "half = [100.0, 0.5, 100.0]");
        assert_eq!(err(&big, p.clone()), E_NAV_MESH_TOO_LARGE);
        let tilted = FLOOR_WALL.replace("rotation = [0.0, 0.0, 0.0]", "rotation = [0.0, 0.0, 60.0]");
        assert_eq!(err(&tilted, p.clone()), E_NAV_SLOPE);
        let split = r#"
format = "lilascene"
version = 1
name = "split"
[[node]]
name = "A"
type = "3D"
position = [0.0, 0.0, 0.0]
rotation = [0.0, 0.0, 0.0]
scale = [1.0, 1.0, 1.0]
body = "static"
half = [1.0, 0.5, 1.0]
[[node]]
name = "B"
type = "3D"
position = [10.0, 0.0, 0.0]
rotation = [0.0, 0.0, 0.0]
scale = [1.0, 1.0, 1.0]
body = "static"
half = [1.0, 0.5, 1.0]
"#;
        assert_eq!(err(split, p), E_NAV_UNREACHABLE_AREA);
    }
}
