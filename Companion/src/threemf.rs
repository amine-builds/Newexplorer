//! Build 70: the Print panel of a 3MF file in the PC viewer.
//!
//! Bambu Studio and OrcaSlicer keep the print settings in `Metadata/project_settings.config` (JSON), the plates
//! and what is on them in `Metadata/model_settings.config`, a picture of each plate in `Metadata/plate_<n>.png`,
//! and, once a plate is sliced, its print time, weight and filaments in `Metadata/slice_info.config`.
//! PrusaSlicer keeps its settings in `Metadata/Slic3r_PE.config` (`; key = value` lines).
//!
//! `GET /_nx_ui/pc/3mf-info?path=…` answers with a JSON summary; `GET /_nx_ui/pc/3mf-pic?path=…&plate=n` with
//! that plate's picture. Nothing here writes to the file.

use std::collections::HashMap;
use std::fs::File;
use std::io::{self, BufReader, Read, Write};
use std::path::Path;

use serde_json::{json, Map, Value};

use crate::model3d::{unescape, Tags};
use crate::protocol::HttpRequestHead;

/// Settings files are small; a bigger one is not read.
const MAX_CONFIG: u64 = 16 * 1024 * 1024;
/// The root model of a non-Bambu 3MF holds the meshes too; only its build items are read here.
const MAX_ROOT: u64 = 128 * 1024 * 1024;
const MAX_PICTURE: u64 = 8 * 1024 * 1024;

type Zip = zip::ZipArchive<BufReader<File>>;

fn open(path: &Path) -> Result<Zip, String> {
    let f = File::open(path).map_err(|e| format!("Windows won't open it: {e}"))?;
    zip::ZipArchive::new(BufReader::new(f)).map_err(|_| "This 3MF file can't be opened.".to_string())
}

fn names(z: &mut Zip) -> Vec<String> {
    z.file_names().filter_map(|n| n.ok().map(|n| n.into_owned())).collect()
}

/// An entry's text, by its name (case ignored); None when it is missing or too large.
fn text(z: &mut Zip, name: &str, max: u64) -> Option<String> {
    let real = names(z).into_iter().find(|n| n.eq_ignore_ascii_case(name))?;
    let mut e = z.by_name(&real).ok()?;
    if e.size() > max {
        return None;
    }
    let mut s = String::with_capacity(e.size() as usize);
    e.read_to_string(&mut s).ok()?;
    Some(s)
}

/* ---------- settings ---------- */

/// One setting as text: the first value of a list, numbers as written.
fn first(v: &Value) -> Option<String> {
    match v {
        Value::String(s) if !s.trim().is_empty() => Some(s.trim().to_string()),
        Value::Number(n) => Some(n.to_string()),
        Value::Bool(b) => Some(if *b { "1" } else { "0" }.to_string()),
        Value::Array(a) => a.iter().find_map(first),
        _ => None,
    }
}

fn list(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::Array(a)) => a.iter().map(|x| first(x).unwrap_or_default()).collect(),
        Some(Value::String(s)) => s.split([';', ',']).map(|x| x.trim().to_string()).collect(),
        _ => Vec::new(),
    }
}

/// PrusaSlicer's `; key = value` lines, as the same kind of map.
fn prusa_ini(s: &str) -> Map<String, Value> {
    let mut m = Map::new();
    for line in s.lines() {
        let line = line.trim_start_matches(';').trim();
        if let Some((k, v)) = line.split_once(" = ") {
            m.insert(k.trim().to_string(), Value::String(v.trim().to_string()));
        }
    }
    m
}

/// "0x0","256x0","256x256","0x256" (Bambu) or "0x0,250x0,250x210,0x210" (Prusa): the corners of the bed.
fn bed_area(v: Option<&Value>) -> Option<[f64; 4]> {
    let pts: Vec<(f64, f64)> = list(v)
        .iter()
        .filter_map(|p| {
            let (x, y) = p.split_once(['x', 'X'])?;
            Some((x.trim().parse().ok()?, y.trim().parse().ok()?))
        })
        .collect();
    if pts.len() < 3 {
        return None;
    }
    let (mut x0, mut y0, mut x1, mut y1) = (f64::MAX, f64::MAX, f64::MIN, f64::MIN);
    for (x, y) in pts {
        x0 = x0.min(x);
        y0 = y0.min(y);
        x1 = x1.max(x);
        y1 = y1.max(y);
    }
    (x1 > x0 && y1 > y0).then_some([x0, y0, x1 - x0, y1 - y0])
}

fn yes_no(v: Option<String>) -> Option<String> {
    v.map(|s| match s.as_str() {
        "1" | "true" => "Yes".to_string(),
        "0" | "false" => "No".to_string(),
        _ => s,
    })
}

/// A plain-words name for a slicer's word ("gyroid", "normal(auto)", "outer_only").
fn words(s: String) -> String {
    let s = s.replace(['_', '-'], " ");
    let s = s.replace("(auto)", " (auto)").replace("(manual)", " (manual)");
    let mut c = s.trim().chars();
    match c.next() {
        Some(f) => f.to_uppercase().collect::<String>() + c.as_str(),
        None => String::new(),
    }
}

/// The settings that matter for printing, in the order the panel shows them.
fn settings(cfg: &Map<String, Value>) -> Vec<(String, String)> {
    let get = |k: &str| cfg.get(k).and_then(first);
    let any = |ks: &[&str]| ks.iter().find_map(|k| get(k));
    let mm = |v: Option<String>| v.map(|s| if s.ends_with('%') || s.ends_with("mm") { s } else { format!("{s} mm") });
    let mut out: Vec<(String, String)> = Vec::new();
    let mut add = |label: &str, v: Option<String>| {
        if let Some(v) = v.filter(|v| !v.is_empty()) {
            out.push((label.to_string(), v));
        }
    };
    add("Process", any(&["print_settings_id", "print_settings_id_0"]));
    add("Layer height", mm(get("layer_height")));
    add("First layer", mm(any(&["initial_layer_print_height", "first_layer_height"])));
    add("Walls", any(&["wall_loops", "perimeters"]));
    let top = any(&["top_shell_layers", "top_solid_layers"]);
    let bottom = any(&["bottom_shell_layers", "bottom_solid_layers"]);
    add("Top and bottom layers", match (top, bottom) {
        (Some(t), Some(b)) => Some(format!("{t} top, {b} bottom")),
        (t, b) => t.or(b),
    });
    let density = any(&["sparse_infill_density", "fill_density"]);
    let pattern = any(&["sparse_infill_pattern", "fill_pattern"]).map(words);
    add("Infill", match (density, pattern) {
        (Some(d), Some(p)) => Some(format!("{d}, {p}")),
        (d, p) => d.or(p),
    });
    let support = yes_no(any(&["enable_support", "support_material"]));
    let stype = any(&["support_type"]).map(words);
    add("Supports", match (support.as_deref(), stype) {
        (Some("Yes"), Some(t)) => Some(format!("Yes, {t}")),
        (s, _) => s.map(str::to_string),
    });
    add("Brim", any(&["brim_type"]).map(words).or_else(|| mm(get("brim_width"))));
    add("Nozzle temperature", any(&["nozzle_temperature", "temperature"]).map(|t| format!("{t} °C")));
    let bed_type = get("curr_bed_type");
    let bed_key = match bed_type.as_deref() {
        Some("Cool Plate") => Some("cool_plate_temp"),
        Some("Engineering Plate") => Some("eng_plate_temp"),
        Some("High Temp Plate") => Some("hot_plate_temp"),
        Some("Textured PEI Plate") => Some("textured_plate_temp"),
        Some("Supertack Plate") => Some("supertack_plate_temp"),
        _ => None,
    };
    add("Bed temperature", bed_key.and_then(get).or_else(|| get("bed_temperature")).map(|t| format!("{t} °C")));
    add("Plate type", bed_type);
    add("Seam", any(&["seam_position"]).map(words));
    add("Ironing", any(&["ironing_type"]).filter(|t| t != "no ironing").map(words));
    out
}

/* ---------- plates ---------- */

#[derive(Default, Debug, Clone)]
struct Plate {
    n: u32,
    name: String,
    /// (object id, instance number) of what is on it.
    on: Vec<(String, u32)>,
    time: Option<f64>,
    weight: Option<f64>,
    filaments: Vec<Value>,
    objects: Vec<String>,
}

/// `<metadata key="…" value="…"/>` lines, as they come.
fn plates_from_model_settings(s: &str) -> (Vec<Plate>, HashMap<String, String>) {
    let mut plates = Vec::new();
    let mut names: HashMap<String, String> = HashMap::new();
    let mut cur: Option<Plate> = None;
    let mut in_inst: Option<(Option<String>, u32)> = None;
    let mut in_obj: Option<String> = None;
    let mut depth_part = 0;
    for t in Tags::new(s) {
        match (t.name, t.end) {
            ("plate", false) if !t.closed => cur = Some(Plate::default()),
            ("plate", true) => {
                if let Some(p) = cur.take() {
                    plates.push(p);
                }
            }
            ("object", false) if !t.closed => in_obj = t.attr("id").map(str::to_string),
            ("object", true) => in_obj = None,
            ("part", false) if !t.closed => depth_part += 1,
            ("part", true) => depth_part -= 1,
            ("model_instance", false) if !t.closed => in_inst = Some((None, 0)),
            ("model_instance", true) => {
                if let (Some((Some(id), k)), Some(p)) = (in_inst.take(), cur.as_mut()) {
                    p.on.push((id, k));
                }
            }
            ("metadata", false) => {
                let (Some(k), v) = (t.attr("key"), t.attr("value").map(unescape)) else { continue };
                let v = v.unwrap_or_default();
                if let Some(inst) = in_inst.as_mut() {
                    match k {
                        "object_id" => inst.0 = Some(v),
                        "instance_id" => inst.1 = v.parse().unwrap_or(0),
                        _ => {}
                    }
                } else if let Some(p) = cur.as_mut() {
                    match k {
                        "plater_id" | "index" => p.n = v.parse().unwrap_or(0),
                        "plater_name" => p.name = v,
                        _ => {}
                    }
                } else if let (Some(id), 0, "name") = (in_obj.as_ref(), depth_part, k) {
                    names.insert(id.clone(), v);
                }
            }
            _ => {}
        }
    }
    (plates, names)
}

/// Print time (seconds), weight (grams) and filaments of each sliced plate.
fn slice_info(s: &str) -> HashMap<u32, (Option<f64>, Option<f64>, Vec<Value>, Vec<String>)> {
    let mut out = HashMap::new();
    let mut cur: Option<(u32, Option<f64>, Option<f64>, Vec<Value>, Vec<String>)> = None;
    for t in Tags::new(s) {
        match (t.name, t.end) {
            ("plate", false) if !t.closed => cur = Some((0, None, None, Vec::new(), Vec::new())),
            ("plate", true) => {
                if let Some((n, time, w, f, o)) = cur.take() {
                    out.insert(n, (time, w, f, o));
                }
            }
            ("metadata", false) => {
                if let (Some(c), Some(k), Some(v)) = (cur.as_mut(), t.attr("key"), t.attr("value")) {
                    match k {
                        "index" => c.0 = v.trim().parse().unwrap_or(0),
                        "prediction" => c.1 = v.trim().parse().ok().filter(|x: &f64| *x > 0.0),
                        "weight" => c.2 = v.trim().parse().ok().filter(|x: &f64| *x > 0.0),
                        _ => {}
                    }
                }
            }
            ("filament", false) => {
                if let Some(c) = cur.as_mut() {
                    let num = |k: &str| t.attr(k).and_then(|v| v.trim().parse::<f64>().ok());
                    c.3.push(json!({
                        "n": t.attr("id").and_then(|v| v.trim().parse::<u32>().ok()),
                        "type": t.attr("type").map(unescape),
                        "color": t.attr("color").map(|c| c.trim().to_string()),
                        "grams": num("used_g"),
                        "meters": num("used_m"),
                    }));
                }
            }
            ("object", false) => {
                if let (Some(c), Some(name)) = (cur.as_mut(), t.attr("name")) {
                    if t.attr("skipped") != Some("true") {
                        c.4.push(unescape(name));
                    }
                }
            }
            _ => {}
        }
    }
    out
}

/// The object id of each build item of the root model, in order. The viewer's top parts come in this order.
fn build_items(z: &mut Zip) -> Vec<String> {
    let mut root = "3D/3dmodel.model".to_string();
    if let Some(rels) = text(z, "_rels/.rels", MAX_CONFIG) {
        for t in Tags::new(&rels) {
            if t.name.ends_with("Relationship") && t.attr("Type").is_some_and(|ty| ty.ends_with("/3dmodel")) {
                if let Some(target) = t.attr("Target") {
                    root = target.trim_start_matches('/').to_string();
                    break;
                }
            }
        }
    }
    let Some(s) = text(z, &root, MAX_ROOT) else { return Vec::new() };
    let mut in_build = false;
    let mut items = Vec::new();
    for t in Tags::new(&s) {
        match (t.name, t.end) {
            ("build", false) => in_build = !t.closed,
            ("build", true) => in_build = false,
            ("item", false) if in_build => items.push(t.attr("objectid").unwrap_or("").to_string()),
            _ => {}
        }
    }
    items
}

fn picture_name(n: u32) -> String {
    format!("Metadata/plate_{n}.png")
}

/// The JSON summary of a 3MF file for the Print panel.
pub fn info(path: &Path) -> Result<Value, String> {
    let mut z = open(path)?;
    let mut cfg = text(&mut z, "Metadata/project_settings.config", MAX_CONFIG)
        .and_then(|s| serde_json::from_str::<Value>(&s).ok())
        .and_then(|v| if let Value::Object(m) = v { Some(m) } else { None });
    let mut slicer = cfg.as_ref().map(|_| "Bambu Studio or OrcaSlicer");
    if cfg.is_none() {
        if let Some(s) = text(&mut z, "Metadata/Slic3r_PE.config", MAX_CONFIG) {
            cfg = Some(prusa_ini(&s));
            slicer = Some("PrusaSlicer");
        }
    }
    let cfg = cfg.unwrap_or_default();
    let get = |k: &str| cfg.get(k).and_then(first);

    // The printer and its bed.
    let area = bed_area(cfg.get("printable_area")).or_else(|| bed_area(cfg.get("bed_shape")));
    let height = get("printable_height").or_else(|| get("max_print_height")).and_then(|h| h.parse::<f64>().ok());
    let model = get("printer_model").filter(|m| !m.is_empty());
    let preset = get("printer_settings_id").filter(|m| !m.is_empty());
    let nozzle = get("nozzle_diameter").map(|d| format!("{d} mm"));

    // Filaments: one per slot.
    let colors = list(cfg.get("filament_colour").or_else(|| cfg.get("extruder_colour")));
    let types = list(cfg.get("filament_type"));
    let presets = list(cfg.get("filament_settings_id"));
    let slots = colors.len().max(types.len()).max(presets.len());
    let filaments: Vec<Value> = (0..slots)
        .map(|i| json!({ "n": i + 1, "color": colors.get(i), "type": types.get(i), "name": presets.get(i) }))
        .collect();

    // Plates: from the model settings, with the sliced numbers where there are any.
    let (mut plates, objnames) = text(&mut z, "Metadata/model_settings.config", MAX_CONFIG).map(|s| plates_from_model_settings(&s)).unwrap_or_default();
    let sliced = text(&mut z, "Metadata/slice_info.config", MAX_CONFIG).map(|s| slice_info(&s)).unwrap_or_default();
    if plates.is_empty() {
        let mut ns: Vec<u32> = sliced.keys().copied().filter(|n| *n > 0).collect();
        ns.sort_unstable();
        if ns.is_empty() {
            ns.push(1);
        }
        plates = ns.into_iter().map(|n| Plate { n, ..Default::default() }).collect();
    }
    for (i, p) in plates.iter_mut().enumerate() {
        if p.n == 0 {
            p.n = i as u32 + 1;
        }
        if let Some((time, weight, f, objects)) = sliced.get(&p.n) {
            p.time = *time;
            p.weight = *weight;
            p.filaments = f.clone();
            p.objects = objects.clone();
        }
        if p.objects.is_empty() {
            let mut seen = Vec::new();
            for (id, _) in &p.on {
                let name = objnames.get(id).cloned().unwrap_or_else(|| format!("Object {id}"));
                if !seen.contains(&name) {
                    seen.push(name);
                }
            }
            p.objects = seen;
        }
    }
    let items = build_items(&mut z);
    let names_in_zip: Vec<String> = names(&mut z).iter().map(|n| n.to_lowercase()).collect();

    // Which build items each plate holds: the k-th item with that object id is its instance k.
    let plates_json: Vec<Value> = plates
        .iter()
        .map(|p| {
            let mut idx: Vec<usize> = Vec::new();
            for (id, k) in &p.on {
                if let Some(i) = items.iter().enumerate().filter(|(_, o)| *o == id).map(|(i, _)| i).nth(*k as usize) {
                    idx.push(i);
                }
            }
            idx.sort_unstable();
            idx.dedup();
            json!({
                "n": p.n,
                "name": p.name,
                "items": idx,
                "objects": p.objects,
                "time": p.time,
                "timeText": p.time.map(crate::gcode::format_duration),
                "weight": p.weight,
                "filaments": p.filaments,
                "picture": names_in_zip.contains(&picture_name(p.n).to_lowercase()),
            })
        })
        .collect();

    let sets: Vec<Value> = settings(&cfg).into_iter().map(|(k, v)| json!([k, v])).collect();
    Ok(json!({
        "slicer": slicer,
        "printer": {
            "model": model,
            "preset": preset,
            "nozzle": nozzle,
            "bed": area.map(|a| json!({ "x": a[0], "y": a[1], "w": a[2], "d": a[3], "h": height })),
        },
        "filaments": filaments,
        "settings": sets,
        "plates": plates_json,
        "items": items.len(),
        "sliced": plates.iter().any(|p| p.time.is_some()),
    }))
}

/// A plate's picture, as the slicer saved it.
pub fn picture(path: &Path, plate: u32) -> Result<Vec<u8>, String> {
    let mut z = open(path)?;
    let want = picture_name(plate);
    let real = names(&mut z).into_iter().find(|n| n.eq_ignore_ascii_case(&want)).ok_or("This plate has no picture.")?;
    let mut e = z.by_name(&real).map_err(|_| "The picture can't be read.".to_string())?;
    if e.size() > MAX_PICTURE {
        return Err("The picture is too large.".into());
    }
    let mut v = Vec::with_capacity(e.size() as usize);
    e.read_to_end(&mut v).map_err(|_| "The picture can't be read.".to_string())?;
    Ok(v)
}

fn plain<W: Write>(w: &mut W, code: u16, reason: &str, msg: &str) -> io::Result<()> {
    write!(w, "HTTP/1.1 {code} {reason}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n{msg}", msg.len())?;
    w.flush()
}

fn send<W: Write>(w: &mut W, kind: &str, body: &[u8]) -> io::Result<()> {
    write!(w, "HTTP/1.1 200 OK\r\nContent-Type: {kind}\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n", body.len())?;
    w.write_all(body)?;
    w.flush()
}

/// Answers `GET /_nx_ui/pc/3mf-info?path=…`.
pub fn serve_info<W: Write>(head: &HttpRequestHead, w: &mut W) -> io::Result<()> {
    let path = Path::new(head.query.get("path").map(|s| s.as_str()).unwrap_or(""));
    if !path.is_file() {
        return plain(w, 404, "Not Found", "That file isn't there any more.");
    }
    match info(path) {
        Ok(v) => send(w, "application/json; charset=utf-8", v.to_string().as_bytes()),
        Err(msg) => plain(w, 422, "Unprocessable Entity", &msg),
    }
}

/// Answers `GET /_nx_ui/pc/3mf-pic?path=…&plate=n`.
pub fn serve_picture<W: Write>(head: &HttpRequestHead, w: &mut W) -> io::Result<()> {
    let path = Path::new(head.query.get("path").map(|s| s.as_str()).unwrap_or(""));
    if !path.is_file() {
        return plain(w, 404, "Not Found", "That file isn't there any more.");
    }
    let plate = head.query.get("plate").and_then(|p| p.parse::<u32>().ok()).unwrap_or(1);
    match picture(path, plate) {
        Ok(v) => send(w, "image/png", &v),
        Err(msg) => plain(w, 404, "Not Found", &msg),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PROJECT: &str = r##"{"printer_model":"Bambu Lab A1","printer_settings_id":"Bambu Lab A1 0.4 nozzle","nozzle_diameter":["0.4"],
"printable_area":["0x0","256x0","256x256","0x256"],"printable_height":"256","layer_height":"0.2","initial_layer_print_height":"0.2",
"wall_loops":"2","top_shell_layers":"5","bottom_shell_layers":"3","sparse_infill_density":"15%","sparse_infill_pattern":"grid",
"enable_support":"1","support_type":"tree(auto)","brim_type":"auto_brim","nozzle_temperature":["220","250"],"curr_bed_type":"Textured PEI Plate",
"textured_plate_temp":["65","70"],"filament_colour":["#FFFFFF","#FF0000"],"filament_type":["PLA","PETG"],"filament_settings_id":["Bambu PLA Basic @BBL A1","Generic PETG"],
"print_settings_id":"0.20mm Standard @BBL A1"}"##;

    const MODEL_SETTINGS: &str = r#"<?xml version="1.0" encoding="UTF-8"?>
<config>
  <object id="2"><metadata key="name" value="Cube &amp; lid"/><metadata key="extruder" value="1"/>
    <part id="1" subtype="normal_part"><metadata key="name" value="inner part"/></part></object>
  <object id="4"><metadata key="name" value="Hook"/></object>
  <plate><metadata key="plater_id" value="1"/><metadata key="plater_name" value="Main"/>
    <model_instance><metadata key="object_id" value="2"/><metadata key="instance_id" value="0"/></model_instance>
    <model_instance><metadata key="object_id" value="2"/><metadata key="instance_id" value="1"/></model_instance>
  </plate>
  <plate><metadata key="plater_id" value="2"/><metadata key="plater_name" value=""/>
    <model_instance><metadata key="object_id" value="4"/><metadata key="instance_id" value="0"/></model_instance>
  </plate>
</config>"#;

    const SLICE_INFO: &str = r##"<?xml version="1.0" encoding="UTF-8"?>
<config><header><header_item key="X-BBL-Client-Type" value="slicer"/></header>
<plate><metadata key="index" value="2"/><metadata key="prediction" value="3725"/><metadata key="weight" value="12.50"/>
<object identify_id="9" name="Hook" skipped="false"/>
<filament id="2" tray_info_idx="GFG99" type="PETG" color="#FF0000" used_m="4.10" used_g="12.50"/></plate></config>"##;

    const ROOT: &str = r#"<model unit="millimeter"><resources><object id="2" type="model"/><object id="4" type="model"/></resources>
<build><item objectid="2" transform="1 0 0 0 1 0 0 0 1 50 50 10"/><item objectid="4" transform="1 0 0 0 1 0 0 0 1 360 60 5"/><item objectid="2" transform="1 0 0 0 1 0 0 0 1 90 90 10"/></build></model>"#;

    fn zip_with(files: &[(&str, &[u8])]) -> std::path::PathBuf {
        let p = std::env::temp_dir().join(format!("nx-3mfinfo-{}-{}.3mf", std::process::id(), files.len()));
        let mut z = zip::ZipWriter::new(File::create(&p).unwrap());
        for (name, body) in files {
            z.start_file(*name, zip::write::SimpleFileOptions::default()).unwrap();
            z.write_all(body).unwrap();
        }
        z.finish().unwrap();
        p
    }

    #[test]
    fn reads_printer_settings_plates_and_sliced_numbers() {
        let p = zip_with(&[
            ("3D/3dmodel.model", ROOT.as_bytes()),
            ("Metadata/project_settings.config", PROJECT.as_bytes()),
            ("Metadata/model_settings.config", MODEL_SETTINGS.as_bytes()),
            ("Metadata/slice_info.config", SLICE_INFO.as_bytes()),
            ("Metadata/plate_1.png", b"\x89PNG fake"),
        ]);
        let v = info(&p).unwrap();
        assert_eq!(v["printer"]["model"], "Bambu Lab A1");
        assert_eq!(v["printer"]["nozzle"], "0.4 mm");
        assert_eq!(v["printer"]["bed"]["w"], 256.0);
        assert_eq!(v["printer"]["bed"]["h"], 256.0);
        assert_eq!(v["filaments"][1]["type"], "PETG");
        assert_eq!(v["filaments"][1]["color"], "#FF0000");
        let sets: Vec<(String, String)> = v["settings"].as_array().unwrap().iter().map(|s| (s[0].as_str().unwrap().into(), s[1].as_str().unwrap().into())).collect();
        let find = |k: &str| sets.iter().find(|(a, _)| a == k).map(|(_, b)| b.clone());
        assert_eq!(find("Layer height").as_deref(), Some("0.2 mm"));
        assert_eq!(find("Infill").as_deref(), Some("15%, Grid"));
        assert_eq!(find("Supports").as_deref(), Some("Yes, Tree (auto)"));
        assert_eq!(find("Bed temperature").as_deref(), Some("65 °C"));
        assert_eq!(find("Nozzle temperature").as_deref(), Some("220 °C"));
        let plates = v["plates"].as_array().unwrap();
        assert_eq!(plates.len(), 2);
        // Plate 1 holds both instances of object 2: build items 0 and 2.
        assert_eq!(plates[0]["items"], json!([0, 2]));
        assert_eq!(plates[0]["name"], "Main");
        assert_eq!(plates[0]["objects"], json!(["Cube & lid"]));
        assert_eq!(plates[0]["picture"], true);
        assert!(plates[0]["time"].is_null());
        assert_eq!(plates[1]["items"], json!([1]));
        assert_eq!(plates[1]["time"], 3725.0);
        assert_eq!(plates[1]["weight"], 12.5);
        assert_eq!(plates[1]["filaments"][0]["grams"], 12.5);
        assert_eq!(plates[1]["picture"], false);
        assert_eq!(v["sliced"], true);
        assert_eq!(picture(&p, 1).unwrap(), b"\x89PNG fake");
        assert!(picture(&p, 2).is_err());
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn reads_prusa_settings_and_a_file_with_no_slicer_data() {
        let ini = "; layer_height = 0.15\n; first_layer_height = 0.2\n; perimeters = 3\n; fill_density = 20%\n; fill_pattern = gyroid\n; bed_shape = 0x0,250x0,250x210,0x210\n; max_print_height = 210\n; printer_model = MK4\n; filament_colour = #FF8000\n";
        let p = zip_with(&[("3D/3dmodel.model", ROOT.as_bytes()), ("Metadata/Slic3r_PE.config", ini.as_bytes())]);
        let v = info(&p).unwrap();
        assert_eq!(v["slicer"], "PrusaSlicer");
        assert_eq!(v["printer"]["model"], "MK4");
        assert_eq!(v["printer"]["bed"]["w"], 250.0);
        assert_eq!(v["printer"]["bed"]["d"], 210.0);
        assert_eq!(v["filaments"][0]["color"], "#FF8000");
        assert_eq!(v["plates"].as_array().unwrap().len(), 1);
        assert_eq!(v["sliced"], false);
        let _ = std::fs::remove_file(p);
        let q = zip_with(&[("3D/3dmodel.model", ROOT.as_bytes())]);
        let v = info(&q).unwrap();
        assert!(v["printer"]["bed"].is_null());
        assert_eq!(v["items"], 3);
        let _ = std::fs::remove_file(q);
    }
}
