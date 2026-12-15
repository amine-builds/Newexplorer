//! Build 69 (milestone 5): G-code for the PC app's viewer, as on the iPhone (`App/GCode.swift`).
//! A file is read line by line into layers of moves (printing and travel), with what the slicer
//! wrote about the print: time, filament, temperatures, layer height. Sliced 3MF files from Bambu
//! Studio and OrcaSlicer (`.gcode.3mf`) hold the G-code of each plate (`Metadata/plate_<n>.gcode`).
//!
//! `GET /_nx_ui/pc/gcode?path=…[&plate=n]` answers with a 4-byte length, a JSON summary of that
//! length (padded to 4 bytes), then the moves as 32-bit floats: for each layer its printing
//! moves, then its travel moves, each move as x1 y1 x2 y2.
//! `GET /_nx_ui/pc/gcode-code?path=…&plate=n` answers with the beginning of a plate's G-code as text.

use std::fs::File;
use std::io::{self, BufRead, BufReader, Read, Write};
use std::path::Path;
use std::time::Instant;

use crate::protocol::HttpRequestHead;

/// File name endings the viewer opens as G-code (as on the iPhone).
#[cfg(test)]
pub const EXTENSIONS: [&str; 7] = ["gcode", "gco", "g", "nc", "cnc", "tap", "mpf"];
/// Enough for a whole multi-hour print; later moves are left out of the preview (as on the iPhone).
pub const MAX_SEGMENTS: usize = 2_000_000;
/// The Code tab shows this much of a plate's G-code.
pub const CODE_BYTES: usize = 2 * 1024 * 1024;

#[derive(Default, Debug, Clone, PartialEq)]
pub struct Summary {
    pub slicer: Option<String>,
    pub time: Option<String>,
    pub meters: Option<f64>,
    pub grams: Option<f64>,
    pub layer_height: Option<f64>,
    pub nozzle: Option<i64>,
    pub bed: Option<i64>,
    pub layer_count: usize,
    pub min: [f32; 3],
    pub max: [f32; 3],
    pub truncated: bool,
}

#[derive(Default, Debug, Clone)]
pub struct Layer {
    pub z: f32,
    /// Printing moves, x1 y1 x2 y2 each.
    pub print: Vec<f32>,
    /// Travel moves, x1 y1 x2 y2 each.
    pub travel: Vec<f32>,
}

#[derive(Default, Debug)]
pub struct Model {
    pub summary: Summary,
    pub layers: Vec<Layer>,
}

#[cfg(test)]
pub fn handles(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    if is_sliced_name(&lower) {
        return true;
    }
    Path::new(&lower).extension().map(|e| EXTENSIONS.contains(&e.to_string_lossy().as_ref())).unwrap_or(false)
}

/// A sliced 3MF file from Bambu Studio or OrcaSlicer.
pub fn is_sliced_name(name: &str) -> bool {
    name.to_ascii_lowercase().ends_with(".gcode.3mf")
}

pub fn format_duration(seconds: f64) -> String {
    let total = seconds.round() as i64;
    let (h, m, s) = (total / 3600, (total % 3600) / 60, total % 60);
    if h > 0 {
        format!("{h}h {m}m")
    } else if m > 0 {
        format!("{m}m {s}s")
    } else {
        format!("{s}s")
    }
}

fn trailing_number(text: &str) -> Option<f64> {
    let sep = text.rfind(['=', ':'])?;
    let part = text[sep + 1..].trim();
    let end = part.find(|c: char| !(c.is_ascii_digit() || c == '.' || c == '-')).unwrap_or(part.len());
    part[..end].parse().ok()
}

fn parse_comment(line: &str, s: &mut Summary) {
    let body = line.get(1..).unwrap_or("").trim();
    let lower = body.to_lowercase();
    if s.slicer.is_none() {
        s.slicer = if lower.contains("orcaslicer") {
            Some("OrcaSlicer")
        } else if lower.contains("bambu studio") || lower.contains("bambustudio") {
            Some("Bambu Studio")
        } else if lower.contains("prusaslicer") {
            Some("PrusaSlicer")
        } else if lower.contains("superslicer") {
            Some("SuperSlicer")
        } else if lower.contains("cura_steamengine") || lower.contains("generated with cura") {
            Some("Cura")
        } else {
            None
        }
        .map(String::from);
    }
    if let Some(rest) = lower.strip_prefix("time:") {
        if let Ok(secs) = rest.trim().parse::<f64>() {
            if secs > 0.0 {
                s.time = Some(format_duration(secs));
            }
        }
    } else if lower.starts_with("estimated printing time") || lower.starts_with("total estimated time") {
        if let Some(eq) = body.find('=').or_else(|| body.find(':')) {
            let value = body[eq + 1..].trim();
            if !value.is_empty() {
                s.time = Some(value.to_string());
            }
        }
    } else if let Some(at) = lower.find("total estimated time") {
        // Bambu Studio and OrcaSlicer: "; model printing time: 1h 2m; total estimated time: 1h 8m 15s"
        let rest = lower[at + "total estimated time".len()..].trim_start_matches([' ', ':', '=']);
        let value = rest.split(';').next().unwrap_or("").trim();
        if !value.is_empty() {
            s.time = Some(value.to_string());
        }
    } else if lower.starts_with("filament used [mm]") || lower.starts_with("total filament length [mm]") {
        if let Some(v) = trailing_number(body) {
            s.meters = Some(v / 1000.0);
        }
    } else if lower.starts_with("filament used [g]") || lower.starts_with("total filament used [g]") || lower.starts_with("total filament weight [g]") {
        if let Some(v) = trailing_number(body) {
            s.grams = Some(v);
        }
    } else if let Some(rest) = lower.strip_prefix("filament used:") {
        let value = rest.trim();
        if let Some(num) = value.strip_suffix('m') {
            if let Ok(n) = num.trim().parse::<f64>() {
                s.meters = Some(n);
            }
        }
    } else if lower.starts_with("layer_height") || lower.starts_with("layer height:") {
        if let Some(v) = trailing_number(body) {
            if v > 0.0 && v < 5.0 {
                s.layer_height = Some(v);
            }
        }
    } else if lower.starts_with("layer_count:") || lower.starts_with("total layers count") || lower.starts_with("total layer number") {
        if let Some(v) = trailing_number(body) {
            if v > 0.0 {
                s.layer_count = s.layer_count.max(v.round() as usize);
            }
        }
    }
}

fn param(letter: char, tokens: &[&str]) -> Option<f64> {
    for t in tokens.iter().skip(1) {
        let mut c = t.chars();
        if c.next().map(|f| f.eq_ignore_ascii_case(&letter)) == Some(true) {
            if let Ok(v) = c.as_str().parse::<f64>() {
                return Some(v);
            }
        }
    }
    None
}

/// Reads G-code one line at a time, as the iPhone's `GCodeParser` does.
pub struct Parser {
    s: Summary,
    layers: Vec<Layer>,
    cur: Layer,
    total: usize,
    abs_xyz: bool,
    abs_e: bool,
    scale: f64,
    x: f64,
    y: f64,
    z: f64,
    e: f64,
    layer_z: f32,
    has_extrusion: bool,
    last_z: f64,
}

impl Default for Parser {
    fn default() -> Self {
        Parser {
            s: Summary { min: [f32::INFINITY; 3], max: [f32::NEG_INFINITY; 3], ..Default::default() },
            layers: Vec::new(),
            cur: Layer::default(),
            total: 0,
            abs_xyz: true,
            abs_e: true,
            scale: 1.0,
            x: 0.0,
            y: 0.0,
            z: 0.0,
            e: 0.0,
            layer_z: 0.0,
            has_extrusion: false,
            last_z: 0.0,
        }
    }
}

impl Parser {
    fn flush(&mut self, next_z: f32) {
        if (!self.cur.print.is_empty() || !self.cur.travel.is_empty()) && self.has_extrusion {
            let mut done = std::mem::take(&mut self.cur);
            done.z = self.layer_z;
            self.layers.push(done);
            self.has_extrusion = false;
        }
        self.layer_z = next_z;
    }

    fn grow(&mut self, a: [f64; 3], b: [f64; 3]) {
        for k in 0..3 {
            self.s.min[k] = self.s.min[k].min(a[k].min(b[k]) as f32);
            self.s.max[k] = self.s.max[k].max(a[k].max(b[k]) as f32);
        }
    }

    pub fn line(&mut self, raw: &str) {
        let line = raw.trim();
        if line.is_empty() {
            return;
        }
        if line.starts_with(';') {
            parse_comment(line, &mut self.s);
            let upper = line.to_ascii_uppercase();
            if upper.starts_with(";LAYER:") || upper.starts_with(";LAYER_CHANGE") || upper.starts_with("; CHANGE_LAYER") {
                self.flush(self.z as f32);
            }
            return;
        }
        let mut code = line;
        if let Some(semi) = code.find(';') {
            parse_comment(&code[semi..], &mut self.s);
            code = &code[..semi];
        }
        if let Some(paren) = code.find('(') {
            code = &code[..paren];
        }
        let tokens: Vec<&str> = code.split([' ', '\t']).filter(|t| !t.is_empty()).collect();
        let Some(first) = tokens.first() else { return };
        let cmd = first.to_ascii_uppercase();
        match cmd.as_str() {
            "G20" => self.scale = 25.4,
            "G21" => self.scale = 1.0,
            "G90" => self.abs_xyz = true,
            "G91" => self.abs_xyz = false,
            "M82" => self.abs_e = true,
            "M83" => self.abs_e = false,
            "M104" | "M109" => {
                if self.s.nozzle.is_none() {
                    if let Some(v) = param('S', &tokens).filter(|v| *v > 50.0) {
                        self.s.nozzle = Some(v.round() as i64);
                    }
                }
            }
            "M140" | "M190" => {
                if self.s.bed.is_none() {
                    if let Some(v) = param('S', &tokens).filter(|v| *v > 10.0) {
                        self.s.bed = Some(v.round() as i64);
                    }
                }
            }
            "G92" => {
                if let Some(v) = param('X', &tokens) {
                    self.x = v * self.scale;
                }
                if let Some(v) = param('Y', &tokens) {
                    self.y = v * self.scale;
                }
                if let Some(v) = param('Z', &tokens) {
                    self.z = v * self.scale;
                }
                if let Some(v) = param('E', &tokens) {
                    self.e = v;
                }
            }
            "G0" | "G00" | "G1" | "G01" => {
                let (ox, oy, oz, oe) = (self.x, self.y, self.z, self.e);
                let sc = self.scale;
                if let Some(v) = param('X', &tokens) {
                    self.x = if self.abs_xyz { v * sc } else { self.x + v * sc };
                }
                if let Some(v) = param('Y', &tokens) {
                    self.y = if self.abs_xyz { v * sc } else { self.y + v * sc };
                }
                if let Some(v) = param('Z', &tokens) {
                    self.z = if self.abs_xyz { v * sc } else { self.z + v * sc };
                }
                let mut de = 0.0;
                if let Some(v) = param('E', &tokens) {
                    if self.abs_e {
                        de = v - oe;
                        self.e = v;
                    } else {
                        de = v;
                        self.e += v;
                    }
                }
                let moved = (self.x - ox).abs() > 1e-5 || (self.y - oy).abs() > 1e-5;
                let printing = (cmd == "G1" || cmd == "G01") && de > 1e-6 && moved;
                if printing {
                    if self.z > self.last_z + 0.001 && self.has_extrusion {
                        self.flush(self.z as f32);
                    } else if !self.has_extrusion {
                        self.layer_z = self.z as f32;
                    }
                    self.last_z = self.z;
                    self.has_extrusion = true;
                    self.grow([ox, oy, oz], [self.x, self.y, self.z]);
                }
                if moved {
                    if self.total < MAX_SEGMENTS {
                        let seg = [ox as f32, oy as f32, self.x as f32, self.y as f32];
                        if printing {
                            self.cur.print.extend_from_slice(&seg);
                        } else {
                            self.cur.travel.extend_from_slice(&seg);
                        }
                        self.total += 1;
                    } else {
                        self.s.truncated = true;
                    }
                }
            }
            _ => {}
        }
    }

    pub fn finish(mut self) -> Model {
        let has_moves = !self.cur.print.is_empty() || !self.cur.travel.is_empty();
        if has_moves && self.has_extrusion {
            let mut done = std::mem::take(&mut self.cur);
            done.z = self.layer_z;
            self.layers.push(done);
        } else if self.layers.is_empty() && has_moves {
            // CNC or laser G-code without an E axis: every move is a toolpath, in one layer.
            let mut done = std::mem::take(&mut self.cur);
            done.print.append(&mut done.travel);
            for seg in done.print.chunks_exact(4) {
                for (k, v) in [(0, seg[0]), (1, seg[1]), (0, seg[2]), (1, seg[3])] {
                    self.s.min[k] = self.s.min[k].min(v);
                    self.s.max[k] = self.s.max[k].max(v);
                }
            }
            done.z = self.layer_z;
            self.layers.push(done);
        }
        self.s.layer_count = self.s.layer_count.max(self.layers.len());
        Model { summary: self.s, layers: self.layers }
    }
}

/// Reads G-code from any reader, a line at a time (bytes that aren't UTF-8 are read as Latin-1).
pub fn parse<R: Read>(r: R) -> io::Result<Model> {
    let mut p = Parser::default();
    let mut rd = BufReader::with_capacity(1 << 20, r);
    let mut buf = Vec::with_capacity(256);
    loop {
        buf.clear();
        if rd.read_until(b'\n', &mut buf)? == 0 {
            break;
        }
        // A file with only CR line ends is one long "line"; split it here.
        for piece in buf.split(|b| *b == b'\r' || *b == b'\n') {
            match std::str::from_utf8(piece) {
                Ok(s) => p.line(s),
                Err(_) => p.line(&piece.iter().map(|b| *b as char).collect::<String>()),
            }
        }
    }
    Ok(p.finish())
}

#[cfg(test)]
pub fn parse_str(text: &str) -> Model {
    let mut p = Parser::default();
    for line in text.lines() {
        p.line(line);
    }
    p.finish()
}

fn plate_number(name: &str) -> Option<u32> {
    let lower = name.trim_start_matches('/').to_ascii_lowercase();
    lower.strip_prefix("metadata/plate_")?.strip_suffix(".gcode")?.parse().ok()
}

/// Plate numbers that have G-code in a sliced 3MF file, lowest first.
pub fn plates(path: &Path) -> Vec<u32> {
    let Ok(f) = File::open(path) else { return Vec::new() };
    let Ok(z) = zip::ZipArchive::new(BufReader::new(f)) else { return Vec::new() };
    let mut found: Vec<u32> = z.file_names().filter_map(|n| n.ok().and_then(|n| plate_number(&n))).collect();
    found.sort_unstable();
    found.dedup();
    found
}

fn with_plate<T>(path: &Path, plate: u32, f: impl FnOnce(&mut dyn Read) -> io::Result<T>) -> Result<T, String> {
    let file = File::open(path).map_err(|_| "That file isn't there any more.".to_string())?;
    let mut z = zip::ZipArchive::new(BufReader::new(file)).map_err(|_| "This 3MF file can't be opened.".to_string())?;
    let name = z.file_names().filter_map(|n| n.ok().map(|n| n.into_owned())).find(|n| plate_number(n) == Some(plate));
    let Some(name) = name else { return Err(format!("Plate {plate} has no G-code in this file.")) };
    let mut entry = z.by_name(&name).map_err(|_| format!("The G-code of plate {plate} can't be read."))?;
    f(&mut entry).map_err(|_| format!("The G-code of plate {plate} can't be read."))
}

/// The viewer's answer: a length, the JSON summary (padded to 4 bytes), then the moves.
pub fn encode(m: &Model, plates: &[u32], plate: Option<u32>) -> Vec<u8> {
    let s = &m.summary;
    let has_box = s.min[0] <= s.max[0] && s.min[1] <= s.max[1];
    let size = if has_box {
        let d = |k: usize| (s.max[k] - s.min[k]).max(0.0);
        if s.min[2] <= s.max[2] && d(2) > 0.001 {
            Some(format!("{:.1} × {:.1} × {:.1} mm", d(0), d(1), d(2)))
        } else {
            Some(format!("{:.1} × {:.1} mm", d(0), d(1)))
        }
    } else {
        None
    };
    let layers: Vec<serde_json::Value> = m.layers.iter().map(|l| serde_json::json!([l.z, l.print.len() / 4, l.travel.len() / 4])).collect();
    let head = serde_json::json!({
        "slicer": s.slicer,
        "time": s.time,
        "meters": s.meters,
        "grams": s.grams,
        "layerHeight": s.layer_height,
        "nozzle": s.nozzle,
        "bed": s.bed,
        "layerCount": s.layer_count,
        "box": if has_box { serde_json::json!([s.min[0], s.min[1], s.max[0], s.max[1]]) } else { serde_json::Value::Null },
        "size": size,
        "truncated": s.truncated,
        "layers": layers,
        "plates": plates,
        "plate": plate,
    });
    let mut json = serde_json::to_vec(&head).unwrap_or_else(|_| b"{}".to_vec());
    while json.len() % 4 != 0 {
        json.push(b' ');
    }
    let floats: usize = m.layers.iter().map(|l| l.print.len() + l.travel.len()).sum();
    let mut out = Vec::with_capacity(4 + json.len() + floats * 4);
    out.extend_from_slice(&(json.len() as u32).to_le_bytes());
    out.extend_from_slice(&json);
    for l in &m.layers {
        for v in l.print.iter().chain(l.travel.iter()) {
            out.extend_from_slice(&v.to_le_bytes());
        }
    }
    out
}

/// Reads a G-code file, or one plate of a sliced 3MF file (the first when none is asked for).
pub fn read(path: &Path, plate: Option<u32>) -> Result<Vec<u8>, String> {
    let name = path.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_default();
    if is_sliced_name(&name) {
        let list = plates(path);
        let Some(first) = list.first().copied() else { return Err("This 3MF file has no G-code.".into()) };
        let chosen = plate.filter(|p| list.contains(p)).unwrap_or(first);
        let model = with_plate(path, chosen, |r| parse(r))?;
        return Ok(encode(&model, &list, Some(chosen)));
    }
    let f = File::open(path).map_err(|_| "That file isn't there any more.".to_string())?;
    let model = parse(f).map_err(|_| "This G-code file can't be read.".to_string())?;
    Ok(encode(&model, &[], None))
}

/// The beginning of a plate's G-code, as text, for the Code tab.
pub fn plate_code(path: &Path, plate: u32) -> Result<(Vec<u8>, bool), String> {
    with_plate(path, plate, |r| {
        let mut buf = Vec::new();
        r.take(CODE_BYTES as u64 + 1).read_to_end(&mut buf)?;
        let cut = buf.len() > CODE_BYTES;
        if cut {
            buf.truncate(CODE_BYTES);
            if let Some(end) = buf.iter().rposition(|b| *b == b'\n') {
                buf.truncate(end + 1);
            }
        }
        Ok((buf, cut))
    })
}

fn plain<W: Write>(w: &mut W, code: u16, reason: &str, msg: &str) -> io::Result<()> {
    write!(w, "HTTP/1.1 {code} {reason}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n{msg}", msg.len())?;
    w.flush()
}

/// Answers `GET /_nx_ui/pc/gcode?path=…[&plate=n]`.
pub fn serve<W: Write>(head: &HttpRequestHead, w: &mut W) -> io::Result<()> {
    let path = Path::new(head.query.get("path").map(|s| s.as_str()).unwrap_or(""));
    if !path.is_file() {
        return plain(w, 404, "Not Found", "That file isn't there any more.");
    }
    let plate = head.query.get("plate").and_then(|p| p.parse::<u32>().ok());
    let started = Instant::now();
    match read(path, plate) {
        Ok(body) => {
            crate::nxlog::log(&format!("G-code view: {} ({} bytes) in {} ms", path.display(), body.len(), started.elapsed().as_millis()));
            write!(w, "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n", body.len())?;
            w.write_all(&body)?;
            w.flush()
        }
        Err(msg) => plain(w, 422, "Unprocessable Entity", &msg),
    }
}

/// Answers `GET /_nx_ui/pc/gcode-code?path=…&plate=n`.
pub fn serve_code<W: Write>(head: &HttpRequestHead, w: &mut W) -> io::Result<()> {
    let path = Path::new(head.query.get("path").map(|s| s.as_str()).unwrap_or(""));
    if !path.is_file() {
        return plain(w, 404, "Not Found", "That file isn't there any more.");
    }
    let plate = head.query.get("plate").and_then(|p| p.parse::<u32>().ok()).unwrap_or(1);
    match plate_code(path, plate) {
        Ok((body, cut)) => {
            write!(w, "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nX-NX-Cut: {}\r\n\r\n", body.len(), if cut { 1 } else { 0 })?;
            w.write_all(&body)?;
            w.flush()
        }
        Err(msg) => plain(w, 422, "Unprocessable Entity", &msg),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const PRUSA: &str = "; generated by PrusaSlicer 2.7.1\nM140 S60\nM104 S215\nG21\nG90\nM82\nG92 E0\n;LAYER_CHANGE\n;Z:0.2\nG1 Z0.2 F600\nG0 X10 Y10\nG1 X20 Y10 E1\nG1 X20 Y20 E2\nG0 X30 Y30\n;LAYER_CHANGE\n;Z:0.4\nG1 Z0.4\nG1 X10 Y30 E3\nG1 X10 Y10 E4 ; perimeter\n; filament used [mm] = 1234.5\n; filament used [g] = 3.7\n; estimated printing time (normal mode) = 1h 2m 3s\n; layer_height = 0.2\n";

    #[test]
    fn reads_layers_moves_and_what_the_slicer_wrote() {
        let m = parse_str(PRUSA);
        assert_eq!(m.layers.len(), 2);
        assert_eq!(m.layers[0].print.len() / 4, 2);
        // The move to the start and the one away after printing are travel.
        assert_eq!(m.layers[0].travel.len() / 4, 2);
        assert!((m.layers[0].z - 0.2).abs() < 1e-6);
        assert!((m.layers[1].z - 0.4).abs() < 1e-6);
        assert_eq!(m.layers[1].print.len() / 4, 2);
        let s = &m.summary;
        assert_eq!(s.slicer.as_deref(), Some("PrusaSlicer"));
        assert_eq!(s.time.as_deref(), Some("1h 2m 3s"));
        assert_eq!(s.nozzle, Some(215));
        assert_eq!(s.bed, Some(60));
        assert!((s.meters.unwrap() - 1.2345).abs() < 1e-9);
        assert_eq!(s.grams, Some(3.7));
        assert_eq!(s.layer_height, Some(0.2));
        assert_eq!(s.layer_count, 2);
        assert_eq!((s.min[0], s.min[1], s.max[0], s.max[1]), (10.0, 10.0, 30.0, 30.0));
    }

    #[test]
    fn bambu_time_relative_moves_inches_and_cura_time() {
        let m = parse_str("; HEADER_BLOCK_START\n; BambuStudio 01.09\n; model printing time: 1h 2m; total estimated time: 1h 8m 15s\nM83\nG91\nG20\nG1 Z0.01\nG1 X1 Y0 E0.5\nG1 X0 Y1 E0.5\n");
        assert_eq!(m.summary.slicer.as_deref(), Some("Bambu Studio"));
        assert_eq!(m.summary.time.as_deref(), Some("1h 8m 15s"));
        assert_eq!(m.layers.len(), 1);
        assert_eq!(m.layers[0].print, vec![0.0, 0.0, 25.4, 0.0, 25.4, 0.0, 25.4, 25.4]);
        let c = parse_str(";FLAVOR:Marlin\n;TIME:3725\n;Generated with Cura_SteamEngine 5.4.0\nG1 X1 Y1 E1\n");
        assert_eq!(c.summary.time.as_deref(), Some("1h 2m"));
        assert_eq!(c.summary.slicer.as_deref(), Some("Cura"));
    }

    #[test]
    fn cnc_code_without_extrusion_is_one_layer_of_toolpaths() {
        let m = parse_str("G21\nG90\nG0 X0 Y0\nG1 X50 Y0 F300 (cut)\nG1 X50 Y25\nG0 X0 Y0\n");
        assert_eq!(m.layers.len(), 1);
        assert_eq!(m.layers[0].print.len() / 4, 3);
        assert!(m.layers[0].travel.is_empty());
        assert_eq!((m.summary.max[0], m.summary.max[1]), (50.0, 25.0));
    }

    #[test]
    fn encodes_a_summary_then_the_moves() {
        let m = parse_str(PRUSA);
        let b = encode(&m, &[], None);
        let n = u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize;
        assert_eq!(n % 4, 0);
        let head: serde_json::Value = serde_json::from_slice(&b[4..4 + n]).unwrap();
        assert_eq!(head["layers"].as_array().unwrap().len(), 2);
        assert_eq!(head["layers"][0][1], 2);
        assert_eq!(head["size"], "20.0 × 20.0 × 0.2 mm");
        assert_eq!(head["nozzle"], 215);
        let floats = (b.len() - 4 - n) / 4;
        assert_eq!(floats, (2 + 2 + 2) * 4);
        let first = f32::from_le_bytes([b[4 + n], b[5 + n], b[6 + n], b[7 + n]]);
        assert_eq!(first, 10.0);
    }

    #[test]
    fn reads_the_plates_of_a_sliced_3mf_file() {
        let dir = std::env::temp_dir().join(format!("nx-gcode-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let p = dir.join("print.gcode.3mf");
        {
            let mut z = zip::ZipWriter::new(File::create(&p).unwrap());
            for (n, body) in [("Metadata/plate_2.gcode", "G1 X0 Y0\nG1 X5 Y0 E1\n"), ("Metadata/plate_1.gcode", PRUSA), ("3D/3dmodel.model", "<model/>")] {
                z.start_file(n, zip::write::SimpleFileOptions::default()).unwrap();
                z.write_all(body.as_bytes()).unwrap();
            }
            z.finish().unwrap();
        }
        assert!(handles("Print.GCODE.3mf") && handles("a.gcode") && handles("part.nc") && !handles("a.3mf"));
        assert_eq!(plates(&p), vec![1, 2]);
        let b = read(&p, Some(2)).unwrap();
        let n = u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize;
        let head: serde_json::Value = serde_json::from_slice(&b[4..4 + n]).unwrap();
        assert_eq!(head["plate"], 2);
        assert_eq!(head["plates"], serde_json::json!([1, 2]));
        let b = read(&p, None).unwrap();
        let n = u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as usize;
        let head: serde_json::Value = serde_json::from_slice(&b[4..4 + n]).unwrap();
        assert_eq!(head["plate"], 1);
        assert_eq!(head["slicer"], "PrusaSlicer");
        let (code, cut) = plate_code(&p, 2).unwrap();
        assert_eq!(code, b"G1 X0 Y0\nG1 X5 Y0 E1\n");
        assert!(!cut);
        assert!(plate_code(&p, 3).is_err());
        let _ = std::fs::remove_dir_all(&dir);
    }
}
