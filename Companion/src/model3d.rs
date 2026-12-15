//! Build 64 (milestone 3): the PC app's 3D view. `GET /_nx_ui/pc/model?path=…` reads a 3D file and
//! sends its triangles and edges to the window, which draws them with WebGL.
//!
//! STL, OBJ and 3MF are read here. STEP and IGES are read by `nx-cad.exe`, a small helper built
//! with Open CASCADE (Windows/CADHelper), which runs as its own process: a file that makes Open
//! CASCADE crash or run forever can't take the engine down with it.
//!
//! Build 66: OpenSCAD (.scad) files are drawn by the same helper, which carries a port of the iPhone
//! app's OpenSCAD reader. The answer then has flag 2 and, after the floats, u32 length and a JSON
//! block: `{params, console, error, stamp}` (the Customizer's parameters, the echo lines, what went
//! wrong, and the file's state for saving). `POST /_nx_ui/pc/scad/…` keeps presets, saves the
//! Customizer's values into the file, and exports STEP, STP and STL beside it.
//!
//! What the window gets (little-endian; build 65 added parts, so the measuring tools and the parts
//! list can work part by part):
//! `NXM2`, u32 flags (1: edges left out, too many triangles), u32 triangle floats, u32 line floats,
//! u32 group count, u32 line group count, u32 part count; then per group u32 color (0xRRGGBB, or
//! 0xFFFFFFFF for the default), u32 first float, u32 float count, i32 part (-1: none); per line
//! group u32 first float, u32 float count, i32 part; per part i32 parent (-1: top), u32 name
//! length, the name in UTF-8, padded with zeros to 4 bytes; then the triangle floats (9 per
//! triangle, x y z of each corner, in mm) and the line floats (6 per segment).

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant};

use crate::protocol::HttpRequestHead;

/// More than this isn't drawn; the iPhone app has the same limit.
pub const MAX_TRIANGLES: usize = 6_000_000;
/// Edges are worked out up to this many triangles; past it the model is shown without them.
const EDGE_LIMIT: usize = 2_000_000;
/// Two triangles meeting at more than about 30 degrees show an edge between them.
const EDGE_COS: f32 = 0.866;
/// STEP and IGES are given this long to read.
const CAD_TIMEOUT: Duration = Duration::from_secs(180);
/// Build 66: an OpenSCAD export (STEP is the slow one) is given this long.
const EXPORT_TIMEOUT: Duration = Duration::from_secs(600);
const NO_COLOR: u32 = 0xFFFF_FFFF;

#[derive(Debug)]
pub struct Group {
    pub color: u32,
    pub start: usize,
    pub count: usize,
    /// The part these triangles belong to, or -1.
    pub part: i32,
}

/// Lines of one part (edges, or an IGES wireframe).
#[derive(Debug)]
pub struct LineGroup {
    pub start: usize,
    pub count: usize,
    pub part: i32,
}

/// A part of an assembly, as STEP, 3MF and OBJ name them.
#[derive(Debug, Clone, PartialEq)]
pub struct Part {
    pub name: String,
    pub parent: i32,
}

#[derive(Default, Debug)]
pub struct Mesh {
    pub tris: Vec<f32>,
    pub lines: Vec<f32>,
    pub groups: Vec<Group>,
    pub line_groups: Vec<LineGroup>,
    pub parts: Vec<Part>,
    pub edges_left_out: bool,
}

impl Mesh {
    /// Triangles collected by color, so each color is one group.
    fn from_colored(parts: Vec<(u32, Vec<f32>)>) -> Mesh {
        Mesh::from_parts(parts.into_iter().map(|(c, t)| (c, -1, t)).collect(), Vec::new())
    }

    /// Triangles collected by color and part.
    fn from_parts(groups: Vec<(u32, i32, Vec<f32>)>, parts: Vec<Part>) -> Mesh {
        let mut m = Mesh { parts, ..Default::default() };
        for (color, part, t) in groups {
            if t.is_empty() {
                continue;
            }
            m.groups.push(Group { color, start: m.tris.len(), count: t.len(), part });
            m.tris.extend_from_slice(&t);
        }
        m
    }

    pub fn triangles(&self) -> usize {
        self.tris.len() / 9
    }

    pub fn encode(&self) -> Vec<u8> {
        self.encode_with(None)
    }

    /// Build 66: `info` (an OpenSCAD file's parameters, echo lines and error) goes after the floats.
    pub fn encode_with(&self, info: Option<&str>) -> Vec<u8> {
        let names: usize = self.parts.iter().map(|p| p.name.len() + 12).sum();
        let extra = info.map(|i| i.len() + 4).unwrap_or(0);
        let mut out = Vec::with_capacity(28 + self.groups.len() * 16 + self.line_groups.len() * 12 + names + (self.tris.len() + self.lines.len()) * 4 + extra);
        out.extend_from_slice(b"NXM2");
        let u = |out: &mut Vec<u8>, v: u32| out.extend_from_slice(&v.to_le_bytes());
        u(&mut out, self.edges_left_out as u32 | if info.is_some() { 2 } else { 0 });
        u(&mut out, self.tris.len() as u32);
        u(&mut out, self.lines.len() as u32);
        u(&mut out, self.groups.len() as u32);
        u(&mut out, self.line_groups.len() as u32);
        u(&mut out, self.parts.len() as u32);
        for g in &self.groups {
            u(&mut out, g.color);
            u(&mut out, g.start as u32);
            u(&mut out, g.count as u32);
            u(&mut out, g.part as u32);
        }
        for g in &self.line_groups {
            u(&mut out, g.start as u32);
            u(&mut out, g.count as u32);
            u(&mut out, g.part as u32);
        }
        for p in &self.parts {
            u(&mut out, p.parent as u32);
            u(&mut out, p.name.len() as u32);
            out.extend_from_slice(p.name.as_bytes());
            while out.len() % 4 != 0 {
                out.push(0);
            }
        }
        for f in self.tris.iter().chain(self.lines.iter()) {
            out.extend_from_slice(&f.to_le_bytes());
        }
        if let Some(info) = info {
            u(&mut out, info.len() as u32);
            out.extend_from_slice(info.as_bytes());
        }
        out
    }
}

/// The kinds of file the 3D view opens.
#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Kind {
    Stl,
    Obj,
    ThreeMf,
    Step,
    Iges,
    /// Build 66: OpenSCAD.
    Scad,
}

pub fn kind_of(path: &Path) -> Option<Kind> {
    let ext = path.extension()?.to_string_lossy().to_ascii_lowercase();
    Some(match ext.as_str() {
        "stl" => Kind::Stl,
        "obj" => Kind::Obj,
        "3mf" => Kind::ThreeMf,
        "step" | "stp" => Kind::Step,
        "iges" | "igs" => Kind::Iges,
        "scad" => Kind::Scad,
        _ => return None,
    })
}

fn too_many() -> String {
    "This model has too many triangles to show here (over 6 million).".into()
}

/// Reads a 3D file into triangles and edges.
pub fn read(path: &Path) -> Result<Mesh, String> {
    let kind = kind_of(path).ok_or("The 3D view doesn't open this kind of file.")?;
    let mesh = match kind {
        Kind::Stl => read_stl(path)?,
        Kind::Obj => read_obj(path)?,
        Kind::ThreeMf => read_3mf(path)?,
        Kind::Step | Kind::Iges => read_cad(path, kind)?,
        Kind::Scad => read_scad(path, "{}").0?,
    };
    if mesh.tris.is_empty() && mesh.lines.is_empty() {
        return Err("This file has no shapes to show.".into());
    }
    Ok(finish(mesh))
}

/// Build 67: thumbnails get the 3D reader one at a time, apart from the 3D view, so a folder of
/// STEP files never keeps a model you open waiting.
static THUMB_GATE: Mutex<()> = Mutex::new(());
const THUMB_CAD_TIMEOUT: Duration = Duration::from_secs(60);
/// Largest files drawn as thumbnails, as on the iPhone (OpenSCAD) or a little more (STEP, IGES).
const THUMB_MESH_BYTES: u64 = 50 * 1024 * 1024;
const THUMB_CAD_BYTES: u64 = 25 * 1024 * 1024;
const THUMB_SCAD_BYTES: u64 = 128 * 1024;

/// Build 67: a 3D file's triangles for its thumbnail (no edges), and whether its Z axis points up.
pub fn read_for_thumbnail(path: &Path) -> Result<(Mesh, bool), String> {
    let kind = kind_of(path).ok_or("not a 3D file")?;
    let size = fs::metadata(path).map_err(|e| e.to_string())?.len();
    let limit = match kind {
        Kind::Scad => THUMB_SCAD_BYTES,
        Kind::Step | Kind::Iges => THUMB_CAD_BYTES,
        _ => THUMB_MESH_BYTES,
    };
    if size == 0 || size > limit {
        return Err("too large for a thumbnail".into());
    }
    let mesh = match kind {
        Kind::Stl => read_stl(path)?,
        Kind::Obj => read_obj(path)?,
        Kind::ThreeMf => read_3mf(path)?,
        Kind::Step | Kind::Iges => read_cad_with(path, kind, &THUMB_GATE, THUMB_CAD_TIMEOUT)?,
        Kind::Scad => read_scad_with(path, "{}", &THUMB_GATE, THUMB_CAD_TIMEOUT).0?,
    };
    if mesh.tris.is_empty() {
        return Err("no triangles".into());
    }
    Ok((mesh, kind != Kind::Obj))
}

/// Groups loose lines and works out the edges, part by part.
fn finish(mut mesh: Mesh) -> Mesh {
    // Lines that came with the file (an IGES wireframe) and have no group yet belong to no part.
    let grouped: usize = mesh.line_groups.iter().map(|g| g.count).sum();
    if grouped < mesh.lines.len() && mesh.line_groups.is_empty() {
        mesh.line_groups.push(LineGroup { start: 0, count: mesh.lines.len(), part: -1 });
    }
    if mesh.triangles() <= EDGE_LIMIT {
        // Build 65: edges part by part, so hiding a part hides its edges, and no edge is drawn
        // where two parts touch.
        let mut order: Vec<i32> = Vec::new();
        for g in &mesh.groups {
            if !order.contains(&g.part) {
                order.push(g.part);
            }
        }
        for part in order {
            let mut tris = Vec::new();
            for g in mesh.groups.iter().filter(|g| g.part == part) {
                tris.extend_from_slice(&mesh.tris[g.start..g.start + g.count]);
            }
            let edges = feature_edges(&tris);
            if !edges.is_empty() {
                mesh.line_groups.push(LineGroup { start: mesh.lines.len(), count: edges.len(), part });
                mesh.lines.extend_from_slice(&edges);
            }
        }
    } else {
        mesh.edges_left_out = true;
    }
    mesh
}

/* ---------- STL ---------- */

fn read_stl(path: &Path) -> Result<Mesh, String> {
    let data = fs::read(path).map_err(|e| format!("Windows won't open it: {e}"))?;
    let tris = parse_stl(&data)?;
    Ok(Mesh::from_colored(vec![(NO_COLOR, tris)]))
}

pub fn parse_stl(data: &[u8]) -> Result<Vec<f32>, String> {
    // A binary STL is an 80-byte header, a triangle count, then 50 bytes per triangle. Some binary
    // files start with "solid" too, so the size decides.
    if data.len() >= 84 {
        let n = u32::from_le_bytes([data[80], data[81], data[82], data[83]]) as usize;
        if n > 0 && data.len() >= 84 + n * 50 && data.len() <= 84 + n * 50 + 512 {
            if n > MAX_TRIANGLES {
                return Err(too_many());
            }
            let mut out = Vec::with_capacity(n * 9);
            for i in 0..n {
                let rec = &data[84 + i * 50..84 + i * 50 + 50];
                for k in 0..9 {
                    let o = 12 + k * 4;
                    out.push(f32::from_le_bytes([rec[o], rec[o + 1], rec[o + 2], rec[o + 3]]));
                }
            }
            return Ok(out);
        }
    }
    let text = String::from_utf8_lossy(data);
    let mut out = Vec::new();
    let mut corner = 0;
    for line in text.lines() {
        let mut it = line.split_whitespace();
        if it.next() != Some("vertex") {
            continue;
        }
        let v: Vec<f32> = it.take(3).map(|s| s.parse().unwrap_or(0.0)).collect();
        if v.len() != 3 {
            return Err("This STL file is damaged.".into());
        }
        out.extend_from_slice(&v);
        corner += 1;
        if corner % 3 == 0 && corner / 3 > MAX_TRIANGLES {
            return Err(too_many());
        }
    }
    out.truncate(out.len() / 9 * 9);
    if out.is_empty() {
        return Err("This doesn't look like an STL file.".into());
    }
    Ok(out)
}

/* ---------- OBJ ---------- */

fn read_obj(path: &Path) -> Result<Mesh, String> {
    let data = fs::read(path).map_err(|e| format!("Windows won't open it: {e}"))?;
    let named = parse_obj_parts(&String::from_utf8_lossy(&data))?;
    // Build 65: named objects ("o") or groups ("g") become parts, when there are two or more.
    if named.len() < 2 {
        return Ok(Mesh::from_colored(named.into_iter().map(|(_, t)| (NO_COLOR, t)).collect()));
    }
    let parts = named.iter().map(|(n, _)| Part { name: n.clone(), parent: -1 }).collect();
    Ok(Mesh::from_parts(named.into_iter().enumerate().map(|(i, (_, t))| (NO_COLOR, i as i32, t)).collect(), parts))
}

#[cfg(test)]
pub fn parse_obj(text: &str) -> Result<Vec<f32>, String> {
    Ok(parse_obj_parts(text)?.into_iter().flat_map(|(_, t)| t).collect())
}

/// The triangles of an OBJ file, by the object or group they are in (in the order they first come).
pub fn parse_obj_parts(text: &str) -> Result<Vec<(String, Vec<f32>)>, String> {
    let mut v: Vec<[f32; 3]> = Vec::new();
    let mut named: Vec<(String, Vec<f32>)> = vec![(String::new(), Vec::new())];
    let mut current = 0usize;
    let mut total = 0usize;
    let mut has_o = false;
    let mut face: Vec<usize> = Vec::new();
    for line in text.lines() {
        let line = line.trim_start();
        let name_of = |rest: &str| rest.trim().to_string();
        if let Some(rest) = line.strip_prefix("o ").or_else(|| line.strip_prefix("o\t")) {
            has_o = true;
            let n = name_of(rest);
            current = named.iter().position(|(k, _)| *k == n).unwrap_or_else(|| {
                named.push((n, Vec::new()));
                named.len() - 1
            });
        } else if let Some(rest) = line.strip_prefix("g ").or_else(|| line.strip_prefix("g\t")) {
            // Groups name parts only in files without objects.
            if !has_o {
                let n = name_of(rest);
                current = named.iter().position(|(k, _)| *k == n).unwrap_or_else(|| {
                    named.push((n, Vec::new()));
                    named.len() - 1
                });
            }
        } else if let Some(rest) = line.strip_prefix("v ").or_else(|| line.strip_prefix("v\t")) {
            let p: Vec<f32> = rest.split_whitespace().take(3).map(|s| s.parse().unwrap_or(0.0)).collect();
            if p.len() == 3 {
                v.push([p[0], p[1], p[2]]);
            }
        } else if let Some(rest) = line.strip_prefix("f ").or_else(|| line.strip_prefix("f\t")) {
            face.clear();
            for tok in rest.split_whitespace() {
                // "7", "7/2", "7//3" or "7/2/3"; negative numbers count back from the last corner.
                let Ok(i) = tok.split('/').next().unwrap_or("").parse::<i64>() else { continue };
                let idx = if i > 0 { i - 1 } else { v.len() as i64 + i };
                if idx >= 0 && (idx as usize) < v.len() {
                    face.push(idx as usize);
                }
            }
            // A face with more corners is cut into triangles from its first corner.
            let out = &mut named[current].1;
            for k in 1..face.len().saturating_sub(1) {
                for &c in &[face[0], face[k], face[k + 1]] {
                    out.extend_from_slice(&v[c]);
                }
                total += 1;
                if total > MAX_TRIANGLES {
                    return Err(too_many());
                }
            }
        }
    }
    named.retain(|(_, t)| !t.is_empty());
    if named.is_empty() {
        return Err("This OBJ file has no faces to show.".into());
    }
    for (i, (n, _)) in named.iter_mut().enumerate() {
        if n.is_empty() {
            *n = format!("Part {}", i + 1);
        }
    }
    Ok(named)
}

/* ---------- 3MF ---------- */

const MAX_ENTRY: u64 = 256 * 1024 * 1024;
const MAX_TOTAL: u64 = 512 * 1024 * 1024;

/// A 3D-printing file: a ZIP with XML model files. Objects can be made of components in other model
/// files, as Bambu Studio and PrusaSlicer write them; colors come from base materials and color groups.
fn read_3mf(path: &Path) -> Result<Mesh, String> {
    let f = File::open(path).map_err(|e| format!("Windows won't open it: {e}"))?;
    let mut z = zip::ZipArchive::new(BufReader::new(f)).map_err(|_| "This 3MF file can't be opened.".to_string())?;
    let mut total = 0u64;
    let mut parts: HashMap<String, ThreeMfPart> = HashMap::new();
    let mut load = |z: &mut zip::ZipArchive<BufReader<File>>, name: &str, parts: &mut HashMap<String, ThreeMfPart>| -> Result<bool, String> {
        let name = name.trim_start_matches('/').to_string();
        if parts.contains_key(&name) {
            return Ok(true);
        }
        let Ok(mut e) = z.by_name(&name) else { return Ok(false) };
        if e.size() > MAX_ENTRY || total + e.size() > MAX_TOTAL {
            return Err("This 3MF file is too large to show here.".into());
        }
        let mut s = String::with_capacity(e.size() as usize);
        e.read_to_string(&mut s).map_err(|_| "This 3MF file is damaged.".to_string())?;
        total += s.len() as u64;
        parts.insert(name, ThreeMfPart::parse(&s));
        Ok(true)
    };
    let mut root = "3D/3dmodel.model".to_string();
    if let Ok(mut e) = z.by_name("_rels/.rels") {
        let mut s = String::new();
        if e.read_to_string(&mut s).is_ok() {
            for t in Tags::new(&s) {
                if t.name.ends_with("Relationship") && t.attr("Type").is_some_and(|ty| ty.ends_with("/3dmodel")) {
                    if let Some(target) = t.attr("Target") {
                        root = target.trim_start_matches('/').to_string();
                        break;
                    }
                }
            }
        }
    }
    if !load(&mut z, &root, &mut parts)? {
        return Err("This 3MF file has no 3D model in it.".into());
    }
    let unit = parts[&root].unit;
    let items = parts[&root].items.clone();

    let mut groups: Vec<(u32, i32, Vec<f32>)> = Vec::new();
    let mut slot: HashMap<(u32, i32), usize> = HashMap::new();
    let mut tree: Vec<Part> = Vec::new();
    let mut count = 0usize;
    // Depth-first, with the files each component needs loaded on the way. Build 65: each placed
    // object is a part, under the object it is a component of.
    let mut stack: Vec<(String, String, Mat, u32, i32)> = items.into_iter().map(|(id, m)| (root.clone(), id, m, 0, -1)).collect();
    stack.reverse();
    while let Some((file, id, m, depth, parent)) = stack.pop() {
        if depth > 16 || !load(&mut z, &file, &mut parts)? {
            continue;
        }
        let Some(obj) = parts[&file].objects.get(&id) else { continue };
        let part = tree.len() as i32;
        tree.push(Part { name: obj.name.clone().unwrap_or_else(|| format!("Object {id}")), parent });
        let n = obj.verts.len() / 3;
        let placed: Vec<[f32; 3]> = (0..n).map(|i| m.apply([obj.verts[i * 3], obj.verts[i * 3 + 1], obj.verts[i * 3 + 2]], unit)).collect();
        for t in &obj.tris {
            if t.0 >= n || t.1 >= n || t.2 >= n {
                continue;
            }
            count += 1;
            if count > MAX_TRIANGLES {
                return Err(too_many());
            }
            let g = *slot.entry((t.3, part)).or_insert_with(|| {
                groups.push((t.3, part, Vec::new()));
                groups.len() - 1
            });
            let dst = &mut groups[g].2;
            for c in [t.0, t.1, t.2] {
                dst.extend_from_slice(&placed[c]);
            }
        }
        for c in obj.comps.iter().rev() {
            let f = c.path.clone().map(|p| p.trim_start_matches('/').to_string()).unwrap_or_else(|| file.clone());
            stack.push((f, c.object.clone(), m.mul(&c.m), depth + 1, part));
        }
    }
    // A single part with triangles is no assembly: no parts list.
    let mut filled: Vec<i32> = groups.iter().filter(|g| !g.2.is_empty()).map(|g| g.1).collect();
    filled.sort_unstable();
    filled.dedup();
    if filled.len() < 2 {
        tree.clear();
        for g in &mut groups {
            g.1 = -1;
        }
    }
    Ok(Mesh::from_parts(groups, tree))
}

/// A 3MF transform: where the three axes go, then the shift (12 numbers).
#[derive(Clone, Copy, Debug)]
struct Mat([f64; 12]);

impl Mat {
    const ID: Mat = Mat([1., 0., 0., 0., 1., 0., 0., 0., 1., 0., 0., 0.]);
    fn parse(s: Option<&str>) -> Mat {
        let Some(s) = s else { return Mat::ID };
        let v: Vec<f64> = s.split_whitespace().filter_map(|x| x.parse().ok()).collect();
        if v.len() != 12 {
            return Mat::ID;
        }
        let mut a = [0.0; 12];
        a.copy_from_slice(&v);
        Mat(a)
    }
    /// A point as a row times this matrix.
    fn point(&self, p: [f64; 3]) -> [f64; 3] {
        let m = &self.0;
        [
            p[0] * m[0] + p[1] * m[3] + p[2] * m[6] + m[9],
            p[0] * m[1] + p[1] * m[4] + p[2] * m[7] + m[10],
            p[0] * m[2] + p[1] * m[5] + p[2] * m[8] + m[11],
        ]
    }
    fn apply(&self, p: [f32; 3], unit: f64) -> [f32; 3] {
        let q = self.point([p[0] as f64, p[1] as f64, p[2] as f64]);
        [(q[0] * unit) as f32, (q[1] * unit) as f32, (q[2] * unit) as f32]
    }
    /// The inner transform first (`inner`), then this one.
    fn mul(&self, inner: &Mat) -> Mat {
        let axis = |i: usize| -> [f64; 3] {
            let a = &inner.0;
            let v = [a[i * 3], a[i * 3 + 1], a[i * 3 + 2]];
            let o = self.point([0., 0., 0.]);
            let p = self.point(v);
            [p[0] - o[0], p[1] - o[1], p[2] - o[2]]
        };
        let (x, y, z) = (axis(0), axis(1), axis(2));
        let t = self.point([inner.0[9], inner.0[10], inner.0[11]]);
        Mat([x[0], x[1], x[2], y[0], y[1], y[2], z[0], z[1], z[2], t[0], t[1], t[2]])
    }
}

struct Comp {
    object: String,
    path: Option<String>,
    m: Mat,
}

#[derive(Default)]
struct Obj {
    name: Option<String>,
    verts: Vec<f32>,
    tris: Vec<(usize, usize, usize, u32)>,
    comps: Vec<Comp>,
}

struct ThreeMfPart {
    objects: HashMap<String, Obj>,
    items: Vec<(String, Mat)>,
    /// Millimetres per model unit.
    unit: f64,
}

impl ThreeMfPart {
    fn parse(s: &str) -> ThreeMfPart {
        let mut p = ThreeMfPart { objects: HashMap::new(), items: Vec::new(), unit: 1.0 };
        let mut colors: HashMap<String, Vec<u32>> = HashMap::new();
        let mut open_colors: Option<(String, Vec<u32>)> = None;
        let mut open: Option<(String, Obj, Option<String>, u32)> = None;
        for t in Tags::new(s) {
            match (t.name, t.end) {
                ("model", false) => {
                    p.unit = match t.attr("unit").unwrap_or("millimeter") {
                        "micron" => 0.001,
                        "centimeter" => 10.0,
                        "inch" => 25.4,
                        "foot" => 304.8,
                        "meter" => 1000.0,
                        _ => 1.0,
                    }
                }
                ("basematerials" | "colorgroup", false) => open_colors = Some((t.attr("id").unwrap_or("").to_string(), Vec::new())),
                ("basematerials" | "colorgroup", true) => {
                    if let Some((id, list)) = open_colors.take() {
                        colors.insert(id, list);
                    }
                }
                ("base", false) => {
                    if let Some((_, l)) = open_colors.as_mut() {
                        l.push(hex_color(t.attr("displaycolor")).unwrap_or(0xC8C8C8));
                    }
                }
                ("color", false) => {
                    if let Some((_, l)) = open_colors.as_mut() {
                        l.push(hex_color(t.attr("color")).unwrap_or(0xC8C8C8));
                    }
                }
                ("object", false) => {
                    let pid = t.attr("pid").map(str::to_string);
                    let ink = pick(&colors, pid.as_deref(), t.attr("pindex")).unwrap_or(NO_COLOR);
                    let obj = Obj { name: t.attr("name").filter(|n| !n.trim().is_empty()).map(|n| unescape(n.trim())), ..Default::default() };
                    open = Some((t.attr("id").unwrap_or("").to_string(), obj, pid, ink));
                    if t.closed {
                        if let Some((id, o, _, _)) = open.take() {
                            p.objects.insert(id, o);
                        }
                    }
                }
                ("object", true) => {
                    if let Some((id, o, _, _)) = open.take() {
                        p.objects.insert(id, o);
                    }
                }
                ("vertex", false) => {
                    if let Some((_, o, _, _)) = open.as_mut() {
                        for k in ["x", "y", "z"] {
                            o.verts.push(t.attr(k).and_then(|v| v.parse().ok()).unwrap_or(0.0));
                        }
                    }
                }
                ("triangle", false) => {
                    if let Some((_, o, pid, ink)) = open.as_mut() {
                        let ix = |k| t.attr(k).and_then(|v: &str| v.parse::<usize>().ok());
                        if let (Some(a), Some(b), Some(c)) = (ix("v1"), ix("v2"), ix("v3")) {
                            let own = if t.attr("p1").is_some() { pick(&colors, t.attr("pid").or(pid.as_deref()), t.attr("p1")) } else { None };
                            o.tris.push((a, b, c, own.unwrap_or(*ink)));
                        }
                    }
                }
                ("component", false) => {
                    if let (Some((_, o, _, _)), Some(id)) = (open.as_mut(), t.attr("objectid")) {
                        o.comps.push(Comp { object: id.to_string(), path: t.attr("path").map(str::to_string), m: Mat::parse(t.attr("transform")) });
                    }
                }
                ("item", false) => {
                    if let Some(id) = t.attr("objectid") {
                        p.items.push((id.to_string(), Mat::parse(t.attr("transform"))));
                    }
                }
                _ => {}
            }
        }
        p
    }
}

/// XML's five escapes, for names.
pub(crate) fn unescape(s: &str) -> String {
    s.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&apos;", "'").replace("&amp;", "&")
}

fn pick(colors: &HashMap<String, Vec<u32>>, group: Option<&str>, index: Option<&str>) -> Option<u32> {
    let list = colors.get(group?)?;
    list.get(index.unwrap_or("0").parse::<usize>().ok()?).copied()
}

/// "#RRGGBB" or "#RRGGBBAA".
fn hex_color(s: Option<&str>) -> Option<u32> {
    let h = s?.trim().trim_start_matches('#');
    if h.len() != 6 && h.len() != 8 {
        return None;
    }
    u32::from_str_radix(&h[..6], 16).ok()
}

/// Just enough XML for 3MF: each tag's name (without its namespace prefix), its attributes, and
/// whether it ends an element or closes itself.
pub(crate) struct Tag<'a> {
    pub(crate) name: &'a str,
    pub(crate) end: bool,
    pub(crate) closed: bool,
    attrs: Vec<(&'a str, &'a str)>,
}

impl<'a> Tag<'a> {
    /// An attribute by name; a prefixed one ("p:path") also answers to its plain name.
    pub(crate) fn attr(&self, k: &str) -> Option<&'a str> {
        self.attrs.iter().find(|(n, _)| *n == k || n.rsplit(':').next() == Some(k)).map(|(_, v)| *v)
    }
}

pub(crate) struct Tags<'a> {
    s: &'a str,
    i: usize,
}

impl<'a> Tags<'a> {
    pub(crate) fn new(s: &'a str) -> Self {
        Tags { s, i: 0 }
    }
}

impl<'a> Iterator for Tags<'a> {
    type Item = Tag<'a>;
    fn next(&mut self) -> Option<Tag<'a>> {
        loop {
            let start = self.i + self.s[self.i..].find('<')?;
            let end = start + self.s[start..].find('>')?;
            self.i = end + 1;
            let mut body = &self.s[start + 1..end];
            if body.starts_with('?') || body.starts_with('!') {
                // Declarations and comments; a comment with ">" inside is skipped to its real end.
                if body.starts_with("!--") && !body.ends_with("--") {
                    self.i = start + self.s[start..].find("-->").map(|k| k + 3)?;
                }
                continue;
            }
            let end_tag = body.starts_with('/');
            if end_tag {
                body = &body[1..];
            }
            let closed = body.ends_with('/');
            if closed {
                body = &body[..body.len() - 1];
            }
            let name_end = body.find(|c: char| c.is_whitespace()).unwrap_or(body.len());
            let full = &body[..name_end];
            let name = full.rsplit(':').next().unwrap_or(full);
            let mut attrs = Vec::new();
            let rest = &body[name_end..];
            let rb = rest.as_bytes();
            let mut j = 0;
            while j < rb.len() {
                while j < rb.len() && rb[j].is_ascii_whitespace() {
                    j += 1;
                }
                let ks = j;
                while j < rb.len() && rb[j] != b'=' && !rb[j].is_ascii_whitespace() {
                    j += 1;
                }
                let key = &rest[ks..j];
                while j < rb.len() && (rb[j].is_ascii_whitespace() || rb[j] == b'=') {
                    j += 1;
                }
                if j >= rb.len() || (rb[j] != b'"' && rb[j] != b'\'') {
                    break;
                }
                let q = rb[j];
                j += 1;
                let vs = j;
                while j < rb.len() && rb[j] != q {
                    j += 1;
                }
                attrs.push((key, &rest[vs..j.min(rb.len())]));
                j += 1;
            }
            return Some(Tag { name, end: end_tag, closed, attrs });
        }
    }
}

/* ---------- edges ---------- */

/// Lines where two triangles meet at a sharp angle, and the open borders of the surface.
pub fn feature_edges(tris: &[f32]) -> Vec<f32> {
    let n = tris.len() / 9;
    let mut ids: HashMap<[u32; 3], u32> = HashMap::with_capacity(n * 2);
    let mut pts: Vec<[f32; 3]> = Vec::new();
    let mut corner = |p: [f32; 3]| -> u32 {
        let key = [p[0].to_bits(), p[1].to_bits(), p[2].to_bits()];
        *ids.entry(key).or_insert_with(|| {
            pts.push(p);
            (pts.len() - 1) as u32
        })
    };
    let mut normals: Vec<[f32; 3]> = Vec::with_capacity(n);
    let mut tri_ids: Vec<[u32; 3]> = Vec::with_capacity(n);
    for t in 0..n {
        let p = |k: usize| [tris[t * 9 + k * 3], tris[t * 9 + k * 3 + 1], tris[t * 9 + k * 3 + 2]];
        let (a, b, c) = (p(0), p(1), p(2));
        tri_ids.push([corner(a), corner(b), corner(c)]);
        let u = [b[0] - a[0], b[1] - a[1], b[2] - a[2]];
        let v = [c[0] - a[0], c[1] - a[1], c[2] - a[2]];
        let mut nrm = [u[1] * v[2] - u[2] * v[1], u[2] * v[0] - u[0] * v[2], u[0] * v[1] - u[1] * v[0]];
        let len = (nrm[0] * nrm[0] + nrm[1] * nrm[1] + nrm[2] * nrm[2]).sqrt();
        if len > 0.0 && len.is_finite() {
            nrm = [nrm[0] / len, nrm[1] / len, nrm[2] / len];
        } else {
            nrm = [0.0; 3];
        }
        normals.push(nrm);
    }
    // Each edge: the first triangle that has it, and whether it has been settled.
    let mut seen: HashMap<(u32, u32), (u32, bool)> = HashMap::with_capacity(n * 2);
    let mut out = Vec::new();
    let push = |a: u32, b: u32, out: &mut Vec<f32>| {
        out.extend_from_slice(&pts[a as usize]);
        out.extend_from_slice(&pts[b as usize]);
    };
    for (t, ids) in tri_ids.iter().enumerate() {
        for k in 0..3 {
            let (a, b) = (ids[k], ids[(k + 1) % 3]);
            if a == b {
                continue;
            }
            let key = (a.min(b), a.max(b));
            match seen.get_mut(&key) {
                None => {
                    seen.insert(key, (t as u32, false));
                }
                Some(e) if !e.1 => {
                    e.1 = true;
                    let (p, q) = (normals[e.0 as usize], normals[t]);
                    let flat = p == [0.0; 3] || q == [0.0; 3];
                    if !flat && p[0] * q[0] + p[1] * q[1] + p[2] * q[2] < EDGE_COS {
                        push(key.0, key.1, &mut out);
                    }
                }
                Some(_) => {}
            }
        }
    }
    // Edges with only one triangle: the border of an open surface.
    for (key, (_, done)) in &seen {
        if !done {
            push(key.0, key.1, &mut out);
        }
    }
    out
}

/* ---------- STEP and IGES, through nx-cad.exe ---------- */

/// `nx-cad.exe` sits beside the engine.
fn helper_path() -> Option<PathBuf> {
    let exe = std::env::current_exe().ok()?;
    let p = exe.with_file_name(if cfg!(windows) { "nx-cad.exe" } else { "nx-cad" });
    p.is_file().then_some(p)
}

static CAD_GATE: Mutex<()> = Mutex::new(());

fn temp_file(what: &str, ext: &str) -> PathBuf {
    std::env::temp_dir().join(format!("nx-{what}-{}-{}.{ext}", std::process::id(), std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0)))
}

/// Runs the helper with no window, stopping it after `limit`. `None` when it ran out of time.
fn run_helper(helper: &Path, args: &[&std::ffi::OsStr], limit: Duration) -> Result<Option<std::process::ExitStatus>, String> {
    let mut cmd = std::process::Command::new(helper);
    cmd.args(args);
    cmd.stdin(std::process::Stdio::null()).stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    let started = Instant::now();
    let mut child = cmd.spawn().map_err(|e| format!("The 3D reader didn't start: {e}"))?;
    loop {
        match child.try_wait() {
            Ok(Some(s)) => return Ok(Some(s)),
            Ok(None) if started.elapsed() > limit => {
                let _ = child.kill();
                let _ = child.wait();
                return Ok(None);
            }
            Ok(None) => std::thread::sleep(Duration::from_millis(50)),
            Err(_) => return Ok(None),
        }
    }
}

fn wait_text(d: Duration) -> String {
    match d.as_secs() {
        60 => "1 minute".into(),
        s if s % 60 == 0 => format!("{} minutes", s / 60),
        s => format!("{s} seconds"),
    }
}

fn read_cad(path: &Path, kind: Kind) -> Result<Mesh, String> {
    read_cad_with(path, kind, &CAD_GATE, CAD_TIMEOUT)
}

fn read_cad_with(path: &Path, kind: Kind, gate: &Mutex<()>, limit: Duration) -> Result<Mesh, String> {
    let helper = helper_path().ok_or("STEP and IGES files need the 3D reader (nx-cad.exe), which isn't installed. Install the latest setup.")?;
    let _one = gate.lock().unwrap_or_else(|p| p.into_inner());
    let out = temp_file("cad", "bin");
    let most = MAX_TRIANGLES.to_string();
    let started = Instant::now();
    let format = std::ffi::OsStr::new(if kind == Kind::Iges { "1" } else { "0" });
    let status = run_helper(&helper, &[format, path.as_os_str(), out.as_os_str(), std::ffi::OsStr::new(&most)], limit)?;
    let data = fs::read(&out);
    let _ = fs::remove_file(&out);
    let Some(status) = status else {
        crate::nxlog::log(&format!("3D reader stopped after {} s: {}", limit.as_secs(), path.display()));
        return Err(format!("This model took too long to read (over {}).", wait_text(limit)));
    };
    crate::nxlog::log(&format!("3D reader: {} in {} ms ({status})", path.display(), started.elapsed().as_millis()));
    let data = data.map_err(|_| "The 3D reader stopped without an answer. The file may be damaged.".to_string())?;
    decode_cad(&data)
}

/// The helper's answer: `NXC2`, i32 status, u32 triangle floats, u32 line floats, u32 span count,
/// u32 part count, spans (i32 part, i32 color or -1, i32 is-line, u32 first float, u32 float count),
/// parts (i32 parent, u32 name length, the name, padded to 4 bytes), then floats.
pub fn decode_cad(d: &[u8]) -> Result<Mesh, String> {
    let bad = || "The 3D reader's answer is damaged.".to_string();
    if d.len() < 20 || &d[..4] != b"NXC2" {
        return Err(bad());
    }
    let w = |i: usize| -> Option<u32> { d.get(i..i + 4).map(|b| u32::from_le_bytes([b[0], b[1], b[2], b[3]])) };
    let status = w(4).ok_or_else(bad)? as i32;
    match status {
        0 => {}
        2 => return Err("This file has no shapes to show.".into()),
        3 => return Err(too_many()),
        4 => return Err("There isn't enough memory to show this model.".into()),
        _ => return Err("This file can't be read. It may be damaged or use a version the reader doesn't know.".into()),
    }
    let (nt, nl, ns, np) = (w(8).ok_or_else(bad)? as usize, w(12).ok_or_else(bad)? as usize, w(16).ok_or_else(bad)? as usize, w(20).ok_or_else(bad)? as usize);
    let mut at = 24 + ns.checked_mul(20).ok_or_else(bad)?;
    let mut parts = Vec::with_capacity(np.min(1 << 16));
    for _ in 0..np {
        let parent = w(at).ok_or_else(bad)? as i32;
        let len = w(at + 4).ok_or_else(bad)? as usize;
        let name = d.get(at + 8..at + 8 + len).ok_or_else(bad)?;
        parts.push(Part { name: String::from_utf8_lossy(name).into_owned(), parent: if parent >= 0 && (parent as usize) < np { parent } else { -1 } });
        at += 8 + len.div_ceil(4) * 4;
    }
    let floats_at = at;
    if d.len() != floats_at + (nt + nl) * 4 {
        return Err(bad());
    }
    let f = |i: usize| f32::from_le_bytes([d[i], d[i + 1], d[i + 2], d[i + 3]]);
    let tris: Vec<f32> = (0..nt).map(|k| f(floats_at + k * 4)).collect();
    let lines: Vec<f32> = (0..nl).map(|k| f(floats_at + (nt + k) * 4)).collect();
    let mut m = Mesh { tris, lines, ..Default::default() };
    // One part alone is no assembly.
    let many = np > 1;
    for s in 0..ns {
        let o = 24 + s * 20;
        let part = w(o).ok_or_else(bad)? as i32;
        let part = if many && part >= 0 && (part as usize) < np { part } else { -1 };
        let color = w(o + 4).ok_or_else(bad)? as i32;
        let is_line = w(o + 8).ok_or_else(bad)? != 0;
        let (start, count) = (w(o + 12).ok_or_else(bad)? as usize, w(o + 16).ok_or_else(bad)? as usize);
        if is_line {
            if start + count <= nl {
                m.line_groups.push(LineGroup { start, count, part });
            }
            continue;
        }
        if start + count > nt {
            continue;
        }
        m.groups.push(Group { color: if color < 0 { NO_COLOR } else { color as u32 & 0xFF_FFFF }, start, count, part });
    }
    if m.groups.is_empty() && nt > 0 {
        m.groups.push(Group { color: NO_COLOR, start: 0, count: nt, part: -1 });
    }
    let lined: usize = m.line_groups.iter().map(|g| g.count).sum();
    if lined != nl {
        m.line_groups = if nl > 0 { vec![LineGroup { start: 0, count: nl, part: -1 }] } else { Vec::new() };
    }
    if many {
        m.parts = parts;
    }
    Ok(m)
}

/* ---------- OpenSCAD (build 66), through nx-cad.exe ---------- */

fn no_helper() -> String {
    "OpenSCAD files need the 3D reader (nx-cad.exe), which isn't installed. Install the latest setup.".into()
}

/// The file's size and change time, so a save can tell whether someone else changed it since it was opened.
pub fn stamp(path: &Path) -> String {
    let Ok(m) = fs::metadata(path) else { return String::new() };
    let t = m.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_nanos()).unwrap_or(0);
    format!("{}-{t}", m.len())
}

/// The Customizer's values, as the helper reads them: a JSON object of name to value.
fn clean_set(set: &str) -> String {
    match serde_json::from_str::<serde_json::Value>(set) {
        Ok(v @ serde_json::Value::Object(_)) => v.to_string(),
        _ => "{}".into(),
    }
}

fn info_json(raw: Option<Vec<u8>>, error: Option<String>) -> serde_json::Value {
    let mut v = raw.and_then(|d| serde_json::from_slice::<serde_json::Value>(&d).ok()).filter(|v| v.is_object()).unwrap_or_else(|| serde_json::json!({}));
    for k in ["params", "console"] {
        if !v.get(k).map(|x| x.is_array()).unwrap_or(false) {
            v[k] = serde_json::json!([]);
        }
    }
    if let Some(e) = error {
        if v.get("error").map(|x| x.is_null()).unwrap_or(true) {
            v["error"] = serde_json::Value::String(e);
        }
    }
    if v.get("error").is_none() {
        v["error"] = serde_json::Value::Null;
    }
    v
}

/// Draws an OpenSCAD file with the Customizer's values `set` (JSON). The info (parameters, echo lines,
/// error) comes back even when the model can't be drawn, so the Customizer stays usable.
pub fn read_scad(path: &Path, set: &str) -> (Result<Mesh, String>, serde_json::Value) {
    read_scad_with(path, set, &CAD_GATE, CAD_TIMEOUT)
}

fn read_scad_with(path: &Path, set: &str, gate: &Mutex<()>, limit: Duration) -> (Result<Mesh, String>, serde_json::Value) {
    let Some(helper) = helper_path() else {
        return (Err(no_helper()), info_json(None, Some(no_helper())));
    };
    let _one = gate.lock().unwrap_or_else(|p| p.into_inner());
    let (out, info, set_file) = (temp_file("scad", "bin"), temp_file("scad", "json"), temp_file("scad-set", "json"));
    if let Err(e) = fs::write(&set_file, clean_set(set)) {
        let msg = format!("The 3D reader couldn't start: {e}");
        return (Err(msg.clone()), info_json(None, Some(msg)));
    }
    let most = MAX_TRIANGLES.to_string();
    let started = Instant::now();
    let args = [std::ffi::OsStr::new("--scad"), path.as_os_str(), out.as_os_str(), info.as_os_str(), set_file.as_os_str(), std::ffi::OsStr::new(&most)];
    let status = run_helper(&helper, &args, limit);
    let (data, raw) = (fs::read(&out), fs::read(&info).ok());
    for f in [&out, &info, &set_file] {
        let _ = fs::remove_file(f);
    }
    let result = match status {
        Err(e) => Err(e),
        Ok(None) => {
            crate::nxlog::log(&format!("OpenSCAD stopped after {} s: {}", limit.as_secs(), path.display()));
            Err(format!("This OpenSCAD file took too long to draw (over {}).", wait_text(limit)))
        }
        Ok(Some(st)) => {
            crate::nxlog::log(&format!("OpenSCAD: {} in {} ms ({st})", path.display(), started.elapsed().as_millis()));
            match data {
                Ok(d) => decode_cad(&d),
                Err(_) => Err("The 3D reader stopped without an answer. The file may use more memory than the PC has.".into()),
            }
        }
    };
    let mut info = info_json(raw, result.as_ref().err().cloned());
    // The helper's own words win over the general ones ("This file has no shapes to show.").
    let result = match (&result, info.get("error").and_then(|e| e.as_str())) {
        (Ok(_), Some(e)) if !e.is_empty() => Err(e.to_string()),
        (Err(_), Some(e)) if !e.is_empty() => Err(e.to_string()),
        _ => result,
    };
    info["stamp"] = serde_json::Value::String(stamp(path));
    (result, info)
}

fn scad_reply(path: &Path, set: &str) -> Vec<u8> {
    let (result, info) = read_scad(path, set);
    let mesh = match result {
        Ok(m) if !(m.tris.is_empty() && m.lines.is_empty()) => finish(m),
        _ => Mesh::default(),
    };
    mesh.encode_with(Some(&info.to_string()))
}

use crate::pc_files::Reply;

fn scad_path(v: &serde_json::Value) -> Result<PathBuf, Reply> {
    let p = PathBuf::from(v.get("path").and_then(|s| s.as_str()).unwrap_or(""));
    let is_scad = p.extension().map(|e| e.to_string_lossy().eq_ignore_ascii_case("scad")).unwrap_or(false);
    if !is_scad {
        return Err(Reply::err(400, "That isn't an OpenSCAD file."));
    }
    if !p.is_file() {
        return Err(Reply::err(404, "That file isn't there any more."));
    }
    Ok(p)
}

/// `model.scad` keeps its presets in `model.json` beside it, as OpenSCAD and the iPhone app do.
pub fn presets_path(scad: &Path) -> PathBuf {
    scad.with_extension("json")
}

fn io_err(e: io::Error) -> Reply {
    match e.kind() {
        io::ErrorKind::PermissionDenied => Reply::err(403, "Windows didn't allow changes in this folder."),
        _ if e.raw_os_error() == Some(112) => Reply::err(507, "There isn't enough space on the drive."),
        _ => Reply::err(500, format!("Couldn't save: {e}")),
    }
}

/// Writes a file beside `target` and then puts it in its place, so a failed write leaves the old file whole.
fn replace_file(target: &Path, data: &[u8]) -> Result<(), Reply> {
    let dir = target.parent().ok_or_else(|| Reply::err(400, "That file has no folder."))?;
    let staged = dir.join(format!(".NX-save-{}-{}", std::process::id(), stamp_now()));
    fs::write(&staged, data).map_err(|e| {
        let _ = fs::remove_file(&staged);
        io_err(e)
    })?;
    fs::rename(&staged, target).map_err(|e| {
        let _ = fs::remove_file(&staged);
        io_err(e)
    })
}

fn stamp_now() -> u128 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0)
}

fn load_presets(scad: &Path) -> Result<serde_json::Value, Reply> {
    let file = presets_path(scad);
    let Ok(data) = fs::read(&file) else { return Ok(serde_json::json!({})) };
    let root: serde_json::Value = serde_json::from_slice(&data).map_err(|_| {
        Reply::err(422, format!("“{}” isn't a presets file OpenSCAD wrote, so it was left alone.", file.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()))
    })?;
    let mut out = serde_json::Map::new();
    if let Some(sets) = root.get("parameterSets").and_then(|s| s.as_object()) {
        for (name, values) in sets {
            if let Some(values) = values.as_object() {
                out.insert(name.clone(), serde_json::Value::Object(values.clone()));
            }
        }
    }
    Ok(serde_json::Value::Object(out))
}

fn save_presets(scad: &Path, sets: &serde_json::Value) -> Result<(), Reply> {
    let sets = sets.as_object().ok_or_else(|| Reply::err(400, "No presets were sent."))?;
    let mut clean = serde_json::Map::new();
    for (name, values) in sets {
        let name = name.trim();
        if name.is_empty() {
            continue;
        }
        if let Some(values) = values.as_object() {
            clean.insert(name.to_string(), serde_json::Value::Object(values.clone()));
        }
    }
    let root = serde_json::json!({ "fileFormatVersion": "1", "parameterSets": clean });
    let text = serde_json::to_string_pretty(&root).unwrap_or_default();
    replace_file(&presets_path(scad), text.as_bytes())
}

/// Writes the Customizer's values into the file itself, on the lines they came from.
fn save_values(scad: &Path, set: &serde_json::Value, opened: &str) -> Result<serde_json::Value, Reply> {
    if !opened.is_empty() && stamp(scad) != opened {
        return Err(Reply::err(409, "This file changed since it was opened, so it wasn't saved. Open it again to see the changes."));
    }
    let helper = helper_path().ok_or_else(|| Reply::err(500, no_helper()))?;
    let (set_file, out, info) = (temp_file("scad-set", "json"), temp_file("scad-save", "scad"), temp_file("scad", "json"));
    let set_text = if set.is_object() { set.to_string() } else { "{}".into() };
    fs::write(&set_file, set_text).map_err(io_err)?;
    let args = [std::ffi::OsStr::new("--scad-save"), scad.as_os_str(), set_file.as_os_str(), out.as_os_str(), info.as_os_str()];
    let status = run_helper(&helper, &args, CAD_TIMEOUT);
    let (data, raw) = (fs::read(&out), fs::read(&info).ok());
    for f in [&set_file, &out, &info] {
        let _ = fs::remove_file(f);
    }
    let info = info_json(raw, None);
    if let Some(e) = info.get("error").and_then(|e| e.as_str()) {
        return Err(Reply::err(422, e));
    }
    match status {
        Ok(Some(st)) if st.success() => {}
        Err(e) => return Err(Reply::err(500, e)),
        _ => return Err(Reply::err(500, "The values couldn't be written into the file.")),
    }
    let data = data.map_err(|_| Reply::err(500, "The values couldn't be written into the file."))?;
    let changed = info.get("changed").and_then(|c| c.as_u64()).unwrap_or(0);
    if changed > 0 {
        if !opened.is_empty() && stamp(scad) != opened {
            return Err(Reply::err(409, "This file changed since it was opened, so it wasn't saved. Open it again to see the changes."));
        }
        replace_file(scad, &data)?;
    }
    Ok(serde_json::json!({ "changed": changed, "stamp": stamp(scad) }))
}

/// Exports STEP, STP or STL beside the source, under a free name ("part.step", "part (2).step", …).
fn export(scad: &Path, set: &serde_json::Value, format: &str) -> Result<serde_json::Value, Reply> {
    let (ext, kind) = match format.to_ascii_lowercase().as_str() {
        "step" => ("step", "step"),
        "stp" => ("stp", "step"),
        "stl" => ("stl", "stl"),
        _ => return Err(Reply::err(400, "Export makes STEP, STP or STL files.")),
    };
    let helper = helper_path().ok_or_else(|| Reply::err(500, no_helper()))?;
    let dir = scad.parent().ok_or_else(|| Reply::err(400, "That file has no folder."))?.to_path_buf();
    let stem = scad.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| "model".into());
    let staged = dir.join(format!(".NX-scad-{}-{}.{ext}", std::process::id(), stamp_now()));
    let (set_file, info) = (temp_file("scad-set", "json"), temp_file("scad", "json"));
    let set_text = if set.is_object() { set.to_string() } else { "{}".into() };
    fs::write(&set_file, set_text).map_err(io_err)?;
    let started = Instant::now();
    let args = [std::ffi::OsStr::new("--scad-export"), scad.as_os_str(), std::ffi::OsStr::new(kind), staged.as_os_str(), info.as_os_str(), set_file.as_os_str()];
    let status = run_helper(&helper, &args, EXPORT_TIMEOUT);
    let raw = fs::read(&info).ok();
    for f in [&set_file, &info] {
        let _ = fs::remove_file(f);
    }
    let info = info_json(raw, None);
    let fail = |r: Reply| {
        let _ = fs::remove_file(&staged);
        Err(r)
    };
    match status {
        Err(e) => return fail(Reply::err(500, e)),
        Ok(None) => return fail(Reply::err(504, "The export took too long (over 10 minutes) and was stopped.")),
        Ok(Some(_)) => {}
    }
    if let Some(e) = info.get("error").and_then(|e| e.as_str()) {
        return fail(Reply::err(422, e));
    }
    if !staged.is_file() {
        return fail(Reply::err(500, "The export stopped without a file. The model may need more memory than the PC has."));
    }
    let target = crate::pc_files::unique_in(&dir, &format!("{stem}.{ext}"), false);
    if let Err(e) = fs::rename(&staged, &target) {
        return fail(io_err(e));
    }
    crate::nxlog::log(&format!("OpenSCAD export: {} in {} ms", target.display(), started.elapsed().as_millis()));
    let name = target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    Ok(serde_json::json!({ "path": target.to_string_lossy(), "name": name, "console": info.get("console").cloned().unwrap_or(serde_json::json!([])) }))
}

/// `POST /_nx_ui/pc/scad/presets`, `scad/presets-save`, `scad/save` and `scad/export`, each with a JSON body
/// that names the file as `path`.
pub fn scad_route(method: &str, sub: &str, body: &[u8]) -> Reply {
    if method != "POST" {
        return Reply::err(405, "Use POST.");
    }
    let v = crate::pc_files::body_json(body).unwrap_or(serde_json::Value::Null);
    let path = match scad_path(&v) {
        Ok(p) => p,
        Err(r) => return r,
    };
    let empty = serde_json::json!({});
    let set = v.get("set").unwrap_or(&empty);
    let result = match sub {
        "scad/presets" => load_presets(&path).map(|sets| serde_json::json!({ "sets": sets })),
        "scad/presets-save" => save_presets(&path, v.get("sets").unwrap_or(&empty)).and_then(|_| load_presets(&path).map(|sets| serde_json::json!({ "sets": sets }))),
        "scad/save" => save_values(&path, set, v.get("stamp").and_then(|s| s.as_str()).unwrap_or("")),
        "scad/export" => export(&path, set, v.get("format").and_then(|s| s.as_str()).unwrap_or("")),
        _ => Err(Reply::err(404, "Not found.")),
    };
    match result {
        Ok(v) => Reply::json(v),
        Err(r) => r,
    }
}

/* ---------- HTTP ---------- */

fn plain<W: Write>(w: &mut W, code: u16, reason: &str, msg: &str) -> io::Result<()> {
    write!(w, "HTTP/1.1 {code} {reason}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n{msg}", msg.len())?;
    w.flush()
}

/// Answers `GET /_nx_ui/pc/model?path=…`.
pub fn serve_model<W: Write>(head: &HttpRequestHead, w: &mut W) -> io::Result<()> {
    let path = Path::new(head.query.get("path").map(|s| s.as_str()).unwrap_or(""));
    if !path.is_file() {
        return plain(w, 404, "Not Found", "That file isn't there any more.");
    }
    let started = Instant::now();
    if kind_of(path) == Some(Kind::Scad) {
        // Build 66: always an answer with the Customizer's parameters, also when the model can't be drawn.
        let body = scad_reply(path, head.query.get("set").map(|s| s.as_str()).unwrap_or("{}"));
        crate::nxlog::log(&format!("3D view: OpenSCAD {} in {} ms", path.display(), started.elapsed().as_millis()));
        write!(w, "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n", body.len())?;
        w.write_all(&body)?;
        return w.flush();
    }
    match read(path) {
        Ok(m) => {
            let body = m.encode();
            crate::nxlog::log(&format!("3D view: {} triangles from {} in {} ms", m.triangles(), path.display(), started.elapsed().as_millis()));
            write!(w, "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n", body.len())?;
            w.write_all(&body)?;
            w.flush()
        }
        Err(msg) => plain(w, 422, "Unprocessable Entity", &msg),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn cube_stl_ascii() -> String {
        // Two triangles of one square side are enough to test reading.
        "solid t\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 0 0\nvertex 1 1 0\nendloop\nendfacet\nfacet normal 0 0 1\nouter loop\nvertex 0 0 0\nvertex 1 1 0\nvertex 0 1 0\nendloop\nendfacet\nendsolid t\n".into()
    }

    #[test]
    fn reads_text_and_binary_stl() {
        let t = parse_stl(cube_stl_ascii().as_bytes()).unwrap();
        assert_eq!(t.len(), 18);
        let mut b = vec![0u8; 80];
        b.extend_from_slice(&1u32.to_le_bytes());
        b.extend_from_slice(&[0u8; 12]);
        for v in [0f32, 0., 0., 2., 0., 0., 0., 3., 0.] {
            b.extend_from_slice(&v.to_le_bytes());
        }
        b.extend_from_slice(&[0, 0]);
        let t = parse_stl(&b).unwrap();
        assert_eq!(t, vec![0., 0., 0., 2., 0., 0., 0., 3., 0.]);
        assert!(parse_stl(b"hello").is_err());
    }

    #[test]
    fn reads_obj_with_quads_and_negative_corners() {
        let t = parse_obj("# q\nv 0 0 0\nv 1 0 0\nv 1 1 0\nv 0 1 0\nf 1/1/1 2/2/2 3//3 4\nf -4 -3 -2\n").unwrap();
        assert_eq!(t.len(), 27);
        assert_eq!(&t[9..18], &[0., 0., 0., 1., 1., 0., 0., 1., 0.]);
    }

    #[test]
    fn edges_of_a_flat_square_are_its_border_only() {
        let t = parse_stl(cube_stl_ascii().as_bytes()).unwrap();
        // The diagonal is flat and hidden; the 4 sides are open borders.
        assert_eq!(feature_edges(&t).len(), 4 * 6);
    }

    #[test]
    fn edges_of_a_closed_box_are_its_12_sides() {
        let c = |x: f32, y: f32, z: f32| [x, y, z];
        let v = [c(0., 0., 0.), c(1., 0., 0.), c(1., 1., 0.), c(0., 1., 0.), c(0., 0., 1.), c(1., 0., 1.), c(1., 1., 1.), c(0., 1., 1.)];
        let faces = [[0, 3, 2, 1], [4, 5, 6, 7], [0, 1, 5, 4], [1, 2, 6, 5], [2, 3, 7, 6], [3, 0, 4, 7]];
        let mut t = Vec::new();
        for f in faces {
            for tri in [[f[0], f[1], f[2]], [f[0], f[2], f[3]]] {
                for k in tri {
                    t.extend_from_slice(&v[k]);
                }
            }
        }
        assert_eq!(feature_edges(&t).len(), 12 * 6);
    }

    fn zip_with(files: &[(&str, &str)]) -> PathBuf {
        let p = std::env::temp_dir().join(format!("nx-3mf-{}-{}.3mf", std::process::id(), files.len()));
        let mut z = zip::ZipWriter::new(File::create(&p).unwrap());
        for (n, s) in files {
            z.start_file(*n, zip::write::SimpleFileOptions::default()).unwrap();
            z.write_all(s.as_bytes()).unwrap();
        }
        z.finish().unwrap();
        p
    }

    #[test]
    fn reads_3mf_with_components_in_another_file_and_colors() {
        let rels = r#"<?xml version="1.0"?><Relationships xmlns="x"><Relationship Target="/3D/3dmodel.model" Id="r0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/></Relationships>"#;
        let main = r##"<?xml version="1.0" encoding="UTF-8"?>
<model unit="centimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" xmlns:p="http://schemas.microsoft.com/3dmanufacturing/production/2015/06">
 <resources>
  <basematerials id="5"><base name="red" displaycolor="#FF0000FF"/></basematerials>
  <object id="2" type="model"><components><component p:path="/3D/Objects/object_1.model" objectid="1" transform="1 0 0 0 1 0 0 0 1 10 0 0"/></components></object>
 </resources>
 <build><item objectid="2" transform="1 0 0 0 1 0 0 0 1 0 0 5"/></build>
</model>"##;
        let obj = r##"<model unit="millimeter"><resources><basematerials id="5"><base displaycolor="#00FF00"/></basematerials>
<object id="1" pid="5" pindex="0"><mesh><vertices><vertex x="0" y="0" z="0"/><vertex x="1" y="0" z="0"/><vertex x="0" y="1" z="0"/></vertices>
<triangles><triangle v1="0" v2="1" v3="2"/></triangles></mesh></object></resources></model>"##;
        let p = zip_with(&[("_rels/.rels", rels), ("3D/3dmodel.model", main), ("3D/Objects/object_1.model", obj)]);
        let m = read(&p).unwrap();
        let _ = fs::remove_file(&p);
        assert_eq!(m.triangles(), 1);
        // Shifted 10 then 5 up, in centimetres (the main file's unit), so ×10 in mm.
        assert_eq!(&m.tris[0..3], &[100., 0., 50.]);
        assert_eq!(&m.tris[3..6], &[110., 0., 50.]);
        assert_eq!(m.groups.len(), 1);
        assert_eq!(m.groups[0].color, 0x00FF00);
        // One object alone is no assembly.
        assert!(m.parts.is_empty());
        let enc = m.encode();
        assert_eq!(&enc[..4], b"NXM2");
    }

    #[test]
    fn reads_3mf_objects_as_parts_with_their_names() {
        let rels = r#"<Relationships xmlns="x"><Relationship Target="/3D/3dmodel.model" Id="r0" Type="http://schemas.microsoft.com/3dmanufacturing/2013/01/3dmodel"/></Relationships>"#;
        let tri = r#"<mesh><vertices><vertex x="0" y="0" z="0"/><vertex x="1" y="0" z="0"/><vertex x="0" y="1" z="0"/></vertices><triangles><triangle v1="0" v2="1" v3="2"/></triangles></mesh>"#;
        let main = format!(
            r#"<model unit="millimeter"><resources><object id="1" name="Lid &amp; hinge">{tri}</object><object id="2">{tri}</object></resources>
<build><item objectid="1"/><item objectid="2" transform="1 0 0 0 1 0 0 0 1 5 0 0"/></build></model>"#
        );
        let p = zip_with(&[("_rels/.rels", rels), ("3D/3dmodel.model", &main)]);
        let m = read(&p).unwrap();
        let _ = fs::remove_file(&p);
        assert_eq!(m.parts, vec![Part { name: "Lid & hinge".into(), parent: -1 }, Part { name: "Object 2".into(), parent: -1 }]);
        assert_eq!(m.groups.iter().map(|g| g.part).collect::<Vec<_>>(), [0, 1]);
    }

    #[test]
    fn decodes_the_helpers_answer() {
        let mut d = b"NXC2".to_vec();
        // status, tri floats, line floats, 2 spans, 2 parts
        for v in [0u32, 9, 6, 2, 2] {
            d.extend_from_slice(&v.to_le_bytes());
        }
        for v in [1i32, 0x112233, 0, 0, 9] {
            d.extend_from_slice(&v.to_le_bytes());
        }
        for v in [1i32, -1, 1, 0, 6] {
            d.extend_from_slice(&v.to_le_bytes());
        }
        for (parent, name) in [(-1i32, "Assembly"), (0, "Bolt M3")] {
            d.extend_from_slice(&parent.to_le_bytes());
            d.extend_from_slice(&(name.len() as u32).to_le_bytes());
            d.extend_from_slice(name.as_bytes());
            while d.len() % 4 != 0 {
                d.push(0);
            }
        }
        for f in [0f32, 0., 0., 1., 0., 0., 0., 1., 0., 0., 0., 0., 0., 0., 1.] {
            d.extend_from_slice(&f.to_le_bytes());
        }
        let m = decode_cad(&d).unwrap();
        assert_eq!(m.triangles(), 1);
        assert_eq!(m.lines.len(), 6);
        assert_eq!(m.groups[0].color, 0x112233);
        assert_eq!(m.groups[0].part, 1);
        assert_eq!(m.line_groups.len(), 1);
        assert_eq!(m.line_groups[0].part, 1);
        assert_eq!(m.parts, vec![Part { name: "Assembly".into(), parent: -1 }, Part { name: "Bolt M3".into(), parent: 0 }]);
        let mut bad = b"NXC2".to_vec();
        bad.extend_from_slice(&3u32.to_le_bytes());
        bad.extend_from_slice(&[0u8; 16]);
        assert!(decode_cad(&bad).unwrap_err().contains("too many"));
        // A name that runs past the end is a damaged answer, not a crash.
        let mut cut = d[..20].to_vec();
        cut.extend_from_slice(&1u32.to_le_bytes());
        cut.extend_from_slice(&[0u8; 40]);
        cut.extend_from_slice(&0i32.to_le_bytes());
        cut.extend_from_slice(&999u32.to_le_bytes());
        assert!(decode_cad(&cut).unwrap_err().contains("damaged"));
    }

    #[test]
    fn encodes_parts_and_edges_part_by_part() {
        // Two cubes side by side in one OBJ, as two objects: two parts, each with its own 12 edges.
        let mut text = String::new();
        let mut base = 0;
        for (name, dx) in [("Left", 0.0), ("Right", 1.0)] {
            text.push_str(&format!("o {name}\n"));
            for (x, y, z) in [(0., 0., 0.), (1., 0., 0.), (1., 1., 0.), (0., 1., 0.), (0., 0., 1.), (1., 0., 1.), (1., 1., 1.), (0., 1., 1.)] {
                text.push_str(&format!("v {} {y} {z}\n", x + dx));
            }
            for f in [[1, 4, 3, 2], [5, 6, 7, 8], [1, 2, 6, 5], [2, 3, 7, 6], [3, 4, 8, 7], [4, 1, 5, 8]] {
                text.push_str(&format!("f {} {} {} {}\n", f[0] + base, f[1] + base, f[2] + base, f[3] + base));
            }
            base += 8;
        }
        let d = std::env::temp_dir().join(format!("nx-parts-{}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        let f = d.join("two.obj");
        fs::write(&f, &text).unwrap();
        let m = read(&f).unwrap();
        let _ = fs::remove_dir_all(&d);
        assert_eq!(m.parts.iter().map(|p| p.name.as_str()).collect::<Vec<_>>(), ["Left", "Right"]);
        assert_eq!(m.groups.iter().map(|g| g.part).collect::<Vec<_>>(), [0, 1]);
        assert_eq!(m.line_groups.len(), 2);
        assert!(m.line_groups.iter().all(|g| g.count == 12 * 6));
        let enc = m.encode();
        assert_eq!(&enc[..4], b"NXM2");
        let u = |i: usize| u32::from_le_bytes([enc[i], enc[i + 1], enc[i + 2], enc[i + 3]]);
        assert_eq!((u(16), u(20), u(24)), (2, 2, 2));
        // After the groups (16 bytes each) and line groups (12 each) come the parts.
        let at = 28 + 2 * 16 + 2 * 12;
        assert_eq!((u(at) as i32, u(at + 4)), (-1, 4));
        assert_eq!(&enc[at + 8..at + 12], b"Left");
        assert_eq!(enc.len() % 4, 0);
    }

    #[test]
    fn serves_a_model_and_explains_what_it_cant_show() {
        let d = std::env::temp_dir().join(format!("nx-model-{}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        let f = d.join("part.stl");
        fs::write(&f, cube_stl_ascii()).unwrap();
        let head = crate::pc_files::tests_head("GET", "/_nx_ui/pc/model", &[("path", f.to_str().unwrap())]);
        let mut out = Vec::new();
        serve_model(&head, &mut out).unwrap();
        assert!(out.starts_with(b"HTTP/1.1 200"));
        let bad = d.join("empty.obj");
        fs::write(&bad, "# nothing\n").unwrap();
        let head = crate::pc_files::tests_head("GET", "/_nx_ui/pc/model", &[("path", bad.to_str().unwrap())]);
        let mut out = Vec::new();
        serve_model(&head, &mut out).unwrap();
        let s = String::from_utf8(out).unwrap();
        assert!(s.starts_with("HTTP/1.1 422") && s.contains("no faces"));
        let _ = fs::remove_dir_all(&d);
    }

    /* Build 66: OpenSCAD */

    fn scad_dir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("nx-scad-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn post(sub: &str, v: serde_json::Value) -> (u16, serde_json::Value, String) {
        let r = scad_route("POST", sub, v.to_string().as_bytes());
        let text = String::from_utf8_lossy(&r.body).into_owned();
        (r.code, serde_json::from_str(&text).unwrap_or(serde_json::Value::Null), text)
    }

    #[test]
    fn scad_files_open_in_the_3d_view() {
        assert_eq!(kind_of(Path::new("C:/a/Part.SCAD")), Some(Kind::Scad));
    }

    #[test]
    fn info_block_follows_the_floats_with_flag_2() {
        let m = Mesh { tris: vec![0.0; 9], groups: vec![Group { color: NO_COLOR, start: 0, count: 9, part: -1 }], ..Default::default() };
        let info = r#"{"params":[],"console":["ECHO: 1"],"error":null}"#;
        let out = m.encode_with(Some(info));
        assert_eq!(u32::from_le_bytes(out[4..8].try_into().unwrap()), 2);
        let tail = &out[out.len() - info.len() - 4..];
        assert_eq!(u32::from_le_bytes(tail[..4].try_into().unwrap()) as usize, info.len());
        assert_eq!(&tail[4..], info.as_bytes());
        // Without info the answer is as before.
        assert_eq!(u32::from_le_bytes(m.encode()[4..8].try_into().unwrap()), 0);
    }

    #[test]
    fn info_always_has_params_console_and_error() {
        let v = info_json(Some(b"not json".to_vec()), Some("It broke.".into()));
        assert_eq!(v["params"], serde_json::json!([]));
        assert_eq!(v["console"], serde_json::json!([]));
        assert_eq!(v["error"], "It broke.");
        let v = info_json(Some(br#"{"params":[{"name":"w"}],"console":["ECHO: 2"],"error":"Line 3."}"#.to_vec()), Some("General.".into()));
        assert_eq!(v["error"], "Line 3.", "the helper's own words win");
        assert_eq!(v["params"][0]["name"], "w");
        assert_eq!(clean_set("[1,2]"), "{}");
        assert_eq!(clean_set(r#"{"w":3}"#), r#"{"w":3}"#);
    }

    #[test]
    fn presets_live_beside_the_file_in_openscads_format() {
        let d = scad_dir("presets");
        let f = d.join("bracket.scad");
        fs::write(&f, "w = 10; // [1:50]\ncube(w);\n").unwrap();
        let (code, v, _) = post("scad/presets", serde_json::json!({ "path": f }));
        assert_eq!((code, v["sets"].clone()), (200, serde_json::json!({})));
        let sets = serde_json::json!({ "Small": { "w": 5 }, " ": { "w": 1 }, "Big": { "w": 40, "label": "XL" } });
        let (code, v, text) = post("scad/presets-save", serde_json::json!({ "path": f, "sets": sets }));
        assert_eq!(code, 200, "{text}");
        assert_eq!(v["sets"], serde_json::json!({ "Big": { "w": 40, "label": "XL" }, "Small": { "w": 5 } }), "a blank name is left out");
        let saved: serde_json::Value = serde_json::from_slice(&fs::read(d.join("bracket.json")).unwrap()).unwrap();
        assert_eq!(saved["fileFormatVersion"], "1");
        assert_eq!(saved["parameterSets"]["Small"]["w"], 5);
        // A JSON file that isn't OpenSCAD's is left alone.
        fs::write(d.join("bracket.json"), "{oops").unwrap();
        let (code, _, text) = post("scad/presets", serde_json::json!({ "path": f }));
        assert_eq!(code, 422, "{text}");
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn scad_routes_check_the_file_and_the_format() {
        let d = scad_dir("checks");
        let stl = d.join("part.stl");
        fs::write(&stl, cube_stl_ascii()).unwrap();
        assert_eq!(post("scad/presets", serde_json::json!({ "path": stl })).0, 400);
        assert_eq!(post("scad/presets", serde_json::json!({ "path": d.join("gone.scad") })).0, 404);
        let f = d.join("part.scad");
        fs::write(&f, "cube(1);").unwrap();
        assert_eq!(post("scad/export", serde_json::json!({ "path": f, "format": "obj" })).0, 400);
        assert_eq!(scad_route("GET", "scad/presets", b"{}").code, 405);
        // A file changed since it was opened isn't overwritten.
        let (code, _, text) = post("scad/save", serde_json::json!({ "path": f, "set": {}, "stamp": "1-2" }));
        assert_eq!(code, 409, "{text}");
        let _ = fs::remove_dir_all(&d);
    }

    /// With nx-cad beside the test program (CI's Windows job has it only in the setup), this draws,
    /// saves and exports for real; without it, the engine says the reader is missing.
    #[test]
    fn scad_draws_saves_and_exports_through_the_helper() {
        let d = scad_dir("helper");
        let f = d.join("plate.scad");
        fs::write(&f, "width = 40; // [10:100]\nholes = 3; // [1, 2, 3, 4]\ncube([width, 20, 4]);\necho(w = width);\n").unwrap();
        let (result, info) = read_scad(&f, r#"{"width": 60}"#);
        if helper_path().is_none() {
            assert_eq!(result.unwrap_err(), no_helper());
            assert_eq!(info["error"], no_helper());
            let _ = fs::remove_dir_all(&d);
            return;
        }
        let m = result.unwrap();
        let xs: Vec<f32> = m.tris.iter().step_by(3).copied().collect();
        let span = xs.iter().cloned().fold(f32::MIN, f32::max) - xs.iter().cloned().fold(f32::MAX, f32::min);
        assert!((span - 60.0).abs() < 0.01, "{span}");
        assert_eq!(info["params"].as_array().unwrap().len(), 2);
        assert_eq!(info["console"][0], "ECHO: w = 60");
        assert_eq!(info["stamp"], stamp(&f));
        // The window's answer carries the info.
        let head = crate::pc_files::tests_head("GET", "/_nx_ui/pc/model", &[("path", f.to_str().unwrap()), ("set", "{}")]);
        let mut out = Vec::new();
        serve_model(&head, &mut out).unwrap();
        assert!(out.starts_with(b"HTTP/1.1 200"));
        // An error keeps the parameters.
        let bad = d.join("bad.scad");
        fs::write(&bad, "size = 3; // [1:9]\ncube(size\n").unwrap();
        let (result, info) = read_scad(&bad, "{}");
        assert!(result.unwrap_err().contains("line 3"), "{info}");
        assert_eq!(info["params"].as_array().unwrap().len(), 1);
        // Save the values into the file.
        let (code, v, text) = post("scad/save", serde_json::json!({ "path": f, "set": { "width": 75, "holes": 3 }, "stamp": stamp(&f) }));
        assert_eq!(code, 200, "{text}");
        assert_eq!(v["changed"], 1);
        assert!(fs::read_to_string(&f).unwrap().starts_with("width = 75; // [10:100]\nholes = 3;"));
        // Exports beside the file, under free names.
        for (format, name) in [("stl", "plate.stl"), ("step", "plate.step"), ("stp", "plate.stp"), ("stl", "plate (2).stl")] {
            let (code, v, text) = post("scad/export", serde_json::json!({ "path": f, "format": format, "set": {} }));
            assert_eq!(code, 200, "{text}");
            assert_eq!(v["name"], name);
            assert!(d.join(name).is_file());
        }
        assert!(fs::read_to_string(d.join("plate.step")).unwrap().starts_with("ISO-10303-21"));
        let left: Vec<_> = fs::read_dir(&d).unwrap().flatten().filter(|e| e.file_name().to_string_lossy().starts_with(".NX-")).collect();
        assert!(left.is_empty(), "staging files left behind");
        let _ = fs::remove_dir_all(&d);
    }
}
