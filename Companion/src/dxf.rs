//! Build 69 (milestone 5): DXF drawings for the PC app's viewer, as on the iPhone (`App/DXF.swift`
//! and `App/DXFScene.swift`, ported line for line). Text and binary DXF of every version are read
//! into layers, line types, blocks, entities and layouts, then turned into what the drawing shows:
//! lines, fills, dots, text and pictures, with blocks placed, colors, line types and line weights
//! worked out, and hidden layers left out.
//!
//! `GET /_nx_ui/pc/dxf?path=…` answers with JSON: the sheets (the main drawing and each layout,
//! with its windows onto the main drawing), and for each a scene the window draws on a canvas.

use std::collections::HashMap;
use std::f64::consts::PI;
use std::fmt::Write as _;
use std::io::{self, Write};
use std::path::Path;
use std::time::Instant;

use crate::protocol::HttpRequestHead;

pub const MAX_BYTES: u64 = 150_000_000;

// ---------------------------------------------------------------- points and matrices

#[derive(Clone, Copy, Debug, Default, PartialEq)]
pub struct V {
    pub x: f64,
    pub y: f64,
    pub z: f64,
}

pub fn v(x: f64, y: f64, z: f64) -> V {
    V { x, y, z }
}

impl V {
    fn add(self, b: V) -> V {
        v(self.x + b.x, self.y + b.y, self.z + b.z)
    }
    fn sub(self, b: V) -> V {
        v(self.x - b.x, self.y - b.y, self.z - b.z)
    }
    fn mul(self, s: f64) -> V {
        v(self.x * s, self.y * s, self.z * s)
    }
    fn cross(self, b: V) -> V {
        v(self.y * b.z - self.z * b.y, self.z * b.x - self.x * b.z, self.x * b.y - self.y * b.x)
    }
    fn len(self) -> f64 {
        (self.x * self.x + self.y * self.y + self.z * self.z).sqrt()
    }
    fn unit(self) -> V {
        let l = self.len();
        if l > 0.0 {
            self.mul(1.0 / l)
        } else {
            self
        }
    }
}

/// Places points: the axes the unit vectors go to, then a shift.
#[derive(Clone, Copy, Debug)]
pub struct M {
    ax: V,
    ay: V,
    az: V,
    t: V,
}

impl M {
    const ID: M = M { ax: V { x: 1.0, y: 0.0, z: 0.0 }, ay: V { x: 0.0, y: 1.0, z: 0.0 }, az: V { x: 0.0, y: 0.0, z: 1.0 }, t: V { x: 0.0, y: 0.0, z: 0.0 } };
    fn apply(&self, p: V) -> V {
        v(
            self.ax.x * p.x + self.ay.x * p.y + self.az.x * p.z + self.t.x,
            self.ax.y * p.x + self.ay.y * p.y + self.az.y * p.z + self.t.y,
            self.ax.z * p.x + self.ay.z * p.y + self.az.z * p.z + self.t.z,
        )
    }
    fn vector(&self, p: V) -> V {
        v(
            self.ax.x * p.x + self.ay.x * p.y + self.az.x * p.z,
            self.ax.y * p.x + self.ay.y * p.y + self.az.y * p.z,
            self.ax.z * p.x + self.ay.z * p.y + self.az.z * p.z,
        )
    }
    /// a * b places with b first, then a.
    fn then(&self, b: &M) -> M {
        M { ax: self.vector(b.ax), ay: self.vector(b.ay), az: self.vector(b.az), t: self.apply(b.t) }
    }
    fn translation(t: V) -> M {
        M { t, ..M::ID }
    }
    fn scaling(x: f64, y: f64, z: f64) -> M {
        M { ax: v(x, 0.0, 0.0), ay: v(0.0, y, 0.0), az: v(0.0, 0.0, z), t: V::default() }
    }
    fn rotation(a: f64) -> M {
        M { ax: v(a.cos(), a.sin(), 0.0), ay: v(-a.sin(), a.cos(), 0.0), ..M::ID }
    }
    /// The object coordinate system of a flat entity (AutoCAD's arbitrary axis algorithm).
    fn ocs(normal: V) -> M {
        let n = normal.unit();
        if n.len() == 0.0 || (n.x.abs() < 1e-12 && n.y.abs() < 1e-12 && n.z > 0.0) {
            return M::ID;
        }
        let limit = 1.0 / 64.0;
        let axis = if n.x.abs() < limit && n.y.abs() < limit { v(0.0, 1.0, 0.0) } else { v(0.0, 0.0, 1.0) };
        let ax = axis.cross(n).unit();
        let ay = n.cross(ax).unit();
        M { ax, ay, az: n, t: V::default() }
    }
    /// How much lengths in the XY plane grow, for dashes and line widths.
    fn length_scale(&self) -> f64 {
        self.ax.cross(self.ay).len().sqrt()
    }
}

// ---------------------------------------------------------------- colors

/// A color: the drawing's foreground (AutoCAD color 7) or a fixed color.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Ink {
    Fg,
    Rgb(u8, u8, u8),
}

impl Ink {
    fn true_color(value: i64) -> Ink {
        Ink::Rgb(((value >> 16) & 0xFF) as u8, ((value >> 8) & 0xFF) as u8, (value & 0xFF) as u8)
    }
    /// The AutoCAD Color Index: 1–9 named colors, 10–249 shades of 24 hues, 250–255 grays.
    pub fn aci(index: i64) -> Ink {
        match index {
            1 => Ink::Rgb(255, 0, 0),
            2 => Ink::Rgb(255, 255, 0),
            3 => Ink::Rgb(0, 255, 0),
            4 => Ink::Rgb(0, 255, 255),
            5 => Ink::Rgb(0, 0, 255),
            6 => Ink::Rgb(255, 0, 255),
            8 => Ink::Rgb(128, 128, 128),
            9 => Ink::Rgb(192, 192, 192),
            10..=249 => {
                let hue = ((index - 10) / 10) as f64 * 15.0;
                let variant = (index - 10) % 10;
                let level = [255.0, 165.0, 127.0, 76.0, 38.0][(variant / 2) as usize];
                let pale = variant % 2 == 1;
                let full = hue_color(hue);
                let shade = |part: f64| -> u8 {
                    let base = if pale { part + ((255.0 - part) / 2.0).floor() } else { part };
                    (base * level / 255.0).round().clamp(0.0, 255.0) as u8
                };
                Ink::Rgb(shade(full.0), shade(full.1), shade(full.2))
            }
            250..=255 => {
                let g = [51u8, 80, 105, 130, 190, 255][(index - 250) as usize];
                Ink::Rgb(g, g, g)
            }
            _ => Ink::Fg,
        }
    }
    fn css(&self) -> String {
        match self {
            Ink::Fg => "fg".into(),
            Ink::Rgb(r, g, b) => format!("#{r:02x}{g:02x}{b:02x}"),
        }
    }
}

fn hue_color(hue: f64) -> (f64, f64, f64) {
    let h = (hue % 360.0) / 60.0;
    let sector = h as i64;
    let f = h - sector as f64;
    let up = (255.0 * f).floor();
    let down = (255.0 * (1.0 - f)).floor();
    match sector {
        0 => (255.0, up, 0.0),
        1 => (down, 255.0, 0.0),
        2 => (0.0, 255.0, up),
        3 => (0.0, down, 255.0),
        4 => (up, 0.0, 255.0),
        _ => (255.0, 0.0, down),
    }
}

// ---------------------------------------------------------------- tags

#[derive(Clone, Debug)]
pub enum Val {
    Text(String),
    Num(f64),
    Int(i64),
}

/// One group code and its value.
#[derive(Clone, Debug)]
pub struct Tag {
    pub code: i32,
    pub val: Val,
}

impl Tag {
    fn f(&self) -> f64 {
        match &self.val {
            Val::Num(n) => *n,
            Val::Int(i) => *i as f64,
            Val::Text(t) => t.trim().parse().unwrap_or(0.0),
        }
    }
    fn i(&self) -> i64 {
        match &self.val {
            Val::Int(i) => *i,
            Val::Num(n) => {
                if n.is_finite() && n.abs() < 1e15 {
                    *n as i64
                } else {
                    0
                }
            }
            Val::Text(t) => t.trim().parse().unwrap_or(0),
        }
    }
    fn s(&self) -> String {
        match &self.val {
            Val::Text(t) => t.clone(),
            Val::Num(n) => n.to_string(),
            Val::Int(i) => i.to_string(),
        }
    }
    fn word(&self) -> String {
        self.s().trim().to_uppercase()
    }
}

#[derive(PartialEq)]
enum Kind {
    Text,
    Number,
    Integer,
    Binary,
}

/// The type of value each group code holds, as the DXF reference defines it.
fn kind(code: i32) -> Kind {
    match code {
        10..=59 | 110..=149 | 210..=239 | 460..=469 | 1010..=1059 => Kind::Number,
        60..=79 | 90..=99 | 160..=179 | 270..=299 | 370..=389 | 400..=409 | 420..=429 | 440..=459 | 1060..=1071 => Kind::Integer,
        310..=319 | 1004 => Kind::Binary,
        _ => Kind::Text,
    }
}

/// Bytes of an integer value in a binary DXF.
fn integer_size(code: i32) -> usize {
    match code {
        290..=299 => 1,
        90..=99 | 420..=429 | 440..=459 | 1071 => 4,
        160..=169 => 8,
        _ => 2,
    }
}

const BINARY_SENTINEL: &[u8] = b"AutoCAD Binary DXF\r\n\x1a\x00";

/// Windows code page 1252 for bytes 0x80–0x9F; the rest are Latin-1.
const CP1252: [u16; 32] = [
    0x20AC, 0x81, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160, 0x2039, 0x0152, 0x8D, 0x017D, 0x8F, 0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014, 0x02DC, 0x2122,
    0x0161, 0x203A, 0x0153, 0x9D, 0x017E, 0x0178,
];

/// Text is UTF-8 in files from AutoCAD 2007 on, and Windows code page 1252 in most older ones.
fn text_of(b: &[u8]) -> String {
    match std::str::from_utf8(b) {
        Ok(s) => s.to_string(),
        Err(_) => b
            .iter()
            .map(|&c| if (0x80..0xA0).contains(&c) { char::from_u32(CP1252[(c - 0x80) as usize] as u32).unwrap_or('?') } else { c as char })
            .collect(),
    }
}

/// A whole-line integer, or None when the line holds something else.
fn integer(b: &[u8]) -> Option<i64> {
    let s = std::str::from_utf8(b).ok()?.trim_matches([' ', '\t', '\r']);
    if s.is_empty() || s.len() > 19 {
        return None;
    }
    let digits = s.strip_prefix(['-', '+']).unwrap_or(s);
    if digits.is_empty() || !digits.bytes().all(|c| c.is_ascii_digit()) {
        return None;
    }
    s.parse().ok()
}

/// A number as C's strtod reads it: the longest number at the start; 0 when there is none.
fn number(b: &[u8]) -> f64 {
    let s = String::from_utf8_lossy(b);
    let s = s.trim_start_matches([' ', '\t']);
    let s = s.trim_end_matches([' ', '\t', '\r']);
    if let Ok(n) = s.parse::<f64>() {
        return n;
    }
    let bytes = s.as_bytes();
    let mut end = 0;
    let mut i = 0;
    if i < bytes.len() && (bytes[i] == b'-' || bytes[i] == b'+') {
        i += 1;
    }
    let mut digits = false;
    while i < bytes.len() && bytes[i].is_ascii_digit() {
        i += 1;
        digits = true;
    }
    if i < bytes.len() && bytes[i] == b'.' {
        i += 1;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
            digits = true;
        }
    }
    if digits {
        end = i;
        if i < bytes.len() && (bytes[i] == b'e' || bytes[i] == b'E') {
            let mut j = i + 1;
            if j < bytes.len() && (bytes[j] == b'-' || bytes[j] == b'+') {
                j += 1;
            }
            let start = j;
            while j < bytes.len() && bytes[j].is_ascii_digit() {
                j += 1;
            }
            if j > start {
                end = j;
            }
        }
    }
    s[..end].parse().unwrap_or(0.0)
}

pub fn tags(data: &[u8]) -> Result<Vec<Tag>, String> {
    if data.starts_with(BINARY_SENTINEL) {
        return binary_tags(data);
    }
    text_tags(data)
}

fn text_tags(b: &[u8]) -> Result<Vec<Tag>, String> {
    let mut out = Vec::with_capacity(b.len() / 16);
    let end = b.len();
    let mut pos = if b.starts_with(&[0xEF, 0xBB, 0xBF]) { 3 } else { 0 };
    let next_line = |pos: &mut usize| -> (usize, usize) {
        let start = *pos;
        while *pos < end && b[*pos] != b'\n' && b[*pos] != b'\r' {
            *pos += 1;
        }
        let stop = *pos;
        if *pos < end {
            if b[*pos] == b'\r' && *pos + 1 < end && b[*pos + 1] == b'\n' {
                *pos += 2;
            } else {
                *pos += 1;
            }
        }
        (start, stop)
    };
    while pos < end {
        let (cs, ce) = next_line(&mut pos);
        let Some(code) = integer(&b[cs..ce]) else {
            if b[cs..ce].iter().all(|c| *c == b' ' || *c == b'\t' || *c == b'\r') {
                continue;
            }
            return Err("This DXF file is damaged, or it's another kind of file.".into());
        };
        let code = code as i32;
        let (vs, ve) = next_line(&mut pos);
        let raw = &b[vs..ve];
        match kind(code) {
            Kind::Number => out.push(Tag { code, val: Val::Num(number(raw)) }),
            Kind::Integer => {
                let value = integer(raw).unwrap_or_else(|| {
                    let n = number(raw);
                    if n.is_finite() && n.abs() < 1e15 {
                        n as i64
                    } else {
                        0
                    }
                });
                out.push(Tag { code, val: Val::Int(value) });
            }
            Kind::Binary => out.push(Tag { code, val: Val::Text(String::new()) }),
            Kind::Text => {
                let t = text_of(raw);
                let eof = code == 0 && t.trim() == "EOF";
                out.push(Tag { code, val: Val::Text(t) });
                if eof {
                    break;
                }
            }
        }
    }
    Ok(out)
}

fn binary_tags(b: &[u8]) -> Result<Vec<Tag>, String> {
    let count = b.len();
    let mut i = BINARY_SENTINEL.len();
    // Release 12 files use 1-byte group codes; later ones use 2 bytes.
    let short = count > i + 1 && b[i] == 0 && b[i + 1] != 0;
    let cut = || "This binary DXF file is cut short.".to_string();
    let mut out = Vec::with_capacity(count / 10);
    while i < count {
        let code: i32 = if short {
            let mut c = b[i] as i32;
            i += 1;
            if c == 255 {
                if i + 2 > count {
                    return Err(cut());
                }
                c = b[i] as i32 | (b[i + 1] as i32) << 8;
                i += 2;
            }
            c
        } else {
            if i + 2 > count {
                return Err(cut());
            }
            let c = b[i] as i32 | (b[i + 1] as i32) << 8;
            i += 2;
            c
        };
        match kind(code) {
            Kind::Binary => {
                if i >= count {
                    return Err(cut());
                }
                let n = b[i] as usize;
                i += 1 + n;
                if i > count {
                    return Err(cut());
                }
                out.push(Tag { code, val: Val::Text(String::new()) });
            }
            Kind::Number => {
                if i + 8 > count {
                    return Err(cut());
                }
                let mut raw = [0u8; 8];
                raw.copy_from_slice(&b[i..i + 8]);
                i += 8;
                out.push(Tag { code, val: Val::Num(f64::from_le_bytes(raw)) });
            }
            Kind::Integer => {
                let size = integer_size(code);
                if i + size > count {
                    return Err(cut());
                }
                let mut raw: u64 = 0;
                for k in 0..size {
                    raw |= (b[i + k] as u64) << (8 * k);
                }
                i += size;
                let value = match size {
                    1 => raw as u8 as i8 as i64,
                    2 => raw as u16 as i16 as i64,
                    4 => raw as u32 as i32 as i64,
                    _ => raw as i64,
                };
                out.push(Tag { code, val: Val::Int(value) });
            }
            Kind::Text => {
                let mut e = i;
                while e < count && b[e] != 0 {
                    e += 1;
                }
                let t = text_of(&b[i..e]);
                i = e + 1;
                let eof = code == 0 && t == "EOF";
                out.push(Tag { code, val: Val::Text(t) });
                if eof {
                    break;
                }
            }
        }
    }
    Ok(out)
}

// ---------------------------------------------------------------- document

/// An entity or table entry: its type, its tags, and the vertices or attributes that follow it.
#[derive(Clone, Debug, Default)]
pub struct Entity {
    pub kind: String,
    pub tags: Vec<Tag>,
    pub children: Vec<Entity>,
}

impl Entity {
    fn tag(&self, code: i32) -> Option<&Tag> {
        self.tags.iter().find(|t| t.code == code)
    }
    fn has(&self, code: i32) -> bool {
        self.tags.iter().any(|t| t.code == code)
    }
    fn f(&self, code: i32, fallback: f64) -> f64 {
        self.tag(code).map(|t| t.f()).unwrap_or(fallback)
    }
    fn d(&self, code: i32) -> f64 {
        self.f(code, 0.0)
    }
    fn i(&self, code: i32, fallback: i64) -> i64 {
        self.tag(code).map(|t| t.i()).unwrap_or(fallback)
    }
    fn s(&self, code: i32, fallback: &str) -> String {
        self.tag(code).map(|t| t.s()).unwrap_or_else(|| fallback.to_string())
    }
    /// The point at a code: X there, Y at code + 10 and Z at code + 20.
    fn point(&self, code: i32) -> V {
        v(self.d(code), self.d(code + 10), self.d(code + 20))
    }
    /// The extrusion direction of a flat entity; up when the file gives none.
    fn normal(&self) -> V {
        if self.has(210) || self.has(220) || self.has(230) {
            v(self.d(210), self.d(220), self.f(230, 1.0))
        } else {
            v(0.0, 0.0, 1.0)
        }
    }
}

#[derive(Clone, Debug)]
struct Layer {
    ink: Ink,
    off: bool,
    frozen: bool,
    line_type: String,
    weight: i64,
}

impl Default for Layer {
    fn default() -> Self {
        Layer { ink: Ink::Fg, off: false, frozen: false, line_type: "CONTINUOUS".into(), weight: -3 }
    }
}

struct Block {
    base: V,
    entities: Vec<Entity>,
}

struct LayoutSource {
    name: String,
    entities: Vec<Entity>,
    low: Option<V>,
    high: Option<V>,
}

/// Everything read from a file. Names of layers, line types, styles and blocks are upper case.
pub struct Document {
    units: i64,
    line_type_scale: f64,
    layers: HashMap<String, Layer>,
    layer_names: HashMap<String, String>,
    line_types: HashMap<String, Vec<f64>>,
    width_factors: HashMap<String, f64>,
    blocks: HashMap<String, Block>,
    model: Vec<Entity>,
    paper: Vec<Entity>,
    layouts: Vec<LayoutSource>,
    pictures: HashMap<String, String>,
}

fn records(tags: &[Tag]) -> Vec<Entity> {
    let mut out: Vec<Entity> = Vec::new();
    let mut i = 0;
    while i < tags.len() {
        if tags[i].code != 0 {
            i += 1;
            continue;
        }
        let kind = tags[i].word();
        let mut next = i + 1;
        while next < tags.len() && tags[next].code != 0 {
            next += 1;
        }
        let e = Entity { kind: kind.clone(), tags: tags[i + 1..next].to_vec(), children: Vec::new() };
        match kind.as_str() {
            "VERTEX" | "ATTRIB" => {
                if let Some(last) = out.last_mut() {
                    last.children.push(e);
                }
            }
            "SEQEND" => {}
            _ => out.push(e),
        }
        i = next;
    }
    out
}

impl Document {
    pub fn new(tags: &[Tag]) -> Document {
        let mut d = Document {
            units: 0,
            line_type_scale: 1.0,
            layers: HashMap::new(),
            layer_names: HashMap::new(),
            line_types: HashMap::new(),
            width_factors: HashMap::new(),
            blocks: HashMap::new(),
            model: Vec::new(),
            paper: Vec::new(),
            layouts: Vec::new(),
            pictures: HashMap::new(),
        };
        let mut block_records: HashMap<String, String> = HashMap::new();
        let mut layout_records: Vec<(String, i64, String, V, V)> = Vec::new();
        let mut i = 0;
        while i < tags.len() {
            if !(tags[i].code == 0 && tags[i].word() == "SECTION") {
                i += 1;
                continue;
            }
            let name = if i + 1 < tags.len() && tags[i + 1].code == 2 { tags[i + 1].word() } else { String::new() };
            let mut end = i + 1;
            while end < tags.len() && !(tags[end].code == 0 && tags[end].word() == "ENDSEC") {
                end += 1;
            }
            let body = &tags[(i + 2).min(end)..end];
            match name.as_str() {
                "HEADER" => {
                    for k in 0..body.len().saturating_sub(1) {
                        if body[k].code == 9 {
                            let value = &body[k + 1];
                            match body[k].word().as_str() {
                                "$INSUNITS" => d.units = value.i(),
                                "$LTSCALE" => {
                                    if value.f() > 0.0 {
                                        d.line_type_scale = value.f()
                                    }
                                }
                                _ => {}
                            }
                        }
                    }
                }
                "TABLES" => {
                    for r in records(body) {
                        match r.kind.as_str() {
                            "LAYER" => {
                                let name = r.s(2, "").to_uppercase();
                                let color = r.i(62, 7);
                                let layer = Layer {
                                    off: color < 0,
                                    frozen: r.i(70, 0) & 1 != 0,
                                    ink: match r.tag(420) {
                                        Some(t) => Ink::true_color(t.i()),
                                        None => Ink::aci(color.abs()),
                                    },
                                    line_type: r.s(6, "CONTINUOUS").to_uppercase(),
                                    weight: r.i(370, -3),
                                };
                                d.layers.insert(name.clone(), layer);
                                if let Some(h) = r.tag(5) {
                                    d.layer_names.insert(h.s().to_uppercase(), name);
                                }
                            }
                            "LTYPE" => {
                                // Line types with text or shapes in them stay solid.
                                let complex = r.tags.iter().any(|t| t.code == 74 && t.i() != 0);
                                let pattern = if complex { Vec::new() } else { r.tags.iter().filter(|t| t.code == 49).map(|t| t.f()).collect() };
                                d.line_types.insert(r.s(2, "").to_uppercase(), pattern);
                            }
                            "STYLE" => {
                                let factor = r.f(41, 1.0);
                                d.width_factors.insert(r.s(2, "").to_uppercase(), if factor > 0.0 { factor } else { 1.0 });
                            }
                            "BLOCK_RECORD" => {
                                if let Some(h) = r.tag(5) {
                                    block_records.insert(h.s().to_uppercase(), r.s(2, ""));
                                }
                            }
                            _ => {}
                        }
                    }
                }
                "BLOCKS" => {
                    let mut current: Option<(String, V, bool)> = None;
                    let mut entities: Vec<Entity> = Vec::new();
                    for r in records(body) {
                        match r.kind.as_str() {
                            "BLOCK" => {
                                // An external reference points to another file, which isn't available here.
                                current = Some((r.s(2, ""), r.point(10), r.i(70, 0) & 4 != 0));
                                entities = Vec::new();
                            }
                            "ENDBLK" => {
                                if let Some((name, base, external)) = current.take() {
                                    let list = if external { Vec::new() } else { std::mem::take(&mut entities) };
                                    d.blocks.insert(name.to_uppercase(), Block { base, entities: list });
                                }
                                entities = Vec::new();
                            }
                            _ => entities.push(r),
                        }
                    }
                }
                "ENTITIES" => {
                    for e in records(body) {
                        if e.i(67, 0) == 1 {
                            d.paper.push(e);
                        } else {
                            d.model.push(e);
                        }
                    }
                }
                "OBJECTS" => {
                    for r in records(body) {
                        match r.kind.as_str() {
                            "LAYOUT" => {
                                let mut inside = false;
                                let (mut name, mut order, mut block) = (String::new(), 0i64, String::new());
                                let (mut low, mut high) = (V::default(), V::default());
                                for t in &r.tags {
                                    if t.code == 100 {
                                        inside = t.s().trim() == "AcDbLayout";
                                        continue;
                                    }
                                    if !inside {
                                        continue;
                                    }
                                    match t.code {
                                        1 => name = t.s(),
                                        71 => order = t.i(),
                                        10 => low.x = t.f(),
                                        20 => low.y = t.f(),
                                        11 => high.x = t.f(),
                                        21 => high.y = t.f(),
                                        330 => block = t.s().to_uppercase(),
                                        _ => {}
                                    }
                                }
                                layout_records.push((name, order, block, low, high));
                            }
                            "IMAGEDEF" => {
                                if let Some(h) = r.tag(5) {
                                    d.pictures.insert(h.s().to_uppercase(), r.s(1, ""));
                                }
                            }
                            _ => {}
                        }
                    }
                }
                _ => {}
            }
            i = end + 1;
        }
        // Some programs keep the drawing in the model space block instead of the entities section.
        if d.model.is_empty() {
            if let Some(b) = d.blocks.get("*MODEL_SPACE") {
                d.model = b.entities.clone();
            }
        }
        if d.paper.is_empty() {
            if let Some(b) = d.blocks.get("*PAPER_SPACE") {
                d.paper = b.entities.clone();
            }
        }
        layout_records.sort_by_key(|r| r.1);
        for (name, _, block, low, high) in layout_records {
            if name.to_uppercase() == "MODEL" {
                continue;
            }
            let bname = block_records.get(&block).cloned().unwrap_or_default().to_uppercase();
            let entities = if bname == "*PAPER_SPACE" { d.paper.clone() } else { d.blocks.get(&bname).map(|b| b.entities.clone()).unwrap_or_default() };
            if entities.is_empty() {
                continue;
            }
            let valid = high.x > low.x && high.y > low.y && high.x.abs() < 1e19;
            d.layouts.push(LayoutSource { name, entities, low: valid.then_some(low), high: valid.then_some(high) });
        }
        // Files before AutoCAD 2000 have one sheet and no layout objects.
        if d.layouts.is_empty() && !d.paper.is_empty() {
            d.layouts.push(LayoutSource { name: "Layout".into(), entities: d.paper.clone(), low: None, high: None });
        }
        d
    }

    /// True when the main drawing holds 3D solids, which can't be shown.
    fn has_solids(&self) -> bool {
        self.model.iter().any(|e| ["3DSOLID", "BODY", "REGION", "SURFACE", "EXTRUDEDSURFACE", "REVOLVEDSURFACE"].contains(&e.kind.as_str()))
    }
}

// ---------------------------------------------------------------- scene

#[derive(Clone, Debug, PartialEq)]
pub struct Look {
    pub ink: Ink,
    /// On-screen thickness in points for a line weight; 0 is a thin line.
    pub weight: f64,
    /// Dash and gap lengths in drawing units, starting with a dash; empty is a solid line.
    pub dashes: Vec<f64>,
}

#[derive(Clone, Debug)]
pub struct PathItem {
    pub points: Vec<V>,
    pub closed: bool,
    pub look: Look,
    /// A polyline's own width in drawing units; 0 when it has none.
    pub width: f64,
    pub layer: String,
}

#[derive(Clone, Debug)]
pub struct Fill {
    pub rings: Vec<Vec<V>>,
    pub ink: Ink,
    pub layer: String,
}

#[derive(Clone, Debug)]
pub struct Dot {
    pub point: V,
    pub ink: Ink,
    pub layer: String,
}

/// A flat face of a 3D surface (3D faces and meshes); the 2D view draws its edges, the 3D view the face.
#[derive(Clone, Debug)]
pub struct Face {
    pub corners: Vec<V>,
    pub ink: Ink,
    pub layer: String,
}

/// Text: its lines, where it sits and which way it runs, in the drawing's units.
#[derive(Clone, Debug)]
pub struct Label {
    pub text: String,
    pub origin: V,
    pub x_axis: V,
    pub y_axis: V,
    pub height: f64,
    pub width_factor: f64,
    /// 0 left, 1 center, 2 right.
    pub horizontal: i64,
    /// 0 baseline, 1 bottom, 2 middle, 3 top.
    pub vertical: i64,
    pub wrap: f64,
    pub spacing: f64,
    pub fit: f64,
    pub stretch: bool,
    pub ink: Ink,
    pub layer: String,
}

#[derive(Clone, Debug)]
pub struct Picture {
    pub file: String,
    pub corner: V,
    pub u: V,
    pub v: V,
    pub layer: String,
    pub ink: Ink,
}

#[derive(Clone, Copy, Debug)]
pub struct BBox {
    pub min_x: f64,
    pub min_y: f64,
    pub max_x: f64,
    pub max_y: f64,
}

impl Default for BBox {
    fn default() -> Self {
        BBox { min_x: f64::INFINITY, min_y: f64::INFINITY, max_x: f64::NEG_INFINITY, max_y: f64::NEG_INFINITY }
    }
}

impl BBox {
    pub fn is_empty(&self) -> bool {
        self.min_x > self.max_x || self.min_y > self.max_y
    }
    fn width(&self) -> f64 {
        if self.is_empty() {
            0.0
        } else {
            self.max_x - self.min_x
        }
    }
    fn height(&self) -> f64 {
        if self.is_empty() {
            0.0
        } else {
            self.max_y - self.min_y
        }
    }
    fn add(&mut self, p: V) {
        if !p.x.is_finite() || !p.y.is_finite() {
            return;
        }
        self.min_x = self.min_x.min(p.x);
        self.min_y = self.min_y.min(p.y);
        self.max_x = self.max_x.max(p.x);
        self.max_y = self.max_y.max(p.y);
    }
    fn add_box(&mut self, b: &BBox) {
        if b.is_empty() {
            return;
        }
        self.add(v(b.min_x, b.min_y, 0.0));
        self.add(v(b.max_x, b.max_y, 0.0));
    }
}

#[derive(Default, Debug)]
pub struct Scene {
    pub paths: Vec<PathItem>,
    pub fills: Vec<Fill>,
    pub dots: Vec<Dot>,
    pub faces: Vec<Face>,
    pub labels: Vec<Label>,
    pub pictures: Vec<Picture>,
    pub bbox: BBox,
}

impl Scene {
    pub fn is_empty(&self) -> bool {
        self.paths.is_empty() && self.fills.is_empty() && self.dots.is_empty() && self.faces.is_empty() && self.labels.is_empty() && self.pictures.is_empty()
    }
}

/// A window in a layout onto the main drawing, seen from the top.
#[derive(Clone, Debug)]
pub struct Viewport {
    pub center: V,
    pub width: f64,
    pub height: f64,
    pub view_center: V,
    pub view_height: f64,
    pub target: V,
    pub twist: f64,
    pub hidden: Vec<String>,
}

pub struct Sheet {
    pub name: String,
    pub is_model: bool,
    pub scene: Scene,
    pub viewports: Vec<Viewport>,
    pub paper: Option<BBox>,
    pub bbox: BBox,
}

pub struct Drawing {
    pub sheets: Vec<Sheet>,
    /// The main drawing's scene, which layout windows show; None when it is the first sheet.
    pub model: Option<Scene>,
    pub units: i64,
    pub size_text: Option<String>,
}

pub fn unit_symbol(units: i64) -> &'static str {
    match units {
        1 => "in",
        2 => "ft",
        3 => "mi",
        4 => "mm",
        5 => "cm",
        6 => "m",
        7 => "km",
        8 => "µin",
        9 => "mil",
        10 => "yd",
        11 => "Å",
        12 => "nm",
        13 => "µm",
        14 => "dm",
        15 => "dam",
        16 => "hm",
        17 => "Gm",
        18 => "AU",
        19 => "ly",
        20 => "pc",
        _ => "units",
    }
}

pub fn number_text(value: f64) -> String {
    let mut t = format!("{value:.2}");
    while t.contains('.') && (t.ends_with('0') || t.ends_with('.')) {
        t.pop();
    }
    t
}

#[derive(Clone)]
struct Inherited {
    layer: Option<String>,
    ink: Ink,
    line_type: String,
    weight: i64,
    line_type_scale: f64,
}

impl Default for Inherited {
    fn default() -> Self {
        Inherited { layer: None, ink: Ink::Fg, line_type: "CONTINUOUS".into(), weight: -3, line_type_scale: 1.0 }
    }
}

struct Props {
    layer: String,
    ink: Ink,
    look: Look,
    visible: bool,
    frozen: bool,
    line_type: String,
    weight: i64,
    line_type_scale: f64,
}

impl Props {
    fn inherited(&self) -> Inherited {
        Inherited { layer: Some(self.layer.clone()), ink: self.ink, line_type: self.line_type.clone(), weight: self.weight, line_type_scale: self.line_type_scale }
    }
}

struct Endless {
    origin: V,
    direction: V,
    ray: bool,
    look: Look,
    layer: String,
}

/// Reads hatch boundaries tag by tag.
struct Cursor<'a> {
    tags: &'a [Tag],
    index: usize,
}

impl Cursor<'_> {
    fn code(&self) -> Option<i32> {
        self.tags.get(self.index).map(|t| t.code)
    }
    fn take(&mut self, code: i32) -> Option<&Tag> {
        if self.index < self.tags.len() && self.tags[self.index].code == code {
            self.index += 1;
            Some(&self.tags[self.index - 1])
        } else {
            None
        }
    }
    fn f(&mut self, code: i32) -> Option<f64> {
        self.take(code).map(|t| t.f())
    }
    fn i(&mut self, code: i32) -> Option<i64> {
        self.take(code).map(|t| t.i())
    }
}

/// Turns entities into a scene, placing blocks and working out what each entity inherits.
struct Builder<'a> {
    doc: &'a Document,
    scene: Scene,
    chain: Vec<String>,
    endless: Vec<Endless>,
    /// Pieces made so far; a drawing that would make more is cut short instead of filling memory.
    budget: usize,
}

const MAX_POINTS: usize = 20_000_000;

fn deg(a: f64) -> f64 {
    a * PI / 180.0
}

impl<'a> Builder<'a> {
    fn new(doc: &'a Document) -> Self {
        Builder { doc, scene: Scene::default(), chain: Vec::new(), endless: Vec::new(), budget: 0 }
    }

    fn build(&mut self, entities: &[Entity]) -> Scene {
        self.scene = Scene::default();
        self.chain.clear();
        self.endless.clear();
        self.budget = 0;
        self.add_all(entities, &M::ID, &Inherited::default());
        // Lines without ends (XLINE, RAY) run across everything else.
        let mut bx = self.scene.bbox;
        if bx.is_empty() {
            for l in &self.endless {
                bx.add(l.origin);
            }
        }
        if !bx.is_empty() {
            let cx = (bx.min_x + bx.max_x) / 2.0;
            let cy = (bx.min_y + bx.max_y) / 2.0;
            let diagonal = (bx.width() * bx.width() + bx.height() * bx.height()).sqrt();
            for l in std::mem::take(&mut self.endless) {
                let dir = l.direction.unit();
                if dir.len() == 0.0 {
                    continue;
                }
                let reach = (diagonal + (l.origin.x - cx).hypot(l.origin.y - cy)) * 1.2 + 1.0;
                let start = if l.ray { l.origin } else { l.origin.sub(dir.mul(reach)) };
                let end = l.origin.add(dir.mul(reach));
                self.scene.paths.push(PathItem { points: vec![start, end], closed: false, look: l.look, width: 0.0, layer: l.layer });
            }
        }
        std::mem::take(&mut self.scene)
    }

    fn add_all(&mut self, entities: &[Entity], m: &M, inh: &Inherited) {
        for e in entities {
            if self.budget > MAX_POINTS {
                return;
            }
            self.add(e, m, inh);
        }
    }

    fn add(&mut self, e: &Entity, m: &M, inh: &Inherited) {
        let p = self.properties(e, m, inh);
        match e.kind.as_str() {
            "INSERT" => self.insert(e, m, &p),
            "ACAD_TABLE" => self.table(e, m, &p),
            "DIMENSION" | "ARC_DIMENSION" | "LARGE_RADIAL_DIMENSION" => self.dimension(e, m, &p),
            _ => {
                if !p.visible {
                    return;
                }
                match e.kind.as_str() {
                    "LINE" => self.stroke(vec![m.apply(e.point(10)), m.apply(e.point(11))], false, &p, 0.0),
                    "POINT" => self.dot(m.apply(e.point(10)), &p),
                    "CIRCLE" | "ARC" => self.circle(e, m, &p),
                    "ELLIPSE" => self.ellipse(e, m, &p),
                    "LWPOLYLINE" => self.light_polyline(e, m, &p),
                    "POLYLINE" => self.polyline(e, m, &p),
                    "SPLINE" => self.spline(e, m, &p),
                    "TEXT" | "ATTRIB" => self.text(e, m, &p),
                    "MTEXT" => self.mtext(e, m, &p),
                    "SOLID" | "TRACE" => self.solid(e, m, &p),
                    "3DFACE" => self.face_entity(e, m, &p),
                    "MESH" => self.mesh(e, m, &p),
                    "HATCH" => self.hatch(e, m, &p),
                    "IMAGE" => self.image(e, m, &p),
                    "LEADER" => self.sequence(e, m, &p, 10, false),
                    "MLINE" => self.sequence(e, m, &p, 11, e.i(71, 0) & 2 != 0),
                    "XLINE" | "RAY" => self.endless.push(Endless {
                        origin: m.apply(e.point(10)),
                        direction: m.vector(e.point(11)),
                        ray: e.kind == "RAY",
                        look: p.look.clone(),
                        layer: p.layer.clone(),
                    }),
                    "VIEWPORT" => self.viewport_frame(e, &p),
                    _ => {}
                }
            }
        }
    }

    /// Layer, color, line type and line weight, including what a block's parts take from the block reference.
    fn properties(&self, e: &Entity, m: &M, inh: &Inherited) -> Props {
        let mut layer_name = e.s(8, "0").to_uppercase();
        // Parts of a block on layer 0 take the layer of the block reference.
        if layer_name == "0" {
            if let Some(outer) = &inh.layer {
                layer_name = outer.clone();
            }
        }
        let layer = self.doc.layers.get(&layer_name).cloned().unwrap_or_default();
        let ink = if let Some(t) = e.tag(420) {
            Ink::true_color(t.i())
        } else {
            match e.i(62, 256) {
                0 => inh.ink,
                i @ 1..=255 => Ink::aci(i),
                _ => layer.ink,
            }
        };
        let mut line_type = e.s(6, "BYLAYER").to_uppercase();
        if line_type == "BYLAYER" {
            line_type = layer.line_type.clone();
        } else if line_type == "BYBLOCK" {
            line_type = inh.line_type.clone();
        }
        let mut weight = e.i(370, -1);
        if weight == -1 {
            weight = layer.weight;
        } else if weight == -2 {
            weight = inh.weight;
        }
        let type_scale = e.f(48, 1.0) * inh.line_type_scale;
        let dash_scale = type_scale * self.doc.line_type_scale * m.length_scale();
        let pattern = self.doc.line_types.get(&line_type).cloned().unwrap_or_default();
        let look = Look { ink, weight: points(weight), dashes: dashes(&pattern, dash_scale) };
        let invisible = e.i(60, 0) == 1;
        Props {
            layer: layer_name,
            ink,
            look,
            visible: !layer.off && !layer.frozen && !invisible,
            frozen: layer.frozen || invisible,
            line_type,
            weight,
            line_type_scale: type_scale,
        }
    }

    // ---- adding to the scene

    fn stroke(&mut self, pts: Vec<V>, closed: bool, p: &Props, width: f64) {
        if pts.len() < 2 {
            return;
        }
        self.budget += pts.len();
        for q in &pts {
            self.scene.bbox.add(*q);
        }
        self.scene.paths.push(PathItem { points: pts, closed, look: p.look.clone(), width, layer: p.layer.clone() });
    }

    fn fill(&mut self, rings: Vec<Vec<V>>, p: &Props) {
        let usable: Vec<Vec<V>> = rings.into_iter().filter(|r| r.len() >= 3).collect();
        if usable.is_empty() {
            return;
        }
        for r in &usable {
            self.budget += r.len();
            for q in r {
                self.scene.bbox.add(*q);
            }
        }
        self.scene.fills.push(Fill { rings: usable, ink: p.ink, layer: p.layer.clone() });
    }

    fn face(&mut self, corners: Vec<V>, p: &Props) {
        let mut kept: Vec<V> = Vec::new();
        for c in corners {
            if kept.last() != Some(&c) {
                kept.push(c);
            }
        }
        if kept.len() > 1 && kept.first() == kept.last() {
            kept.pop();
        }
        if kept.len() < 3 {
            return;
        }
        self.budget += kept.len();
        for c in &kept {
            self.scene.bbox.add(*c);
        }
        self.scene.faces.push(Face { corners: kept, ink: p.ink, layer: p.layer.clone() });
    }

    fn dot(&mut self, point: V, p: &Props) {
        self.budget += 1;
        self.scene.bbox.add(point);
        self.scene.dots.push(Dot { point, ink: p.ink, layer: p.layer.clone() });
    }

    /// Text counts toward the drawing's size with an estimate of its extent.
    fn add_label(&mut self, l: Label) {
        let lines: Vec<&str> = l.text.split('\n').collect();
        let longest = lines.iter().map(|s| s.chars().count()).max().unwrap_or(0) as f64;
        let mut width = longest * 0.6 * l.height * l.width_factor;
        if l.wrap > 0.0 {
            width = width.min(l.wrap);
        }
        if l.fit > 0.0 {
            width = l.fit;
        }
        let line_height = l.height * 5.0 / 3.0 * l.spacing;
        let height = l.height + (lines.len().max(1) - 1) as f64 * line_height;
        let left = match l.horizontal {
            1 => -width / 2.0,
            2 => -width,
            _ => 0.0,
        };
        let bottom = match l.vertical {
            3 => -height,
            2 => -height / 2.0,
            1 => 0.0,
            _ => l.height - height,
        };
        for (dx, dy) in [(left, bottom), (left + width, bottom), (left, bottom + height), (left + width, bottom + height)] {
            self.scene.bbox.add(l.origin.add(l.x_axis.mul(dx)).add(l.y_axis.mul(dy)));
        }
        self.budget += 4;
        self.scene.labels.push(l);
    }

    // ---- entities

    fn circle(&mut self, e: &Entity, m: &M, p: &Props) {
        let r = e.d(40);
        if r <= 0.0 {
            return;
        }
        let place = m.then(&M::ocs(e.normal()));
        let full = e.kind == "CIRCLE";
        let start = if full { 0.0 } else { deg(e.d(50)) };
        let end = if full { 2.0 * PI } else { after(start, deg(e.d(51))) };
        let mut pts = arc(e.point(10), r, start, end);
        if full {
            pts.pop();
        }
        self.stroke(pts.into_iter().map(|q| place.apply(q)).collect(), full, p, 0.0);
    }

    fn ellipse(&mut self, e: &Entity, m: &M, p: &Props) {
        let c = e.point(10);
        let major = e.point(11);
        if major.len() == 0.0 {
            return;
        }
        let minor = e.normal().unit().cross(major).unit().mul(major.len() * e.f(40, 1.0));
        let start = e.f(41, 0.0);
        let end = after(start, e.f(42, 2.0 * PI));
        let full = (end - start - 2.0 * PI).abs() < 1e-9;
        let count = steps(end - start);
        let mut pts = Vec::with_capacity(count + 1);
        for i in 0..=count {
            let t = start + (end - start) * i as f64 / count as f64;
            let (co, si) = (t.cos(), t.sin());
            pts.push(m.apply(v(c.x + major.x * co + minor.x * si, c.y + major.y * co + minor.y * si, c.z + major.z * co + minor.z * si)));
        }
        if full {
            pts.pop();
        }
        self.stroke(pts, full, p, 0.0);
    }

    fn light_polyline(&mut self, e: &Entity, m: &M, p: &Props) {
        let elevation = e.d(38);
        let mut pts: Vec<V> = Vec::new();
        let mut bulges: Vec<f64> = Vec::new();
        let mut widths: Vec<f64> = Vec::new();
        for t in &e.tags {
            match t.code {
                10 => {
                    pts.push(v(t.f(), 0.0, elevation));
                    bulges.push(0.0);
                }
                20 => {
                    if let Some(l) = pts.last_mut() {
                        l.y = t.f();
                    }
                }
                40 | 41 => {
                    if !pts.is_empty() && t.f() > 0.0 {
                        widths.push(t.f());
                    }
                }
                42 => {
                    if let Some(l) = bulges.last_mut() {
                        *l = t.f();
                    }
                }
                _ => {}
            }
        }
        let closed = e.i(70, 0) & 1 != 0;
        let place = m.then(&M::ocs(e.normal()));
        let constant = e.d(43);
        let width = if constant > 0.0 {
            constant
        } else if widths.is_empty() {
            0.0
        } else {
            widths.iter().sum::<f64>() / widths.len() as f64
        };
        let out = bulged(&pts, &bulges, closed).into_iter().map(|q| place.apply(q)).collect();
        self.stroke(out, closed, p, width * place.length_scale());
    }

    fn polyline(&mut self, e: &Entity, m: &M, p: &Props) {
        let flags = e.i(70, 0);
        let vertices: Vec<&Entity> = e.children.iter().filter(|c| c.kind == "VERTEX").collect();
        if flags & 64 != 0 {
            self.polyface(&vertices, m, p);
            return;
        }
        if flags & 16 != 0 {
            self.polygon_mesh(e, &vertices, m, p);
            return;
        }
        let closed = flags & 1 != 0;
        // Spline-fitted polylines also list their frame points, which aren't drawn.
        let used: Vec<&&Entity> = vertices.iter().filter(|x| flags & 4 == 0 || x.i(70, 0) & 16 == 0).collect();
        if flags & 8 != 0 {
            self.stroke(used.iter().map(|x| m.apply(x.point(10))).collect(), closed, p, 0.0);
            return;
        }
        let elevation = e.d(30);
        let pts: Vec<V> = used.iter().map(|x| v(x.d(10), x.d(20), elevation)).collect();
        let bulges: Vec<f64> = used.iter().map(|x| x.d(42)).collect();
        let standard = e.d(40).max(e.d(41));
        let widths: Vec<f64> = used.iter().map(|x| x.f(40, standard).max(x.f(41, standard))).filter(|w| *w > 0.0).collect();
        let width = if widths.is_empty() { 0.0 } else { widths.iter().sum::<f64>() / widths.len() as f64 };
        let place = m.then(&M::ocs(e.normal()));
        let out = bulged(&pts, &bulges, closed).into_iter().map(|q| place.apply(q)).collect();
        self.stroke(out, closed, p, width * place.length_scale());
    }

    fn polyface(&mut self, vertices: &[&Entity], m: &M, p: &Props) {
        let corners: Vec<V> = vertices.iter().filter(|x| x.i(70, 0) & 64 != 0).map(|x| m.apply(x.point(10))).collect();
        for f in vertices.iter().filter(|x| x.i(70, 0) & 64 == 0 && x.i(70, 0) & 128 != 0) {
            let idx: Vec<i64> = [71, 72, 73, 74].iter().map(|c| f.i(*c, 0)).filter(|i| *i != 0).collect();
            if idx.len() < 2 {
                continue;
            }
            let pos: Vec<usize> = idx.iter().map(|i| (i.unsigned_abs() as usize).saturating_sub(1)).collect();
            if pos.iter().all(|q| *q < corners.len()) {
                self.face(pos.iter().map(|q| corners[*q]).collect(), p);
            }
            for k in 0..idx.len() {
                // A negative index hides the edge that starts there.
                let (from, to) = (idx[k], idx[(k + 1) % idx.len()]);
                if from <= 0 {
                    continue;
                }
                let (a, b) = ((from.unsigned_abs() as usize) - 1, (to.unsigned_abs() as usize).saturating_sub(1));
                if a < corners.len() && b < corners.len() {
                    self.stroke(vec![corners[a], corners[b]], false, p, 0.0);
                }
            }
        }
    }

    fn polygon_mesh(&mut self, e: &Entity, vertices: &[&Entity], m: &M, p: &Props) {
        let (rows, cols) = (e.i(71, 0), e.i(72, 0));
        let pts: Vec<V> = vertices.iter().map(|x| m.apply(x.point(10))).collect();
        if rows <= 0 || cols <= 0 || rows > 10_000 || cols > 10_000 || (pts.len() as i64) < rows * cols {
            return;
        }
        let (rows, cols) = (rows as usize, cols as usize);
        let flags = e.i(70, 0);
        for r in 0..rows {
            self.stroke(pts[r * cols..r * cols + cols].to_vec(), flags & 32 != 0, p, 0.0);
        }
        for c in 0..cols {
            self.stroke((0..rows).map(|r| pts[r * cols + c]).collect(), flags & 1 != 0, p, 0.0);
        }
        // The faces between the lines; a closed mesh also joins its last row or column to the first.
        let row_span = if flags & 1 != 0 { rows } else { rows - 1 };
        let col_span = if flags & 32 != 0 { cols } else { cols - 1 };
        for r in 0..row_span {
            let next = (r + 1) % rows;
            for c in 0..col_span {
                let right = (c + 1) % cols;
                self.face(vec![pts[r * cols + c], pts[r * cols + right], pts[next * cols + right], pts[next * cols + c]], p);
            }
        }
    }

    fn spline(&mut self, e: &Entity, m: &M, p: &Props) {
        let mut control: Vec<V> = Vec::new();
        let mut fit: Vec<V> = Vec::new();
        for t in &e.tags {
            match t.code {
                10 => control.push(v(t.f(), 0.0, 0.0)),
                20 => {
                    if let Some(l) = control.last_mut() {
                        l.y = t.f()
                    }
                }
                30 => {
                    if let Some(l) = control.last_mut() {
                        l.z = t.f()
                    }
                }
                11 => fit.push(v(t.f(), 0.0, 0.0)),
                21 => {
                    if let Some(l) = fit.last_mut() {
                        l.y = t.f()
                    }
                }
                31 => {
                    if let Some(l) = fit.last_mut() {
                        l.z = t.f()
                    }
                }
                _ => {}
            }
        }
        let knots: Vec<f64> = e.tags.iter().filter(|t| t.code == 40).map(|t| t.f()).collect();
        let weights: Vec<f64> = e.tags.iter().filter(|t| t.code == 41).map(|t| t.f()).collect();
        let pts = if control.len() >= 2 {
            nurbs(&control, e.i(71, 3), &knots, &weights)
        } else if fit.len() >= 2 {
            through(&fit, e.i(70, 0) & 1 != 0)
        } else {
            return;
        };
        self.stroke(pts.into_iter().map(|q| m.apply(q)).collect(), false, p, 0.0);
    }

    fn text(&mut self, e: &Entity, m: &M, p: &Props) {
        if e.kind == "ATTRIB" && e.i(70, 0) & 1 != 0 {
            return;
        }
        let content = plain(&e.s(1, ""));
        if content.trim().is_empty() {
            return;
        }
        let place = m.then(&M::ocs(e.normal()));
        let horizontal = e.i(72, 0);
        // Attributes keep their vertical alignment in code 74; 73 is their field length.
        let vertical = if e.kind == "ATTRIB" { e.i(74, 0) } else { e.i(73, 0) };
        let first = e.point(10);
        let second = if e.has(11) { e.point(11) } else { first };
        let fitted = horizontal == 3 || horizontal == 5;
        let mut angle = deg(e.d(50));
        let mut fit = 0.0;
        if fitted {
            let length = (second.x - first.x).hypot(second.y - first.y);
            if length > 0.0 {
                angle = (second.y - first.y).atan2(second.x - first.x);
                fit = length;
            }
        }
        let anchor = if (horizontal == 0 && vertical == 0) || fitted { first } else { second };
        let mut x_axis = v(angle.cos(), angle.sin(), 0.0);
        let mut y_axis = v(-angle.sin(), angle.cos(), 0.0);
        let generation = e.i(71, 0);
        if generation & 2 != 0 {
            x_axis = x_axis.mul(-1.0);
        }
        if generation & 4 != 0 {
            y_axis = y_axis.mul(-1.0);
        }
        let style = e.s(7, "STANDARD").to_uppercase();
        let factor = e.f(41, *self.doc.width_factors.get(&style).unwrap_or(&1.0));
        self.add_label(Label {
            text: content,
            origin: place.apply(anchor),
            x_axis: place.vector(x_axis),
            y_axis: place.vector(y_axis),
            height: e.f(40, 1.0),
            width_factor: if factor > 0.0 { factor } else { 1.0 },
            horizontal: if horizontal == 4 {
                1
            } else if fitted {
                0
            } else {
                horizontal.clamp(0, 2)
            },
            vertical: if horizontal == 4 { 2 } else { vertical.clamp(0, 3) },
            wrap: 0.0,
            spacing: 1.0,
            fit,
            stretch: horizontal == 3,
            ink: p.ink,
            layer: p.layer.clone(),
        });
    }

    fn mtext(&mut self, e: &Entity, m: &M, p: &Props) {
        let raw: String = e.tags.iter().filter(|t| t.code == 3).map(|t| t.s()).collect::<String>() + &e.s(1, "");
        let content = plain(&plain_mtext(&raw));
        if content.trim().is_empty() {
            return;
        }
        let normal = e.normal().unit();
        let mut x_axis = v(e.d(11), e.d(21), e.d(31));
        if x_axis.len() == 0.0 {
            // Without a direction, code 50 is the rotation in radians.
            let a = e.d(50);
            x_axis = M::ocs(normal).vector(v(a.cos(), a.sin(), 0.0));
        }
        x_axis = x_axis.unit();
        let y_axis = normal.cross(x_axis).unit();
        let attachment = e.i(71, 1).clamp(1, 9);
        let verticals = [3, 2, 1];
        let spacing = e.f(44, 1.0);
        self.add_label(Label {
            text: content,
            origin: m.apply(e.point(10)),
            x_axis: m.vector(x_axis),
            y_axis: m.vector(y_axis),
            height: e.f(40, 1.0),
            width_factor: 1.0,
            horizontal: (attachment - 1) % 3,
            vertical: verticals[((attachment - 1) / 3) as usize],
            wrap: e.d(41).max(0.0),
            spacing: if spacing > 0.0 { spacing } else { 1.0 },
            fit: 0.0,
            stretch: false,
            ink: p.ink,
            layer: p.layer.clone(),
        });
    }

    fn solid(&mut self, e: &Entity, m: &M, p: &Props) {
        let place = m.then(&M::ocs(e.normal()));
        let third = e.point(12);
        let fourth = if e.has(13) { e.point(13) } else { third };
        // A solid's corners run 1, 2, 4, 3.
        let mut corners = vec![e.point(10), e.point(11), fourth, third];
        if fourth == third {
            corners.remove(2);
        }
        self.fill(vec![corners.into_iter().map(|q| place.apply(q)).collect()], p);
    }

    fn face_entity(&mut self, e: &Entity, m: &M, p: &Props) {
        let third = e.point(12);
        let fourth = if e.has(13) { e.point(13) } else { third };
        let corners: Vec<V> = [e.point(10), e.point(11), third, fourth].iter().map(|q| m.apply(*q)).collect();
        self.face(corners.clone(), p);
        let hidden = e.i(70, 0);
        for k in 0..4 {
            if hidden & (1 << k) == 0 {
                let (a, b) = (corners[k], corners[(k + 1) % 4]);
                if a != b {
                    self.stroke(vec![a, b], false, p, 0.0);
                }
            }
        }
    }

    fn mesh(&mut self, e: &Entity, m: &M, p: &Props) {
        let tags = &e.tags;
        let Some(start) = tags.iter().position(|t| t.code == 92) else { return };
        let count = tags[start].i().max(0) as usize;
        let mut vertices: Vec<V> = Vec::new();
        let mut i = start + 1;
        while vertices.len() < count && i + 2 < tags.len() && tags[i].code == 10 {
            vertices.push(m.apply(v(tags[i].f(), tags[i + 1].f(), tags[i + 2].f())));
            i += 3;
        }
        if i >= tags.len() {
            return;
        }
        let Some(list_start) = tags[i..].iter().position(|t| t.code == 93).map(|k| k + i) else { return };
        let size = tags[list_start].i().max(0) as usize;
        let values: Vec<i64> = tags[list_start + 1..].iter().take(size).filter(|t| t.code == 90).map(|t| t.i()).collect();
        let mut k = 0;
        while k < values.len() {
            let sides = values[k];
            if sides <= 0 || k + sides as usize >= values.len() {
                break;
            }
            let sides = sides as usize;
            let ok = |x: i64| x >= 0 && (x as usize) < vertices.len();
            for j in 0..sides {
                let (a, b) = (values[k + 1 + j], values[k + 1 + (j + 1) % sides]);
                if ok(a) && ok(b) {
                    self.stroke(vec![vertices[a as usize], vertices[b as usize]], false, p, 0.0);
                }
            }
            let corners: Vec<i64> = (0..sides).map(|j| values[k + 1 + j]).collect();
            if corners.iter().all(|c| ok(*c)) {
                self.face(corners.iter().map(|c| vertices[*c as usize]).collect(), p);
            }
            k += sides + 1;
        }
    }

    fn hatch(&mut self, e: &Entity, m: &M, p: &Props) {
        let Some(start) = e.tags.iter().position(|t| t.code == 91) else { return };
        let elevation = e.d(30);
        let place = m.then(&M::ocs(e.normal()));
        let mut c = Cursor { tags: &e.tags, index: start };
        let count = c.i(91).unwrap_or(0);
        let mut rings: Vec<Vec<V>> = Vec::new();
        for _ in 0..count.clamp(0, 10_000) {
            let Some(flags) = c.i(92) else { break };
            let mut ring: Vec<V> = Vec::new();
            if flags & 2 != 0 {
                let bulging = c.i(72).unwrap_or(0) != 0;
                let _ = c.i(73);
                let n = c.i(93).unwrap_or(0);
                let mut pts = Vec::new();
                let mut bulges = Vec::new();
                for _ in 0..n.max(0) {
                    let (Some(x), Some(y)) = (c.f(10), c.f(20)) else { break };
                    pts.push(v(x, y, elevation));
                    bulges.push(if bulging { c.f(42).unwrap_or(0.0) } else { 0.0 });
                }
                ring = bulged(&pts, &bulges, true);
            } else {
                let n = c.i(93).unwrap_or(0);
                for _ in 0..n.max(0) {
                    let Some(kind) = c.i(72) else { break };
                    for q in edge(kind, &mut c, elevation) {
                        if ring.last() != Some(&q) {
                            ring.push(q);
                        }
                    }
                }
            }
            // The objects the boundary was made from.
            while matches!(c.code(), Some(97) | Some(330)) {
                c.index += 1;
            }
            if ring.len() >= 2 {
                rings.push(ring.into_iter().map(|q| place.apply(q)).collect());
            }
        }
        // Solid and gradient hatches are filled; patterned ones show their outlines.
        if e.i(70, 0) & 1 != 0 || e.i(450, 0) != 0 {
            self.fill(rings, p);
        } else {
            for r in rings {
                self.stroke(r, true, p, 0.0);
            }
        }
    }

    fn image(&mut self, e: &Entity, m: &M, p: &Props) {
        let (cols, rows) = (e.d(13), e.d(23));
        if cols <= 0.0 || rows <= 0.0 {
            return;
        }
        let (u, w) = (e.point(11), e.point(12));
        let base = e.point(10);
        // The insertion point is the middle of the first pixel.
        let corner = v(base.x - (u.x + w.x) / 2.0, base.y - (u.y + w.y) / 2.0, base.z - (u.z + w.z) / 2.0);
        let path = self.doc.pictures.get(&e.s(340, "").to_uppercase()).cloned().unwrap_or_default();
        let file = path.rsplit(['/', '\\']).next().unwrap_or("").to_string();
        let pic = Picture { file, corner: m.apply(corner), u: m.vector(u.mul(cols)), v: m.vector(w.mul(rows)), layer: p.layer.clone(), ink: p.ink };
        let across = pic.corner.add(pic.u);
        let up = pic.corner.add(pic.v);
        for q in [pic.corner, across, up, across.add(pic.v)] {
            self.scene.bbox.add(q);
        }
        self.scene.pictures.push(pic);
    }

    fn viewport_frame(&mut self, e: &Entity, p: &Props) {
        let Some(vp) = viewport(e, self.doc) else { return };
        let (c, w, h) = (vp.center, vp.width / 2.0, vp.height / 2.0);
        self.stroke(vec![v(c.x - w, c.y - h, 0.0), v(c.x + w, c.y - h, 0.0), v(c.x + w, c.y + h, 0.0), v(c.x - w, c.y + h, 0.0)], true, p, 0.0);
    }

    /// Leaders and multilines: a run of points at one group code.
    fn sequence(&mut self, e: &Entity, m: &M, p: &Props, code: i32, closed: bool) {
        let mut pts: Vec<V> = Vec::new();
        for t in &e.tags {
            if t.code == code {
                pts.push(v(t.f(), 0.0, 0.0));
            } else if t.code == code + 10 {
                if let Some(l) = pts.last_mut() {
                    l.y = t.f();
                }
            } else if t.code == code + 20 {
                if let Some(l) = pts.last_mut() {
                    l.z = t.f();
                }
            }
        }
        self.stroke(pts.into_iter().map(|q| m.apply(q)).collect(), closed, p, 0.0);
    }

    fn insert(&mut self, e: &Entity, m: &M, p: &Props) {
        if p.frozen {
            return;
        }
        let inner = p.inherited();
        // Attributes are placed in the drawing's own coordinates, not the block's.
        if p.visible {
            for child in e.children.iter().filter(|c| c.kind == "ATTRIB") {
                self.add(child, m, &inner);
            }
        }
        let name = e.s(2, "").to_uppercase();
        if !self.doc.blocks.contains_key(&name) || self.chain.contains(&name) || self.chain.len() >= 16 {
            return;
        }
        let doc = self.doc;
        let block = &doc.blocks[&name];
        let oriented = m.then(&M::ocs(e.normal()));
        let moved = oriented.then(&M::translation(e.point(10)));
        let place = moved.then(&M::rotation(deg(e.d(50))));
        let sized = M::scaling(e.f(41, 1.0), e.f(42, 1.0), e.f(43, 1.0));
        let based = sized.then(&M::translation(block.base.mul(-1.0)));
        let cols = e.i(70, 1).clamp(1, 100);
        let rows = e.i(71, 1).clamp(1, 100);
        let (across, down) = (e.d(44), e.d(45));
        self.chain.push(name);
        for r in 0..rows {
            for c in 0..cols {
                let shifted = place.then(&M::translation(v(c as f64 * across, r as f64 * down, 0.0)));
                self.add_all(&block.entities, &shifted.then(&based), &inner);
            }
        }
        self.chain.pop();
    }

    /// A table's graphics are a block placed at the table's insertion point.
    fn table(&mut self, e: &Entity, m: &M, p: &Props) {
        if p.frozen {
            return;
        }
        let name = e.s(2, "").to_uppercase();
        if !self.doc.blocks.contains_key(&name) || self.chain.contains(&name) || self.chain.len() >= 16 {
            return;
        }
        let doc = self.doc;
        let block = &doc.blocks[&name];
        let moved = m.then(&M::translation(e.point(10)));
        self.chain.push(name);
        self.add_all(&block.entities, &moved.then(&M::translation(block.base.mul(-1.0))), &p.inherited());
        self.chain.pop();
    }

    /// A dimension's lines, arrows and text are a block in the drawing's own coordinates.
    fn dimension(&mut self, e: &Entity, m: &M, p: &Props) {
        if p.frozen {
            return;
        }
        let name = e.s(2, "").to_uppercase();
        if !self.doc.blocks.contains_key(&name) || self.chain.contains(&name) || self.chain.len() >= 16 {
            return;
        }
        let doc = self.doc;
        let block = &doc.blocks[&name];
        let matrix = if e.has(12) { m.then(&M::translation(e.point(12))) } else { *m };
        self.chain.push(name);
        self.add_all(&block.entities, &matrix, &p.inherited());
        self.chain.pop();
    }
}

fn viewport(e: &Entity, doc: &Document) -> Option<Viewport> {
    // Viewport 1 is the sheet itself; status 0 is switched off.
    if e.kind != "VIEWPORT" || e.i(69, 0) == 1 || e.i(68, 1) == 0 {
        return None;
    }
    let (width, height, view_height) = (e.d(40), e.d(41), e.d(45));
    if width <= 0.0 || height <= 0.0 || view_height <= 0.0 {
        return None;
    }
    let hidden = e.tags.iter().filter(|t| t.code == 331).filter_map(|t| doc.layer_names.get(&t.s().to_uppercase()).cloned()).collect();
    Some(Viewport {
        center: e.point(10),
        width,
        height,
        view_center: v(e.d(12), e.d(22), 0.0),
        view_height,
        target: e.point(17),
        twist: deg(e.d(51)),
        hidden,
    })
}

/// A line weight in hundredths of a millimetre as on-screen points; up to 0.25 mm is a thin line.
fn points(weight: i64) -> f64 {
    if weight <= 25 {
        return 0.0;
    }
    weight as f64 / 100.0 / 0.25 * 0.75
}

/// A line type's pattern as dash and gap lengths, starting with a dash. A 0 is a dot.
pub fn dashes(pattern: &[f64], scale: f64) -> Vec<f64> {
    if scale <= 0.0 || pattern.len() < 2 || !pattern.iter().any(|x| *x < 0.0) {
        return Vec::new();
    }
    let total: f64 = pattern.iter().map(|x| x.abs()).sum();
    if total <= 0.0 {
        return Vec::new();
    }
    let mut parts: Vec<(bool, f64)> = Vec::new();
    for &value in pattern {
        let on = value >= 0.0;
        let length = if on { value.max(total * 0.001) } else { -value };
        match parts.last_mut() {
            Some(last) if last.0 == on => last.1 += length,
            _ => parts.push((on, length)),
        }
    }
    // The pattern repeats, so a part at the end joins one of the same kind at the start.
    if parts.len() > 1 && parts[0].0 == parts[parts.len() - 1].0 {
        let last = parts.pop().unwrap();
        parts[0].1 += last.1;
    }
    if parts.first().map(|f| !f.0) == Some(true) {
        let first = parts.remove(0);
        parts.push(first);
    }
    if parts.len() < 2 {
        return Vec::new();
    }
    parts.iter().map(|p| p.1 * scale).collect()
}

// ---------------------------------------------------------------- curves

/// Segments for a sweep: one every 2.5 degrees.
fn steps(sweep: f64) -> usize {
    let count = sweep.abs() / deg(2.5);
    if !count.is_finite() {
        return 2;
    }
    (count.min(720.0).ceil() as usize).max(2)
}

fn arc(c: V, r: f64, start: f64, end: f64) -> Vec<V> {
    let n = steps(end - start);
    (0..=n)
        .map(|i| {
            let a = start + (end - start) * i as f64 / n as f64;
            v(c.x + r * a.cos(), c.y + r * a.sin(), c.z)
        })
        .collect()
}

/// A polyline with bulges: each bulge turns the segment after its vertex into an arc.
fn bulged(pts: &[V], bulges: &[f64], closed: bool) -> Vec<V> {
    if pts.len() < 2 {
        return pts.to_vec();
    }
    let mut out = vec![pts[0]];
    let segments = if closed { pts.len() } else { pts.len() - 1 };
    for i in 0..segments {
        let (a, b) = (pts[i], pts[(i + 1) % pts.len()]);
        let bulge = bulges.get(i).copied().unwrap_or(0.0);
        if bulge.abs() > 1e-9 {
            out.extend(bulge_arc(a, b, bulge).into_iter().skip(1));
        } else {
            out.push(b);
        }
    }
    if closed && out.len() > 2 {
        out.pop();
    }
    out
}

fn bulge_arc(a: V, b: V, bulge: f64) -> Vec<V> {
    let (dx, dy) = (b.x - a.x, b.y - a.y);
    let chord = (dx * dx + dy * dy).sqrt();
    if chord <= 0.0 {
        return vec![a, b];
    }
    let offset = chord / 2.0 * (1.0 - bulge * bulge) / (2.0 * bulge);
    let c = v((a.x + b.x) / 2.0 - dy / chord * offset, (a.y + b.y) / 2.0 + dx / chord * offset, a.z);
    let r = (a.x - c.x).hypot(a.y - c.y);
    let start = (a.y - c.y).atan2(a.x - c.x);
    let mut pts = arc(c, r, start, start + 4.0 * bulge.atan());
    if let Some(last) = pts.last_mut() {
        *last = b;
    }
    pts
}

/// Hatch boundary edges: 1 line, 2 arc, 3 elliptic arc, 4 spline.
fn edge(kind: i64, c: &mut Cursor, z: f64) -> Vec<V> {
    match kind {
        1 => {
            let (x1, y1) = (c.f(10).unwrap_or(0.0), c.f(20).unwrap_or(0.0));
            let (x2, y2) = (c.f(11).unwrap_or(0.0), c.f(21).unwrap_or(0.0));
            vec![v(x1, y1, z), v(x2, y2, z)]
        }
        2 => {
            let (x, y, r) = (c.f(10).unwrap_or(0.0), c.f(20).unwrap_or(0.0), c.f(40).unwrap_or(0.0));
            let start = deg(c.f(50).unwrap_or(0.0));
            let end = deg(c.f(51).unwrap_or(360.0));
            let ccw = c.i(73).unwrap_or(1) != 0;
            if r <= 0.0 {
                return Vec::new();
            }
            let (from, to) = sweep(start, end, ccw);
            arc(v(x, y, z), r, from, to)
        }
        3 => {
            let (x, y) = (c.f(10).unwrap_or(0.0), c.f(20).unwrap_or(0.0));
            let (mx, my) = (c.f(11).unwrap_or(0.0), c.f(21).unwrap_or(0.0));
            let ratio = c.f(40).unwrap_or(1.0);
            let start = deg(c.f(50).unwrap_or(0.0));
            let end = deg(c.f(51).unwrap_or(360.0));
            let ccw = c.i(73).unwrap_or(1) != 0;
            // Hatch ellipses store angles; the curve needs its parameters.
            let param = |a: f64| if ratio > 0.0 { (a.sin() / ratio).atan2(a.cos()) } else { a };
            let (from, to) = sweep(param(start), param(end), ccw);
            let n = steps(to - from);
            (0..=n)
                .map(|i| {
                    let t = from + (to - from) * i as f64 / n as f64;
                    let (ct, st) = (t.cos(), t.sin());
                    v(x + mx * ct - my * ratio * st, y + my * ct + mx * ratio * st, z)
                })
                .collect()
        }
        4 => {
            let degree = c.i(94).unwrap_or(3);
            let rational = c.i(73).unwrap_or(0) != 0;
            let _ = c.i(74);
            let (knot_count, control_count) = (c.i(95).unwrap_or(0), c.i(96).unwrap_or(0));
            let mut knots = Vec::new();
            let mut control = Vec::new();
            let mut weights = Vec::new();
            for _ in 0..knot_count.max(0) {
                let Some(k) = c.f(40) else { break };
                knots.push(k);
            }
            for _ in 0..control_count.max(0) {
                let (Some(x), Some(y)) = (c.f(10), c.f(20)) else { break };
                control.push(v(x, y, z));
                if rational {
                    weights.push(c.f(42).unwrap_or(1.0));
                }
            }
            // Newer files add fit points after a count; a 97 followed by anything else belongs to the boundary.
            let mut fit = Vec::new();
            if c.code() == Some(97) {
                let next = c.tags.get(c.index + 1).map(|t| t.code).unwrap_or(-1);
                if [11, 12, 13, 72].contains(&next) {
                    let n = c.i(97).unwrap_or(0);
                    for _ in 0..n.max(0) {
                        let (Some(x), Some(y)) = (c.f(11), c.f(21)) else { break };
                        fit.push(v(x, y, z));
                    }
                }
            }
            for code in [12, 22, 13, 23] {
                let _ = c.f(code);
            }
            if control.len() >= 2 {
                nurbs(&control, degree, &knots, &weights)
            } else if fit.len() >= 2 {
                through(&fit, false)
            } else {
                Vec::new()
            }
        }
        _ => Vec::new(),
    }
}

/// A counter-clockwise sweep from start to end; a clockwise hatch edge stores its angles mirrored.
fn sweep(start: f64, end: f64, ccw: bool) -> (f64, f64) {
    if ccw {
        return (start, after(start, end));
    }
    let from = -start;
    (from, 2.0 * from - after(from, 2.0 * from + end))
}

/// The end angle of a counter-clockwise sweep from start: more than start, by at most a full turn.
fn after(start: f64, end: f64) -> f64 {
    if !start.is_finite() || !end.is_finite() {
        return if start.is_finite() { start + 2.0 * PI } else { 2.0 * PI };
    }
    let mut delta = (end - start) % (2.0 * PI);
    if delta <= 0.0 {
        delta += 2.0 * PI;
    }
    start + delta
}

/// A NURBS curve sampled along its knots (de Boor's algorithm).
fn nurbs(pts: &[V], requested: i64, given_knots: &[f64], given_weights: &[f64]) -> Vec<V> {
    let n = pts.len();
    let p = (requested.max(1) as usize).min(n - 1);
    if p < 1 {
        return pts.to_vec();
    }
    let mut knots = given_knots.to_vec();
    let ordered = knots.len() == n + p + 1 && knots.windows(2).all(|w| w[1] >= w[0]);
    if !ordered {
        // A clamped, evenly spaced knot vector when the file's is missing or broken.
        knots = vec![0.0; p + 1];
        let inner = n as i64 - p as i64 - 1;
        for i in 1..=inner.max(0) {
            knots.push(i as f64 / (inner + 1) as f64);
        }
        knots.extend(std::iter::repeat_n(1.0, p + 1));
    }
    let weights: Vec<f64> = if given_weights.len() == n && given_weights.iter().all(|w| *w > 0.0) { given_weights.to_vec() } else { vec![1.0; n] };
    let (start, end) = (knots[p], knots[n]);
    if end <= start {
        return pts.to_vec();
    }
    let samples = (n * 10).clamp(16, 4000);
    (0..=samples).map(|s| de_boor(start + (end - start) * s as f64 / samples as f64, p, &knots, pts, &weights)).collect()
}

fn de_boor(t: f64, p: usize, knots: &[f64], pts: &[V], weights: &[f64]) -> V {
    let n = pts.len();
    let k = if t >= knots[n] {
        let mut k = n - 1;
        while k > p && knots[k] >= knots[n] {
            k -= 1;
        }
        k
    } else {
        let (mut low, mut high) = (p, n);
        while high - low > 1 {
            let mid = (low + high) / 2;
            if knots[mid] <= t {
                low = mid;
            } else {
                high = mid;
            }
        }
        low
    };
    let mut x = vec![0.0; p + 1];
    let mut y = vec![0.0; p + 1];
    let mut z = vec![0.0; p + 1];
    let mut w = vec![0.0; p + 1];
    for j in 0..=p {
        let i = j + k - p;
        let wt = weights[i];
        x[j] = pts[i].x * wt;
        y[j] = pts[i].y * wt;
        z[j] = pts[i].z * wt;
        w[j] = wt;
    }
    for r in 1..=p {
        for j in (r..=p).rev() {
            let (low, high) = (knots[j + k - p], knots[j + 1 + k - r]);
            let alpha = if high > low { (t - low) / (high - low) } else { 0.0 };
            x[j] = x[j - 1] * (1.0 - alpha) + x[j] * alpha;
            y[j] = y[j - 1] * (1.0 - alpha) + y[j] * alpha;
            z[j] = z[j - 1] * (1.0 - alpha) + z[j] * alpha;
            w[j] = w[j - 1] * (1.0 - alpha) + w[j] * alpha;
        }
    }
    let wt = if w[p] != 0.0 { w[p] } else { 1.0 };
    v(x[p] / wt, y[p] / wt, z[p] / wt)
}

/// A smooth curve through fit points (Catmull-Rom).
fn through(fit: &[V], closed: bool) -> Vec<V> {
    let count = fit.len();
    if count <= 2 {
        return fit.to_vec();
    }
    let mut out = vec![fit[0]];
    let segments = if closed { count } else { count - 1 };
    for i in 0..segments {
        let p0 = fit[if closed { (i + count - 1) % count } else { i.saturating_sub(1) }];
        let p1 = fit[i % count];
        let p2 = fit[(i + 1) % count];
        let p3 = fit[if closed { (i + 2) % count } else { (i + 2).min(count - 1) }];
        for s in 1..=8 {
            let t = s as f64 / 8.0;
            out.push(v(catmull(p0.x, p1.x, p2.x, p3.x, t), catmull(p0.y, p1.y, p2.y, p3.y, t), catmull(p0.z, p1.z, p2.z, p3.z, t)));
        }
    }
    out
}

fn catmull(a: f64, b: f64, c: f64, d: f64, t: f64) -> f64 {
    let (t2, t3) = (t * t, t * t * t);
    0.5 * (2.0 * b + (c - a) * t + (2.0 * a - 5.0 * b + 4.0 * c - d) * t2 + (3.0 * b - a - 3.0 * c + d) * t3)
}

// ---------------------------------------------------------------- text

/// %%c Ø, %%d °, %%p ±, %%% %, %%nnn a character code; underline and overline switches are dropped.
pub fn plain(raw: &str) -> String {
    let chars: Vec<char> = unicode(raw).chars().collect();
    let mut out = String::new();
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '%' && i + 2 < chars.len() && chars[i + 1] == '%' {
            match chars[i + 2].to_ascii_lowercase() {
                'c' => {
                    out.push('Ø');
                    i += 3;
                    continue;
                }
                'd' => {
                    out.push('°');
                    i += 3;
                    continue;
                }
                'p' => {
                    out.push('±');
                    i += 3;
                    continue;
                }
                '%' => {
                    out.push('%');
                    i += 3;
                    continue;
                }
                'u' | 'o' | 'k' => {
                    i += 3;
                    continue;
                }
                _ => {
                    let mut digits = String::new();
                    let mut j = i + 2;
                    while j < chars.len() && digits.len() < 3 && chars[j].is_ascii_digit() {
                        digits.push(chars[j]);
                        j += 1;
                    }
                    if let Some(ch) = digits.parse::<u32>().ok().and_then(char::from_u32) {
                        out.push(ch);
                        i = j;
                        continue;
                    }
                }
            }
        }
        out.push(chars[i]);
        i += 1;
    }
    out
}

/// \U+00B0 style escapes from older files.
fn unicode(raw: &str) -> String {
    if !raw.contains("\\U+") && !raw.contains("\\u+") {
        return raw.to_string();
    }
    let chars: Vec<char> = raw.chars().collect();
    let mut out = String::new();
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '\\' && i + 6 < chars.len() && (chars[i + 1] == 'U' || chars[i + 1] == 'u') && chars[i + 2] == '+' {
            let hex: String = chars[i + 3..=i + 6].iter().collect();
            if let Some(ch) = u32::from_str_radix(&hex, 16).ok().and_then(char::from_u32) {
                out.push(ch);
                i += 7;
                continue;
            }
        }
        out.push(chars[i]);
        i += 1;
    }
    out
}

/// Multi-line text: \P is a new line, \S stacks a fraction, and font, size, color and other codes are removed.
pub fn plain_mtext(raw: &str) -> String {
    let chars: Vec<char> = unicode(raw).chars().collect();
    let mut out = String::new();
    let mut i = 0;
    while i < chars.len() {
        let c = chars[i];
        if c == '{' || c == '}' {
            i += 1;
            continue;
        }
        if c != '\\' || i + 1 >= chars.len() {
            out.push(c);
            i += 1;
            continue;
        }
        let code = chars[i + 1];
        match code {
            'P' | 'X' => {
                out.push('\n');
                i += 2;
            }
            '~' => {
                out.push(' ');
                i += 2;
            }
            '\\' | '{' | '}' => {
                out.push(code);
                i += 2;
            }
            'L' | 'l' | 'O' | 'o' | 'K' | 'k' | 'N' => i += 2,
            'S' => {
                let mut j = i + 2;
                let mut stack = String::new();
                while j < chars.len() && chars[j] != ';' {
                    stack.push(if chars[j] == '^' || chars[j] == '#' { '/' } else { chars[j] });
                    j += 1;
                }
                let stack = stack.strip_prefix('/').unwrap_or(&stack).to_string();
                let stack = stack.strip_suffix('/').unwrap_or(&stack).to_string();
                out.push_str(&stack);
                i = j + 1;
            }
            'f' | 'F' | 'H' | 'W' | 'Q' | 'T' | 'A' | 'C' | 'c' | 'p' => {
                let mut j = i + 2;
                while j < chars.len() && chars[j] != ';' {
                    j += 1;
                }
                i = j + 1;
            }
            _ => {
                out.push(code);
                i += 2;
            }
        }
    }
    out.replace("^I", "    ").replace("^J", "\n")
}

// ---------------------------------------------------------------- the drawing

impl Drawing {
    pub fn new(doc: &Document) -> Drawing {
        let mut b = Builder::new(doc);
        let model = b.build(&doc.model);
        let size_text = if model.is_empty() { None } else { size_of(&model.bbox, doc.units) };
        let mut sheets = vec![Sheet { name: "Model".into(), is_model: true, bbox: model.bbox, scene: model, viewports: Vec::new(), paper: None }];
        for layout in &doc.layouts {
            let scene = b.build(&layout.entities);
            let viewports: Vec<Viewport> = layout.entities.iter().filter_map(|e| viewport(e, doc)).collect();
            let mut bx = scene.bbox;
            let mut paper = None;
            if let (Some(low), Some(high)) = (layout.low, layout.high) {
                let mut sheet = BBox::default();
                sheet.add(low);
                sheet.add(high);
                paper = Some(sheet);
                bx.add_box(&sheet);
            }
            for vp in &viewports {
                bx.add(v(vp.center.x - vp.width / 2.0, vp.center.y - vp.height / 2.0, 0.0));
                bx.add(v(vp.center.x + vp.width / 2.0, vp.center.y + vp.height / 2.0, 0.0));
            }
            if bx.is_empty() {
                continue;
            }
            sheets.push(Sheet { name: layout.name.clone(), is_model: false, scene, viewports, paper, bbox: bx });
        }
        // A drawing with nothing in its main part opens on its first layout.
        let mut model_scene = None;
        if sheets[0].scene.is_empty() && sheets.len() > 1 {
            let first = sheets.remove(0);
            model_scene = Some(first.scene);
        }
        Drawing { sheets, model: model_scene, units: doc.units, size_text }
    }

    /// The main drawing's scene, which layout windows show.
    pub fn model_scene(&self) -> &Scene {
        match &self.model {
            Some(s) => s,
            None => &self.sheets[0].scene,
        }
    }
}

fn size_of(b: &BBox, units: i64) -> Option<String> {
    if b.is_empty() {
        return None;
    }
    Some(format!("{} × {} {}", number_text(b.width()), number_text(b.height()), unit_symbol(units)))
}

pub fn read_bytes(data: &[u8]) -> Result<Drawing, String> {
    let t = tags(data)?;
    if !t.iter().any(|x| x.code == 0) {
        return Err("This file isn't a DXF drawing.".into());
    }
    let doc = Document::new(&t);
    let drawing = Drawing::new(&doc);
    if drawing.sheets.iter().all(|s| s.scene.is_empty() && s.viewports.is_empty()) {
        if doc.has_solids() {
            return Err("This drawing only has 3D solids, which can't be shown.".into());
        }
        return Err("This drawing is empty.".into());
    }
    Ok(drawing)
}

pub fn read(path: &Path) -> Result<Drawing, String> {
    let size = std::fs::metadata(path).map(|m| m.len()).map_err(|_| "That file isn't there any more.".to_string())?;
    if size > MAX_BYTES {
        return Err("This DXF file is too big to show (over 150 MB).".into());
    }
    let data = std::fs::read(path).map_err(|_| "This DXF file can't be read.".to_string())?;
    read_bytes(&data)
}

// ---------------------------------------------------------------- JSON for the window

/// A number for the window: finite, without more digits than a drawing needs.
fn num(out: &mut String, x: f64) {
    let x = if x.is_finite() { x } else { 0.0 };
    let r = (x * 1e6).round() / 1e6;
    if r == 0.0 {
        out.push('0');
    } else if r.abs() >= 1e15 {
        let _ = write!(out, "{}", r.round());
    } else {
        let _ = write!(out, "{r}");
    }
}

fn str_json(out: &mut String, s: &str) {
    out.push_str(&serde_json::to_string(s).unwrap_or_else(|_| "\"\"".into()));
}

struct Writer {
    out: String,
    layers: Vec<String>,
    layer_index: HashMap<String, usize>,
    looks: Vec<(Look, f64)>,
}

impl Writer {
    fn layer(&mut self, name: &str) -> usize {
        if let Some(i) = self.layer_index.get(name) {
            return *i;
        }
        self.layers.push(name.to_string());
        self.layer_index.insert(name.to_string(), self.layers.len() - 1);
        self.layers.len() - 1
    }
    fn look(&mut self, look: &Look, width: f64) -> usize {
        if let Some(i) = self.looks.iter().position(|(l, w)| l == look && *w == width) {
            return i;
        }
        self.looks.push((look.clone(), width));
        self.looks.len() - 1
    }
    fn pts(&mut self, pts: &[V]) {
        self.out.push('[');
        for (k, q) in pts.iter().enumerate() {
            if k > 0 {
                self.out.push(',');
            }
            num(&mut self.out, q.x);
            self.out.push(',');
            num(&mut self.out, q.y);
        }
        self.out.push(']');
    }
    fn p2(&mut self, q: V) {
        self.out.push('[');
        num(&mut self.out, q.x);
        self.out.push(',');
        num(&mut self.out, q.y);
        self.out.push(']');
    }
    fn bbox(&mut self, b: &BBox) {
        if b.is_empty() {
            self.out.push_str("null");
            return;
        }
        self.out.push('[');
        for (k, x) in [b.min_x, b.min_y, b.max_x, b.max_y].iter().enumerate() {
            if k > 0 {
                self.out.push(',');
            }
            num(&mut self.out, *x);
        }
        self.out.push(']');
    }

    /// A scene: paths [points, closed, look, layer], fills [rings, ink, layer], dots [point, ink, layer],
    /// labels and pictures as objects.
    fn scene(&mut self, s: &Scene) {
        self.out.push_str("{\"paths\":[");
        for (k, p) in s.paths.iter().enumerate() {
            if k > 0 {
                self.out.push(',');
            }
            let look = self.look(&p.look, p.width);
            let layer = self.layer(&p.layer);
            self.out.push('[');
            self.pts(&p.points);
            let _ = write!(self.out, ",{},{},{}]", if p.closed { 1 } else { 0 }, look, layer);
        }
        self.out.push_str("],\"fills\":[");
        for (k, f) in s.fills.iter().enumerate() {
            if k > 0 {
                self.out.push(',');
            }
            let layer = self.layer(&f.layer);
            self.out.push_str("[[");
            for (j, r) in f.rings.iter().enumerate() {
                if j > 0 {
                    self.out.push(',');
                }
                self.pts(r);
            }
            let _ = write!(self.out, "],\"{}\",{}]", f.ink.css(), layer);
        }
        self.out.push_str("],\"dots\":[");
        for (k, d) in s.dots.iter().enumerate() {
            if k > 0 {
                self.out.push(',');
            }
            let layer = self.layer(&d.layer);
            self.out.push('[');
            self.p2(d.point);
            let _ = write!(self.out, ",\"{}\",{}]", d.ink.css(), layer);
        }
        self.out.push_str("],\"labels\":[");
        for (k, l) in s.labels.iter().enumerate() {
            if k > 0 {
                self.out.push(',');
            }
            let layer = self.layer(&l.layer);
            self.out.push_str("{\"t\":");
            str_json(&mut self.out, &l.text);
            self.out.push_str(",\"o\":");
            self.p2(l.origin);
            self.out.push_str(",\"x\":");
            self.p2(l.x_axis);
            self.out.push_str(",\"y\":");
            self.p2(l.y_axis);
            self.out.push_str(",\"h\":");
            num(&mut self.out, l.height);
            self.out.push_str(",\"wf\":");
            num(&mut self.out, l.width_factor);
            let _ = write!(self.out, ",\"ha\":{},\"va\":{},\"wrap\":", l.horizontal, l.vertical);
            num(&mut self.out, l.wrap);
            self.out.push_str(",\"sp\":");
            num(&mut self.out, l.spacing);
            self.out.push_str(",\"fit\":");
            num(&mut self.out, l.fit);
            let _ = write!(self.out, ",\"st\":{},\"i\":\"{}\",\"l\":{}}}", l.stretch, l.ink.css(), layer);
        }
        self.out.push_str("],\"pictures\":[");
        for (k, p) in s.pictures.iter().enumerate() {
            if k > 0 {
                self.out.push(',');
            }
            let layer = self.layer(&p.layer);
            self.out.push_str("{\"f\":");
            str_json(&mut self.out, &p.file);
            self.out.push_str(",\"o\":");
            self.p2(p.corner);
            self.out.push_str(",\"u\":");
            self.p2(p.u);
            self.out.push_str(",\"v\":");
            self.p2(p.v);
            let _ = write!(self.out, ",\"i\":\"{}\",\"l\":{}}}", p.ink.css(), layer);
        }
        self.out.push_str("],\"box\":");
        self.bbox(&s.bbox);
        // Layers in this scene with how many things each has, for the Layers list.
        let mut counts: HashMap<String, (usize, Ink)> = HashMap::new();
        let mut note = |layer: &str, ink: Ink| {
            if !layer.is_empty() {
                counts.entry(layer.to_string()).or_insert((0, ink)).0 += 1;
            }
        };
        s.paths.iter().for_each(|p| note(&p.layer, p.look.ink));
        s.fills.iter().for_each(|p| note(&p.layer, p.ink));
        s.dots.iter().for_each(|p| note(&p.layer, p.ink));
        s.faces.iter().for_each(|p| note(&p.layer, p.ink));
        s.labels.iter().for_each(|p| note(&p.layer, p.ink));
        s.pictures.iter().for_each(|p| note(&p.layer, p.ink));
        let mut list: Vec<(String, (usize, Ink))> = counts.into_iter().collect();
        list.sort_by(|a, b| natural_order(&a.0, &b.0));
        self.out.push_str(",\"layers\":[");
        for (k, (name, (n, ink))) in list.iter().enumerate() {
            if k > 0 {
                self.out.push(',');
            }
            self.out.push('[');
            str_json(&mut self.out, name);
            let _ = write!(self.out, ",{n},\"{}\"]", ink.css());
        }
        self.out.push_str("]}");
    }
}

/// Layer "0" first, then names as a person sorts them (numbers by value, letter case ignored).
fn natural_order(a: &str, b: &str) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    if a == b {
        return Ordering::Equal;
    }
    if a == "0" {
        return Ordering::Less;
    }
    if b == "0" {
        return Ordering::Greater;
    }
    let (mut x, mut y) = (a.chars().peekable(), b.chars().peekable());
    loop {
        match (x.peek().copied(), y.peek().copied()) {
            (None, None) => return a.cmp(b),
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(c), Some(d)) if c.is_ascii_digit() && d.is_ascii_digit() => {
                let mut na = String::new();
                while let Some(c) = x.peek().copied().filter(|c| c.is_ascii_digit()) {
                    na.push(c);
                    x.next();
                }
                let mut nb = String::new();
                while let Some(c) = y.peek().copied().filter(|c| c.is_ascii_digit()) {
                    nb.push(c);
                    y.next();
                }
                let (ta, tb) = (na.trim_start_matches('0'), nb.trim_start_matches('0'));
                let o = ta.len().cmp(&tb.len()).then(ta.cmp(tb));
                if o != Ordering::Equal {
                    return o;
                }
            }
            (Some(c), Some(d)) => {
                let o = c.to_lowercase().cmp(d.to_lowercase());
                if o != Ordering::Equal {
                    return o;
                }
                x.next();
                y.next();
            }
        }
    }
}

/// The window's answer for a drawing.
pub fn to_json(d: &Drawing) -> String {
    let mut w = Writer { out: String::with_capacity(1 << 16), layers: Vec::new(), layer_index: HashMap::new(), looks: Vec::new() };
    w.out.push_str("{\"unit\":");
    str_json(&mut w.out, unit_symbol(d.units));
    w.out.push_str(",\"size\":");
    match &d.size_text {
        Some(s) => str_json(&mut w.out, s),
        None => w.out.push_str("null"),
    }
    let scene = d.model_scene();
    let has_faces = scene.faces.iter().any(|f| f.corners.len() >= 3) || scene.paths.iter().any(|p| p.points.iter().any(|q| q.z.abs() > 1e-9));
    let _ = write!(w.out, ",\"has3d\":{has_faces},\"m3\":");
    if has_faces {
        m3(&mut w.out, scene);
    } else {
        w.out.push_str("null");
    }
    w.out.push_str(",\"model\":");
    // Layout windows show the main drawing; it is sent once.
    match &d.model {
        Some(s) => w.scene(s),
        None => w.out.push_str("null"),
    }
    w.out.push_str(",\"sheets\":[");
    for (k, s) in d.sheets.iter().enumerate() {
        if k > 0 {
            w.out.push(',');
        }
        w.out.push_str("{\"name\":");
        str_json(&mut w.out, &s.name);
        let _ = write!(w.out, ",\"isModel\":{},\"box\":", s.is_model);
        w.bbox(&s.bbox);
        w.out.push_str(",\"paper\":");
        match &s.paper {
            Some(p) => w.bbox(p),
            None => w.out.push_str("null"),
        }
        w.out.push_str(",\"viewports\":[");
        for (j, vp) in s.viewports.iter().enumerate() {
            if j > 0 {
                w.out.push(',');
            }
            w.out.push_str("{\"c\":");
            w.p2(vp.center);
            w.out.push_str(",\"w\":");
            num(&mut w.out, vp.width);
            w.out.push_str(",\"h\":");
            num(&mut w.out, vp.height);
            w.out.push_str(",\"vc\":");
            w.p2(vp.view_center);
            w.out.push_str(",\"vh\":");
            num(&mut w.out, vp.view_height);
            w.out.push_str(",\"t\":");
            w.p2(vp.target);
            w.out.push_str(",\"tw\":");
            num(&mut w.out, vp.twist);
            w.out.push_str(",\"hidden\":");
            w.out.push_str(&serde_json::to_string(&vp.hidden).unwrap_or_else(|_| "[]".into()));
            w.out.push('}');
        }
        w.out.push_str("],\"scene\":");
        w.scene(&s.scene);
        w.out.push('}');
    }
    w.out.push_str("],\"layerNames\":");
    w.out.push_str(&serde_json::to_string(&w.layers).unwrap_or_else(|_| "[]".into()));
    w.out.push_str(",\"looks\":[");
    let looks = std::mem::take(&mut w.looks);
    for (k, (l, width)) in looks.iter().enumerate() {
        if k > 0 {
            w.out.push(',');
        }
        let _ = write!(w.out, "[\"{}\",", l.ink.css());
        num(&mut w.out, l.weight);
        w.out.push_str(",[");
        for (j, d) in l.dashes.iter().enumerate() {
            if j > 0 {
                w.out.push(',');
            }
            num(&mut w.out, *d);
        }
        w.out.push_str("],");
        num(&mut w.out, *width);
        w.out.push(']');
    }
    w.out.push_str("]}");
    w.out
}

/// The main drawing in 3D for the 3D view: faces as triangles grouped by color, and every line as
/// segment pairs. Colors are 0xRRGGBB; the foreground is 0xFFFFFFFF, which the view draws in its own blue.
fn m3(out: &mut String, s: &Scene) {
    const MAX_FLOATS: usize = 12_000_000;
    let color = |ink: Ink| -> u32 {
        match ink {
            Ink::Fg => 0xFFFF_FFFF,
            Ink::Rgb(r, g, b) => (r as u32) << 16 | (g as u32) << 8 | b as u32,
        }
    };
    let mut tris: Vec<f64> = Vec::new();
    let mut groups: Vec<(u32, usize, usize)> = Vec::new();
    for f in &s.faces {
        if tris.len() > MAX_FLOATS {
            break;
        }
        let c = color(f.ink);
        let start = tris.len();
        for k in 1..f.corners.len() - 1 {
            for q in [f.corners[0], f.corners[k], f.corners[k + 1]] {
                tris.extend_from_slice(&[q.x, q.y, q.z]);
            }
        }
        match groups.last_mut() {
            Some(g) if g.0 == c && g.1 + g.2 == start => g.2 += tris.len() - start,
            _ => groups.push((c, start, tris.len() - start)),
        }
    }
    let mut lines: Vec<f64> = Vec::new();
    for p in &s.paths {
        if lines.len() > MAX_FLOATS {
            break;
        }
        let n = p.points.len();
        let segments = if p.closed { n } else { n - 1 };
        for k in 0..segments {
            let (a, b) = (p.points[k], p.points[(k + 1) % n]);
            lines.extend_from_slice(&[a.x, a.y, a.z, b.x, b.y, b.z]);
        }
    }
    let list = |out: &mut String, xs: &[f64]| {
        out.push('[');
        for (k, x) in xs.iter().enumerate() {
            if k > 0 {
                out.push(',');
            }
            num(out, *x);
        }
        out.push(']');
    };
    out.push_str("{\"t\":");
    list(out, &tris);
    out.push_str(",\"g\":[");
    for (k, g) in groups.iter().enumerate() {
        if k > 0 {
            out.push(',');
        }
        let _ = write!(out, "[{},{},{}]", g.0, g.1, g.2);
    }
    out.push_str("],\"l\":");
    list(out, &lines);
    out.push('}');
}

fn plain_reply<W: Write>(w: &mut W, code: u16, reason: &str, msg: &str) -> io::Result<()> {
    write!(w, "HTTP/1.1 {code} {reason}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n\r\n{msg}", msg.len())?;
    w.flush()
}

/// Answers `GET /_nx_ui/pc/dxf?path=…`.
pub fn serve<W: Write>(head: &HttpRequestHead, w: &mut W) -> io::Result<()> {
    let path = Path::new(head.query.get("path").map(|s| s.as_str()).unwrap_or(""));
    if !path.is_file() {
        return plain_reply(w, 404, "Not Found", "That file isn't there any more.");
    }
    let started = Instant::now();
    match read(path) {
        Ok(d) => {
            let body = to_json(&d);
            crate::nxlog::log(&format!("DXF view: {} ({} sheets, {} bytes) in {} ms", path.display(), d.sheets.len(), body.len(), started.elapsed().as_millis()));
            write!(w, "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n", body.len())?;
            w.write_all(body.as_bytes())?;
            w.flush()
        }
        Err(msg) => plain_reply(w, 422, "Unprocessable Entity", &msg),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn dxf(body: &[(i32, &str)]) -> Vec<u8> {
        let mut s = String::new();
        for (c, v) in body {
            s.push_str(&format!("{c}\r\n{v}\r\n"));
        }
        s.into_bytes()
    }

    fn sample() -> Vec<u8> {
        dxf(&[
            (0, "SECTION"), (2, "HEADER"), (9, "$INSUNITS"), (70, "4"), (0, "ENDSEC"),
            (0, "SECTION"), (2, "TABLES"),
            (0, "LTYPE"), (2, "DASHED"), (70, "0"), (73, "2"), (40, "0.75"), (49, "0.5"), (49, "-0.25"),
            (0, "LAYER"), (2, "Walls"), (70, "0"), (62, "1"), (6, "CONTINUOUS"), (370, "50"),
            (0, "LAYER"), (2, "Hidden"), (70, "0"), (62, "-3"), (6, "DASHED"),
            (0, "ENDSEC"),
            (0, "SECTION"), (2, "BLOCKS"),
            (0, "BLOCK"), (2, "Door"), (70, "0"), (10, "0"), (20, "0"), (30, "0"),
            (0, "LINE"), (8, "0"), (10, "0"), (20, "0"), (30, "0"), (11, "1"), (21, "0"), (31, "0"),
            (0, "ENDBLK"),
            (0, "ENDSEC"),
            (0, "SECTION"), (2, "ENTITIES"),
            (0, "LINE"), (8, "Walls"), (10, "0"), (20, "0"), (30, "0"), (11, "100"), (21, "0"), (31, "0"),
            (0, "LINE"), (8, "Hidden"), (10, "0"), (20, "0"), (30, "0"), (11, "0"), (21, "50"), (31, "0"),
            (0, "CIRCLE"), (8, "Walls"), (62, "3"), (10, "50"), (20, "25"), (30, "0"), (40, "10"),
            (0, "LWPOLYLINE"), (8, "Walls"), (90, "2"), (70, "0"), (10, "0"), (20, "50"), (42, "1"), (10, "20"), (20, "50"),
            (0, "INSERT"), (8, "Walls"), (2, "Door"), (10, "10"), (20, "10"), (30, "0"), (41, "5"), (50, "90"),
            (0, "TEXT"), (8, "Walls"), (10, "5"), (20, "5"), (30, "0"), (40, "2.5"), (1, "Room %%c20"),
            (0, "MTEXT"), (8, "Walls"), (10, "5"), (20, "45"), (30, "0"), (40, "2"), (71, "1"), (1, "{\\fArial;Two}\\Plines"),
            (0, "HATCH"), (8, "Walls"), (10, "0"), (20, "0"), (30, "0"), (2, "SOLID"), (70, "1"), (71, "0"), (91, "1"),
            (92, "2"), (72, "0"), (73, "1"), (93, "3"), (10, "60"), (20, "0"), (10, "70"), (20, "0"), (10, "70"), (20, "10"), (97, "0"),
            (75, "0"), (76, "1"), (98, "0"),
            (0, "ENDSEC"),
            (0, "EOF"),
        ])
    }

    #[test]
    fn reads_layers_blocks_curves_text_and_hatches() {
        let d = read_bytes(&sample()).unwrap();
        assert_eq!(d.sheets.len(), 1);
        let s = &d.sheets[0].scene;
        // The line on the switched-off layer is left out; 2 lines, circle, polyline, the door's line.
        assert_eq!(s.paths.len(), 4);
        let wall = &s.paths[0];
        assert_eq!(wall.look.ink, Ink::Rgb(255, 0, 0));
        assert!((wall.look.weight - 1.5).abs() < 1e-9);
        let circle = &s.paths[1];
        assert!(circle.closed);
        assert_eq!(circle.look.ink, Ink::Rgb(0, 255, 0));
        assert_eq!(circle.points.len(), 144);
        // A bulge of 1 is a half circle from (0,50) to (20,50).
        let arc = &s.paths[2];
        assert!(arc.points.len() > 10);
        let mid = arc.points[arc.points.len() / 2];
        assert!((mid.x - 10.0).abs() < 0.3 && (mid.y - 40.0).abs() < 0.3, "{mid:?}");
        // The door: a 1-unit line scaled by 5 and turned 90 degrees, at (10,10), on the INSERT's layer.
        let door = &s.paths[3];
        assert_eq!(door.layer, "WALLS");
        assert!((door.points[1].x - 10.0).abs() < 1e-9 && (door.points[1].y - 15.0).abs() < 1e-9, "{:?}", door.points);
        assert_eq!(s.labels.len(), 2);
        assert_eq!(s.labels[0].text, "Room Ø20");
        assert_eq!(s.labels[1].text, "Two\nlines");
        assert_eq!(s.labels[1].vertical, 3);
        assert_eq!(s.fills.len(), 1);
        assert_eq!(s.fills[0].rings[0].len(), 3);
        assert_eq!(d.size_text.as_deref(), Some("100 × 50 mm"));
    }

    #[test]
    fn layouts_with_windows_onto_the_main_drawing() {
        let mut body = sample();
        body.truncate(body.len() - "0\r\nEOF\r\n".len() - "0\r\nENDSEC\r\n".len());
        body.extend(dxf(&[
            (0, "VIEWPORT"), (8, "0"), (67, "1"), (10, "100"), (20, "80"), (30, "0"), (40, "120"), (41, "90"), (68, "1"), (69, "2"),
            (12, "50"), (22, "25"), (45, "60"), (17, "0"), (27, "0"), (37, "0"), (51, "0"),
            (0, "LINE"), (8, "0"), (67, "1"), (10, "0"), (20, "0"), (30, "0"), (11, "200"), (21, "0"), (31, "0"),
            (0, "ENDSEC"), (0, "EOF"),
        ]));
        let d = read_bytes(&body).unwrap();
        assert_eq!(d.sheets.len(), 2);
        assert_eq!(d.sheets[1].name, "Layout");
        assert_eq!(d.sheets[1].viewports.len(), 1);
        assert!((d.sheets[1].viewports[0].view_height - 60.0).abs() < 1e-9);
        let json = to_json(&d);
        let v: serde_json::Value = serde_json::from_str(&json).unwrap();
        assert_eq!(v["sheets"].as_array().unwrap().len(), 2);
        assert_eq!(v["unit"], "mm");
        assert!(v["model"].is_null());
        assert_eq!(v["sheets"][1]["viewports"][0]["w"], 120);
        let looks = v["looks"].as_array().unwrap();
        let first = v["sheets"][0]["scene"]["paths"][0].as_array().unwrap();
        assert_eq!(looks[first[2].as_u64().unwrap() as usize][0], "#ff0000");
        let layers = v["layerNames"].as_array().unwrap();
        assert_eq!(layers[first[3].as_u64().unwrap() as usize], "WALLS");
        assert_eq!(v["sheets"][0]["scene"]["layers"][0][0], "WALLS");
    }

    #[test]
    fn binary_dxf_and_damaged_files() {
        let mut b = BINARY_SENTINEL.to_vec();
        let code = |c: u16, out: &mut Vec<u8>| out.extend_from_slice(&c.to_le_bytes());
        let text = |s: &str, out: &mut Vec<u8>| {
            out.extend_from_slice(s.as_bytes());
            out.push(0);
        };
        for (c, s) in [(0u16, "SECTION"), (2, "ENTITIES"), (0, "LINE"), (8, "0")] {
            code(c, &mut b);
            text(s, &mut b);
        }
        for (c, x) in [(10u16, 1.0f64), (20, 2.0), (30, 0.0), (11, 4.0), (21, 6.0), (31, 0.0)] {
            code(c, &mut b);
            b.extend_from_slice(&x.to_le_bytes());
        }
        for (c, s) in [(0u16, "ENDSEC"), (0, "EOF")] {
            code(c, &mut b);
            text(s, &mut b);
        }
        let d = read_bytes(&b).unwrap();
        assert_eq!(d.sheets[0].scene.paths[0].points, vec![v(1.0, 2.0, 0.0), v(4.0, 6.0, 0.0)]);
        assert_eq!(d.size_text.as_deref(), Some("3 × 4 units"));
        assert!(read_bytes(b"hello\nworld\n").is_err());
        assert_eq!(read_bytes(&dxf(&[(0, "SECTION"), (2, "ENTITIES"), (0, "ENDSEC"), (0, "EOF")])).err().as_deref(), Some("This drawing is empty."));
    }

    #[test]
    fn three_d_faces_go_to_the_3d_view() {
        let d = read_bytes(&dxf(&[
            (0, "SECTION"), (2, "ENTITIES"),
            (0, "3DFACE"), (8, "0"), (62, "1"), (10, "0"), (20, "0"), (30, "0"), (11, "10"), (21, "0"), (31, "0"), (12, "10"), (22, "10"), (32, "5"), (13, "0"), (23, "10"), (33, "5"),
            (0, "ENDSEC"), (0, "EOF"),
        ]))
        .unwrap();
        let v: serde_json::Value = serde_json::from_str(&to_json(&d)).unwrap();
        assert_eq!(v["has3d"], true);
        assert_eq!(v["m3"]["t"].as_array().unwrap().len(), 18);
        assert_eq!(v["m3"]["g"][0], serde_json::json!([0xFF0000, 0, 18]));
        assert_eq!(v["m3"]["l"].as_array().unwrap().len(), 24);
        assert_eq!(d.sheets[0].scene.paths.len(), 4);
    }

    #[test]
    fn colors_dashes_and_text_codes() {
        assert_eq!(Ink::aci(7), Ink::Fg);
        assert_eq!(Ink::aci(250), Ink::Rgb(51, 51, 51));
        assert_eq!(Ink::aci(10), Ink::Rgb(255, 0, 0));
        assert_eq!(dashes(&[0.5, -0.25], 2.0), vec![1.0, 0.5]);
        assert_eq!(dashes(&[-0.25, 0.5], 1.0), vec![0.5, 0.25]);
        assert!(dashes(&[1.0], 1.0).is_empty());
        assert_eq!(plain("50%%d %%p0.1 100%%%"), "50° ±0.1 100%");
        assert_eq!(plain_mtext("\\A1;1\\S1/2;\" \\U+00B0"), "11/2\" °");
        assert_eq!(number(b" 1.5e3xyz"), 1500.0);
        assert_eq!(text_of(&[0x80, b'5']), "€5");
        assert_eq!(natural_order("Layer 10", "layer 9"), std::cmp::Ordering::Greater);
    }
}
