//! Build 80 (NX080-05): Send report. One tap on the iPhone or in this window writes a plain text report into a
//! folder that the person chose once on this PC, usually one that Google Drive for desktop syncs, so that any AI
//! model that can read the Drive can read it. Neither app signs in to Google or holds a key.
//!
//! What may be in a report is only what the present exports allow: this PC's cleaned records (`nxlog::rows`), the
//! iPhone's records cleaned by `nxlog::clean_phone_line`, a summary rebuilt field by field, and how many crash
//! reports the iPhone has. No names of files, folders, PCs, iPhones, networks or people, no paths, addresses, keys
//! or PINs. The files have fixed names in `<folder>/Reports/`. Nothing else in the folder is changed or deleted.

use serde_json::{json, Map, Value};
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::road::Road;

pub const FILE_NAME: &str = "report-folder.json";
pub const SUBFOLDER: &str = "Reports";
pub const LATEST: &str = "LATEST-REPORT.md";
/// The feature this Companion announces and the iPhone's word for `GET /_nx_usb/diagnostics`.
pub const FEATURE: &str = "report-v1";
/// The report's text, at most.
pub const MAX_TEXT: usize = 150 * 1024;
/// Dated pairs written in one day; after that only `LATEST-REPORT.md`.
pub const PER_DAY: usize = 30;
/// One report every this often.
pub const MIN_GAP: Duration = Duration::from_secs(5);
/// Build 86: this Companion knows a report again by the number of its tap (`X-NX-Item`) and confirms one that it has saved already.
pub const KNOWN_AGAIN: &str = "report-known-again";
/// So many of the last numbers are kept, also after a restart.
const REMEMBERED: usize = 20;
/// The same report comes again while it is still being written: its answer waits for the end, at most this long.
const UNTIL_WRITTEN: Duration = Duration::from_secs(20);

const PROBLEMS: usize = 60;
const COPIES: usize = 40;
const TESTS: usize = 40;
const LAST_RECORDS: usize = 400;
const REPOSITORY: &str = "github.com/amine-builds/Newexplorer";

// MARK: - The chosen folder

#[derive(Clone, Debug, Default, PartialEq)]
pub struct Last {
    pub utc_ms: u64,
    /// "pc" or "iphone".
    pub from: String,
    /// "saved", "pc_only", "no_folder", "folder_missing" or "write_failed".
    pub result: String,
}

#[derive(Clone, Debug, Default, PartialEq)]
struct Saved {
    folder: Option<String>,
    last: Option<Last>,
    /// The numbers of the iPhones' last reports that were saved, the newest at the end.
    numbers: Vec<String>,
}

impl Saved {
    fn from_json(v: &Value) -> Saved {
        let word = |x: &Value, k: &str| x.get(k).and_then(Value::as_str).filter(|w| w.len() <= 20 && w.bytes().all(|b| b.is_ascii_lowercase() || b == b'_')).map(str::to_string);
        Saved {
            folder: v.get("folder").and_then(Value::as_str).filter(|p| !p.is_empty()).map(str::to_string),
            last: v.get("last").and_then(|l| Some(Last { utc_ms: l.get("utc_ms")?.as_u64()?, from: word(l, "from")?, result: word(l, "result")? })),
            numbers: v.get("numbers").and_then(Value::as_array).into_iter().flatten().filter_map(|n| crate::clipboard::clean_id(n.as_str())).take(REMEMBERED).collect(),
        }
    }
    fn to_json(&self) -> Value {
        json!({ "folder": self.folder, "last": self.last.as_ref().map(|l| json!({ "utc_ms": l.utc_ms, "from": l.from, "result": l.result })), "numbers": self.numbers })
    }
}

/// `report-folder.json` beside the Companion's settings, read once and written whole on every change.
pub struct Store {
    path: Option<PathBuf>,
    saved: Mutex<Saved>,
}

impl Store {
    pub fn in_memory() -> Store {
        Store { path: None, saved: Mutex::new(Saved::default()) }
    }

    pub fn open(dir: &Path) -> Store {
        let path = dir.join(FILE_NAME);
        let saved = fs::read(&path).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok()).map(|v| Saved::from_json(&v)).unwrap_or_default();
        Store { path: Some(path), saved: Mutex::new(saved) }
    }

    fn get(&self) -> Saved {
        self.saved.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }

    fn change(&self, f: impl FnOnce(&mut Saved)) -> io::Result<()> {
        let mut saved = self.saved.lock().unwrap_or_else(|p| p.into_inner());
        let mut next = saved.clone();
        f(&mut next);
        if let Some(path) = &self.path {
            write_through(path, next.to_json().to_string().as_bytes())?;
        }
        *saved = next;
        Ok(())
    }

    pub fn folder(&self) -> Option<PathBuf> {
        self.get().folder.map(PathBuf::from)
    }

    /// `GET /_nx_ui/report`: the folder, whether it is there now, and how the last report went.
    pub fn status_json(&self) -> Value {
        let saved = self.get();
        let present = saved.folder.as_deref().is_some_and(|f| Path::new(f).is_dir());
        json!({ "folder": saved.folder, "present": present, "last": saved.to_json()["last"].clone() })
    }

    /// `POST /_nx_ui/report/folder`. The folder must exist and take a file. The path is kept as it was chosen:
    /// Google Drive's virtual drive can refuse `fs::canonicalize`.
    pub fn set_folder(&self, body: &Value) -> Result<Value, (u16, &'static str)> {
        if body.get("clear").and_then(Value::as_bool) == Some(true) {
            self.change(|s| s.folder = None).map_err(|_| (500, "write_failed"))?;
            return Ok(self.status_json());
        }
        let Some(path) = body.get("path").and_then(Value::as_str).map(str::trim).filter(|p| !p.is_empty()) else {
            return Err((400, "no_path"));
        };
        let folder = Path::new(path);
        if !folder.is_dir() {
            return Err((409, "folder_missing"));
        }
        if !writable(folder) {
            return Err((409, "not_writable"));
        }
        self.change(|s| s.folder = Some(path.to_string())).map_err(|_| (500, "write_failed"))?;
        Ok(self.status_json())
    }

    fn note(&self, from: &str, result: &str, utc_ms: u64) {
        let _ = self.change(|s| s.last = Some(Last { utc_ms, from: from.into(), result: result.into() }));
    }

    fn has(&self, number: &str) -> bool {
        self.saved.lock().unwrap_or_else(|p| p.into_inner()).numbers.iter().any(|n| n == number)
    }

    /// The report of this tap is in the folder. Known from now on, also when the file can't be written.
    fn remember(&self, number: &str) {
        let add = |s: &mut Saved| {
            s.numbers.push(number.to_string());
            let old = s.numbers.len().saturating_sub(REMEMBERED);
            s.numbers.drain(..old);
        };
        if self.change(add).is_err() {
            add(&mut self.saved.lock().unwrap_or_else(|p| p.into_inner()));
        }
    }
}

static STORE: OnceLock<Store> = OnceLock::new();

pub fn init(dir: &Path) {
    let _ = STORE.set(Store::open(dir));
}

pub fn store() -> &'static Store {
    STORE.get_or_init(Store::in_memory)
}

/// Whether a file can be made in `folder`: a hidden one is made and removed at once.
fn writable(folder: &Path) -> bool {
    let Ok(id) = crate::crypto::generate_hex_id() else { return false };
    let probe = folder.join(format!(".nx-report-check-{id}"));
    let ok = fs::File::create_new(&probe).and_then(|mut f| f.write_all(b"x")).is_ok();
    let _ = fs::remove_file(&probe);
    ok
}

/// Writes a whole file through a temporary file beside it and a rename.
fn write_through(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let id = crate::crypto::generate_hex_id()?;
    let stage = path.with_file_name(format!(".nx-report-{id}.tmp"));
    let done = (|| {
        let mut f = fs::File::create_new(&stage)?;
        f.write_all(bytes)?;
        f.sync_all()?;
        drop(f);
        fs::rename(&stage, path)
    })();
    if done.is_err() {
        let _ = fs::remove_file(&stage);
    }
    done
}

// MARK: - One report at a time

/// One report at a time, and one every 5 s.
pub struct Turns {
    busy: AtomicBool,
    /// When the last one began, and the number of its tap.
    last: Mutex<Option<(Instant, Option<String>)>>,
}

static TURNS: Turns = Turns::new();

/// Held while a report is made.
pub struct Turn<'a>(&'a Turns);

impl Drop for Turn<'_> {
    fn drop(&mut self) {
        self.0.busy.store(false, Ordering::Release);
    }
}

impl Turns {
    pub const fn new() -> Turns {
        Turns { busy: AtomicBool::new(false), last: Mutex::new(None) }
    }

    /// `None` when a report is being made or the last one began less than 5 s ago (429). Build 86: the same report again, because the first
    /// try saved nothing, needn't wait.
    fn take(&self, now: Instant, number: Option<&str>) -> Option<Turn<'_>> {
        let mut last = self.last.lock().unwrap_or_else(|p| p.into_inner());
        let again = number.is_some() && last.as_ref().is_some_and(|(_, n)| n.as_deref() == number);
        if !again && last.as_ref().is_some_and(|(t, _)| now.saturating_duration_since(*t) < MIN_GAP) {
            return None;
        }
        if self.busy.swap(true, Ordering::AcqRel) {
            return None;
        }
        *last = Some((now, number.map(str::to_string)));
        Some(Turn(self))
    }

    /// This very report is being written now.
    fn writes(&self, number: Option<&str>) -> bool {
        let last = self.last.lock().unwrap_or_else(|p| p.into_inner());
        number.is_some() && self.busy.load(Ordering::Acquire) && last.as_ref().is_some_and(|(_, n)| n.as_deref() == number)
    }
}

pub fn take_turn() -> Option<Turn<'static>> {
    TURNS.take(Instant::now(), None)
}

// MARK: - The iPhone's part

/// What came from the iPhone: its summary, rebuilt field by field, and its cleaned records.
#[derive(Clone, Debug, Default)]
pub struct PhonePart {
    pub summary: Map<String, Value>,
    pub rows: Vec<Value>,
}

fn version_text(t: &str) -> bool {
    !t.is_empty() && t.len() <= 20 && t.bytes().all(|c| c.is_ascii_digit() || c == b'.')
}

fn app_text(t: &str) -> bool {
    version_text(t) || crate::self_update::named_version(t).is_some()
}

fn fixed_word(t: &str) -> bool {
    !t.is_empty() && t.len() <= 24 && t.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
}

/// The hardware model, such as `iPhone18,2`. Never a name the user gave.
fn model_text(t: &str) -> bool {
    !t.is_empty() && t.len() <= 24 && t.bytes().all(|b| b.is_ascii_alphanumeric() || b == b',' || b == b'_')
}

/// `iOS 27.2.1`.
fn system_text(t: &str) -> bool {
    t.strip_prefix("iOS ").or_else(|| t.strip_prefix("iPadOS ")).is_some_and(version_text)
}

/// The summary on the iPhone's first line, rebuilt from the fields that `NXDeviceFacts`, `NXConnectionFacts` and the
/// Advanced switch give: numbers, booleans, fixed words, versions and the hardware model. Everything else is dropped.
pub fn clean_phone_summary(v: &Value) -> Option<Map<String, Value>> {
    let o = v.as_object()?;
    if o.get("kind")?.as_str()? != "nx_report_summary" {
        return None;
    }
    let mut out = Map::new();
    for (key, value) in o {
        let keep = match key.as_str() {
            "kind" => true,
            "schema" | "created_utc_ms" | "free_bytes" | "total_bytes" | "memory_bytes" | "system_uptime_s" | "records"
            | "records_left_out" | "crash_reports" | "saved_settings" | "dropped" | "running_copies" | "screen_utc_ms" => value.is_u64() || value.is_i64(),
            "battery_percent" | "utc_offset_min" => value.is_i64(),
            "low_power" | "usb_cable" | "wifi_link" | "pc_browsing" | "advanced" | "network_expensive" | "network_constrained" | "same_pc" | "screen_missing" => value.is_boolean(),
            "app_version" => value.as_str().is_some_and(app_text),
            "app_build" => value.as_str().is_some_and(version_text),
            "system" => value.as_str().is_some_and(system_text),
            "model" => value.as_str().is_some_and(model_text),
            // Build 86: "away" is one word, how Away stands on the iPhone. Never an address.
            "battery_state" | "thermal_state" | "network_status" | "away" => value.as_str().is_some_and(fixed_word),
            // Build 85: why the report was sent, and with "Looks wrong" what the screen showed at the tap, and when that was.
            "sent_for" | "pane_a_place" | "pane_a_way" | "pane_a_icon" | "pane_b_place" | "pane_b_way" | "pane_b_icon" => value.as_str().is_some_and(fixed_word),
            "network_interfaces" | "routes" | "screen_routes" => value.as_array().is_some_and(|a| a.len() <= 8 && a.iter().all(|w| w.as_str().is_some_and(fixed_word))),
            "companion_versions" => value.as_array().is_some_and(|a| a.len() <= 8 && a.iter().all(|w| w.as_str().is_some_and(app_text))),
            _ => false,
        };
        if keep {
            out.insert(key.clone(), value.clone());
        }
    }
    Some(out)
}

/// `POST /_nx/v1/diagnostics/report` and `GET /_nx_usb/diagnostics`: one JSON object on each line, the summary
/// first, then the iPhone's records. Lines that don't pass the checks are left out.
pub fn parse_phone_body(body: &[u8]) -> Option<PhonePart> {
    let text = std::str::from_utf8(body).ok()?;
    let mut lines = text.lines().filter(|l| !l.trim().is_empty());
    let first = serde_json::from_str::<Value>(lines.next()?).ok()?;
    let summary = clean_phone_summary(&first)?;
    let rows = lines
        .filter_map(|l| crate::nxlog::clean_phone_line(l.trim_end()))
        .filter_map(|l| serde_json::from_str::<Value>(&l).ok())
        .collect();
    Some(PhonePart { summary, rows })
}

// MARK: - This PC's part

/// This PC's facts for the table: numbers, fixed words and versions only.
#[derive(Clone, Debug, Default)]
pub struct PcFacts {
    pub version: String,
    pub system: String,
    pub battery: String,
    pub free_bytes: Option<u64>,
    /// "usb", "wifi" or "none".
    pub connection: String,
    pub advanced: bool,
    pub saved_settings: usize,
}

pub fn pc_facts(connection: &str) -> PcFacts {
    let dir = crate::config::AppConfig::default_config_path().parent().map(Path::to_path_buf).unwrap_or_else(|| PathBuf::from("."));
    PcFacts {
        version: crate::self_update::build_name().to_string(),
        system: os::system(),
        battery: os::battery(),
        free_bytes: crate::fs_ops::free_space(&dir),
        connection: match connection { "usb" | "wifi" => connection.to_string(), _ => "none".to_string() },
        advanced: false,
        saved_settings: 0,
    }
}

/// Build 85: the number of this Windows, for `device.rs`.
#[cfg(windows)]
pub fn windows_build() -> u32 {
    os::build()
}

pub fn pc_rows() -> Vec<Value> {
    crate::nxlog::rows().unwrap_or_default().iter().filter_map(|r| serde_json::from_str::<Value>(r).ok()).collect()
}

mod os {
    /// 0: Windows doesn't say.
    #[cfg(windows)]
    pub fn build() -> u32 {
        #[repr(C)]
        struct OsVersionInfo { size: u32, major: u32, minor: u32, build: u32, platform: u32, csd: [u16; 128] }
        #[link(name = "ntdll")]
        extern "system" { fn RtlGetVersion(info: *mut OsVersionInfo) -> i32; }
        let mut info = OsVersionInfo { size: std::mem::size_of::<OsVersionInfo>() as u32, major: 0, minor: 0, build: 0, platform: 0, csd: [0; 128] };
        if unsafe { RtlGetVersion(&mut info) } == 0 { info.build } else { 0 }
    }
    #[cfg(windows)]
    pub fn system() -> String {
        match build() { 0 => "Windows".into(), n => format!("Windows build {n}") }
    }
    #[cfg(not(windows))]
    pub fn system() -> String {
        std::env::consts::OS.to_string()
    }

    #[cfg(windows)]
    pub fn battery() -> String {
        #[repr(C)]
        struct PowerStatus { ac: u8, flag: u8, percent: u8, saver: u8, life: u32, full: u32 }
        #[link(name = "kernel32")]
        extern "system" { fn GetSystemPowerStatus(s: *mut PowerStatus) -> i32; }
        let mut s = PowerStatus { ac: 255, flag: 255, percent: 255, saver: 0, life: 0, full: 0 };
        if unsafe { GetSystemPowerStatus(&mut s) } == 0 || s.flag == 128 || s.percent > 100 {
            return "no battery".into();
        }
        format!("{} % · {}", s.percent, if s.ac == 1 { "plugged in" } else { "on battery" })
    }
    #[cfg(not(windows))]
    pub fn battery() -> String {
        "not known".into()
    }

    /// Minutes east of UTC on this PC now.
    #[cfg(windows)]
    pub fn utc_offset_min() -> i32 {
        #[repr(C)]
        struct SystemTime { v: [u16; 8] }
        #[repr(C)]
        struct TimeZone { bias: i32, sname: [u16; 32], sdate: SystemTime, sbias: i32, dname: [u16; 32], ddate: SystemTime, dbias: i32 }
        #[link(name = "kernel32")]
        extern "system" { fn GetTimeZoneInformation(tz: *mut TimeZone) -> u32; }
        let mut tz = TimeZone { bias: 0, sname: [0; 32], sdate: SystemTime { v: [0; 8] }, sbias: 0, dname: [0; 32], ddate: SystemTime { v: [0; 8] }, dbias: 0 };
        let id = unsafe { GetTimeZoneInformation(&mut tz) };
        let bias = match id { 1 => tz.bias + tz.sbias, 2 => tz.bias + tz.dbias, 0 => tz.bias, _ => 0 };
        -bias
    }
    #[cfg(not(windows))]
    pub fn utc_offset_min() -> i32 {
        0
    }
}

// MARK: - The text

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Asker {
    Pc,
    Iphone,
}

pub struct Input<'a> {
    pub now_ms: u64,
    pub offset_min: i32,
    pub asker: Asker,
    pub pc: &'a PcFacts,
    pub pc_rows: &'a [Value],
    pub phone: Option<&'a PhonePart>,
    /// Why the iPhone's part is missing, in a few words ("not connected").
    pub phone_missing: Option<&'a str>,
    /// Build 80 (R1-04): the name of the records file written beside this report, or None when the 30 dated pairs of
    /// the day are used up.
    pub records_file: Option<&'a str>,
}

fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    (yoe + era * 400 + if m <= 2 { 1 } else { 0 }, m, d)
}

/// Local calendar time of `utc_ms`: (year, month, day, hour, minute, second, millisecond).
fn local(utc_ms: u64, offset_min: i32) -> (i64, u32, u32, u32, u32, u32, u32) {
    let ms = utc_ms as i64 + offset_min as i64 * 60_000;
    let (days, rest) = (ms.div_euclid(86_400_000), ms.rem_euclid(86_400_000));
    let (y, mo, d) = civil_from_days(days);
    let rest = rest as u32;
    (y, mo, d, rest / 3_600_000, rest / 60_000 % 60, rest / 1000 % 60, rest % 1000)
}

fn clock(utc_ms: u64, offset_min: i32) -> String {
    let (_, _, _, h, m, s, ms) = local(utc_ms, offset_min);
    format!("{h:02}:{m:02}:{s:02}.{ms:03}")
}

pub(crate) fn date_time(utc_ms: u64, offset_min: i32) -> String {
    let (y, mo, d, h, m, s, _) = local(utc_ms, offset_min);
    format!("{y:04}-{mo:02}-{d:02} {h:02}:{m:02}:{s:02}")
}

fn offset_text(offset_min: i32) -> String {
    let sign = if offset_min < 0 { '-' } else { '+' };
    let a = offset_min.unsigned_abs();
    format!("UTC{sign}{:02}:{:02}", a / 60, a % 60)
}

/// `NewExplorer-report-YYYYMMDD-HHMMSS`, in local time.
pub fn stem(utc_ms: u64, offset_min: i32) -> String {
    let (y, mo, d, h, m, s, _) = local(utc_ms, offset_min);
    format!("NewExplorer-report-{y:04}{mo:02}{d:02}-{h:02}{m:02}{s:02}")
}

pub(crate) fn utc(r: &Value) -> u64 {
    r.get("utc_ms").and_then(Value::as_u64).unwrap_or(0)
}

pub(crate) fn is_phone(r: &Value) -> bool {
    r.get("component").and_then(Value::as_str) == Some("iphone")
}

fn side(r: &Value) -> &'static str {
    if is_phone(r) { "iPhone" } else { "PC" }
}

pub(crate) fn stage(r: &Value) -> &str {
    r.get("stage").and_then(Value::as_str).unwrap_or("")
}

/// A record's own field: under `data` on the PC, at the top level on the iPhone.
pub(crate) fn field<'a>(r: &'a Value, k: &str) -> Option<&'a Value> {
    if is_phone(r) { r.get(k) } else { r.get("data").and_then(|d| d.get(k)) }
}

pub(crate) fn num(r: &Value, k: &str) -> Option<f64> {
    field(r, k).and_then(Value::as_f64)
}

pub(crate) fn text<'a>(r: &'a Value, k: &str) -> Option<&'a str> {
    field(r, k).and_then(Value::as_str)
}

/// Build 80 (R1-04): a copy of a test (its timing record names the trial).
fn is_trial(r: &Value) -> bool {
    field(r, "trial").is_some_and(|t| !t.is_null() && t != &Value::Bool(false))
}

/// Build 80 (R1-04): a setting as the status line says it, "8 MB × 4"; 0 is the default.
fn setting_text(piece: u64, workers: u64) -> String {
    let mib = 1u64 << 20;
    let size = match piece {
        0 => "default pieces".to_string(),
        p if p >= mib && p % mib == 0 => format!("{} MB", p / mib),
        p => format!("{} KB", p / 1024),
    };
    let lanes = if workers == 0 { "default connections".to_string() } else { workers.to_string() };
    format!("{size} × {lanes}")
}

/// Build 80 (NX080-06): the iPhone's `optimize_end` code in the PC's words (`testing.rs` end_word).
fn phone_end_word(code: Option<f64>) -> &'static str {
    match code.map(|c| c as i64) {
        Some(1) => "recommend",
        Some(2) => "keep",
        Some(3) => "too_slow",
        Some(4) => "no_good_run",
        Some(5) => "failed",
        Some(7) => "left_app",
        _ => "stopped",
    }
}

fn op_short(r: &Value) -> String {
    r.get("operation").and_then(Value::as_str).filter(|o| !o.is_empty()).map(|o| o[..8.min(o.len())].to_string()).unwrap_or_else(|| "-".into())
}

fn show(v: &Value) -> String {
    match v {
        Value::String(s) => s.clone(),
        Value::Null => "null".into(),
        other => other.to_string(),
    }
}

fn megabytes(bytes: f64) -> String {
    format!("{:.1} MB", bytes / 1_000_000.0)
}

fn cell(s: &str) -> String {
    s.replace('|', "/")
}

const BAD_WORDS: &[&str] = &["fail", "error", "refused", "lost", "timeout", "watchdog", "crash"];

/// The records that tell of a problem, oldest first: (record, what, code or reason).
fn problems(rows: &[&Value]) -> Vec<(Value, String, String)> {
    let mut out = Vec::new();
    let mut dropped: std::collections::HashMap<(bool, u64), u64> = std::collections::HashMap::new();
    for r in rows {
        let st = stage(r);
        let code = ["code", "error_code", "status", "reason", "outcome"]
            .iter()
            .find_map(|k| field(r, k).filter(|v| !matches!(v, Value::Null) && v.as_i64() != Some(0)).map(|v| format!("{k}={}", show(v))))
            .unwrap_or_default();
        let detail = r.get("detail").or_else(|| field(r, "detail")).and_then(Value::as_str).unwrap_or("").to_ascii_lowercase();
        let lower = st.to_ascii_lowercase();
        if st == "panic" {
            // Build 85: with the file; an older record has only the line.
            let line = num(r, "src_line").or_else(|| num(r, "source_line")).map(|n| format!("{}line {n}", text(r, "src_file").map(|f| format!("{f}.rs ")).unwrap_or_default())).unwrap_or_default();
            out.push(((*r).clone(), "panic".into(), line));
        } else if text(r, "outcome") == Some("failed") {
            out.push(((*r).clone(), format!("{st} failed"), code));
        } else if BAD_WORDS.iter().any(|w| lower.contains(w)) || (st == "lifecycle" && BAD_WORDS.iter().any(|w| detail.contains(w))) {
            let what = if st == "lifecycle" { format!("lifecycle: {}", r.get("data").and_then(|d| d.get("detail")).and_then(Value::as_str).unwrap_or("")) } else { st.to_string() };
            out.push(((*r).clone(), what, code));
        }
        let key = (is_phone(r), r.get("pid").and_then(Value::as_u64).unwrap_or(0));
        let now = r.get("dropped").and_then(Value::as_u64).unwrap_or(0);
        let before = dropped.insert(key, now).unwrap_or(now);
        if now > before {
            out.push(((*r).clone(), "records lost".into(), format!("dropped +{}", now - before)));
        }
    }
    out
}

fn record_line(r: &Value, offset_min: i32) -> String {
    let mut parts = vec![clock(utc(r), offset_min), side(r).to_string(), stage(r).to_string()];
    let skip = ["schema", "component", "build", "utc_ms", "uptime_ms", "pid", "seq", "dropped", "operation", "stage"];
    let fields: Vec<(String, Value)> = if is_phone(r) {
        r.as_object().map(|o| o.iter().filter(|(k, _)| !skip.contains(&k.as_str())).map(|(k, v)| (k.clone(), v.clone())).collect()).unwrap_or_default()
    } else {
        let mut f: Vec<(String, Value)> = r.get("data").and_then(Value::as_object).map(|o| o.iter().map(|(k, v)| (k.clone(), v.clone())).collect()).unwrap_or_default();
        if let Some(d) = r.get("detail") { f.push(("detail".into(), d.clone())); }
        f
    };
    for (k, v) in fields {
        // The iPhone writes these with every event; their empty values say nothing.
        let empty = match k.as_str() {
            "bytes" | "total" => v.as_i64() == Some(-1),
            "item" | "code" | "elapsed_ms" => v.as_i64() == Some(0),
            _ => false,
        };
        if !empty {
            parts.push(format!("{k}={}", show(&v)));
        }
    }
    if let Some(o) = r.get("operation").and_then(Value::as_str).filter(|o| !o.is_empty()) {
        parts.push(format!("op={}", &o[..8.min(o.len())]));
    }
    parts.join(" ")
}

fn first_last(rows: &[Value], offset_min: i32) -> (String, String, usize) {
    let first = rows.iter().map(utc).min();
    let last = rows.iter().map(utc).max();
    let f = |t: Option<u64>| t.map(|t| date_time(t, offset_min)).unwrap_or_else(|| "none".into());
    (f(first), f(last), rows.len())
}


/// Build 83 (section 5, rules 1-3): formats durations concisely for the first page ("1 min 2 s", "30.3 s").
fn brief_duration(secs: f64) -> String {
    if !secs.is_finite() || secs < 0.0 {
        return "not recorded".into();
    }
    if secs >= 60.0 {
        let total = secs.round() as u64;
        let m = total / 60;
        let s = total % 60;
        if s == 0 { format!("{m} min") } else { format!("{m} min {s} s") }
    } else {
        format!("{secs:.1} s")
    }
}

pub(crate) fn op_id_of(r: &Value) -> Option<&str> {
    r.get("operation").and_then(Value::as_str).filter(|o| !o.is_empty())
}

fn bool_field(r: &Value, k: &str) -> Option<bool> {
    field(r, k).and_then(Value::as_bool)
}

fn is_copy_troubled(copy: &Value, all: &[&Value]) -> bool {
    if matches!(text(copy, "outcome"), Some("failed" | "cancelled")) {
        return true;
    }
    if num(copy, "waits").is_some_and(|w| w > 0.0) || num(copy, "max_wait_ms").is_some_and(|w| w >= 10_000.0) {
        return true;
    }
    if let Some(op) = op_id_of(copy) {
        for r in all {
            if op_id_of(r) == Some(op)
                && stage(r) == "incident"
                && matches!(text(r, "reason"), Some("stall_10s" | "error" | "cancelled"))
            {
                return true;
            }
        }
    }
    false
}

fn route_label(word: Option<&str>) -> &'static str {
    match word {
        Some("wifi") => "Wi-Fi",
        Some("away") => "Away",
        Some("usb") => "cable",
        Some("cable") => "cable",
        Some("smb") => "SMB",
        Some("sftp") => "SFTP",
        Some("local") => "on this device",
        _ => "not recorded",
    }
}

fn direction_label(kind: Option<&str>) -> &'static str {
    match kind {
        Some("to_pc") => "iPhone → PC",
        Some("to_iphone") => "PC → iPhone",
        Some("on_pc") => "PC → PC (on the PC)",
        Some("local") => "On the iPhone",
        _ => "Copy",
    }
}

/// Build 83 (section 5, rules 1 & 2): composes the first-page summary about ONE copy (the newest that
/// failed, was cancelled, or stood still in the last 30 minutes; else the newest copy).
/// Only names a cause when a number or explicit record proves it; otherwise "not known".
/// Missing numbers are "not recorded", never 0.
fn compose_first_page(input: &Input, all: &[&Value]) -> String {
    let cutoff = input.now_ms.saturating_sub(30 * 60 * 1000);
    let copies: Vec<&Value> = all
        .iter()
        .copied()
        .filter(|r| stage(r) == "transfer_timing" && !is_trial(r))
        .collect();

    let focus = copies
        .iter()
        .rev()
        .find(|c| utc(c) >= cutoff && is_copy_troubled(c, all))
        .or_else(|| copies.last())
        .copied();

    let has_phone_any = input.phone.is_some();
    let has_pc_any = !input.pc_rows.is_empty();

    let mut out = String::new();
    let Some(copy) = focus else {
        out.push_str("\nNo copy is recorded yet.\n");
        let missing_note = match (input.phone, input.phone_missing) {
            (None, Some(why)) => format!(" (iPhone: {why})"),
            (None, None) => " (iPhone: not connected)".into(),
            (Some(_), _) => String::new(),
        };
        out.push_str(&format!(
            "- **Evidence:** iPhone {}, PC {}{}.\n",
            if has_phone_any { "yes" } else { "no" },
            if has_pc_any { "yes" } else { "no" },
            missing_note
        ));
        return out;
    };

    let op = op_id_of(copy);
    let op_rows: Vec<&Value> = match op {
        Some(id) => all.iter().copied().filter(|r| op_id_of(r) == Some(id)).collect(),
        None => vec![copy],
    };
    let ev_phone = has_phone_any && (is_phone(copy) || op_rows.iter().any(|r| is_phone(r)));
    let ev_pc = has_pc_any && (!is_phone(copy) || op_rows.iter().any(|r| !is_phone(r)));

    let kind = text(copy, "kind");
    let outcome = text(copy, "outcome").unwrap_or("not recorded");
    let transport = text(copy, "transport").or_else(|| text(copy, "route_seq").and_then(|s| s.split('_').last()));
    let bytes = num(copy, "bytes");
    let total_ms = num(copy, "total_ms");
    let total_s = total_ms.map(|ms| ms / 1000.0);
    let speed_mbs = match (bytes, total_s) {
        (Some(b), Some(s)) if s > 0.0 => Some(b / 1_000_000.0 / s),
        _ => None,
    };

    let size_part = bytes.map(megabytes).unwrap_or_else(|| "size not recorded".into());
    let way_part = if kind == Some("on_pc") {
        "on the PC".to_string()
    } else {
        match transport {
            Some("wifi") => "over Wi-Fi".into(),
            Some("usb") => "over the cable".into(),
            Some("away") => "from outside (Away)".into(),
            Some("smb") => "over SMB".into(),
            Some("sftp") => "over SFTP".into(),
            Some("local") => "locally".into(),
            _ => "over an unrecorded way".into(),
        }
    };

    // Inspect operation records for factual causes.
    // Of the files that are through (added up, because they come one after the other) and of one that isn't.
    let (mut ended_write_ms, mut open_write_ms): (Option<f64>, Option<f64>) = (None, None);
    let (mut ended_bytes, mut open_bytes) = (0.0_f64, 0.0_f64);
    let mut lock_wait_ms: Option<f64> = None;
    let mut pc_net_kind: Option<&str> = None;
    let mut pc_link_mbps: Option<f64> = None;
    let mut piece_reasons: Vec<&str> = Vec::new();
    let mut has_pc_disk_err = false;
    let mut has_phone_disk_err = false;
    let mut has_body_ended = false;
    let mut has_trust_ended = false;
    let mut has_pc_refused_system = false;
    let mut has_pc_refused_name = false;
    let mut has_pc_refused_level = false;
    let mut has_pc_refused_403 = false;
    // Build 84: what kept the old file in its place.
    let mut old_file_stayed: Option<&str> = None;
    let mut has_pc_disk_full = false;
    let mut has_phone_disk_full = false;
    let mut has_checksum_mismatch = false;
    let mut has_bg_expired = false;
    // The PC no longer took this copy's mark: another run of the Companion or another shared folder.
    let mut has_mark_refused = false;

    for r in &op_rows {
        let from_phone = is_phone(r);
        let st = stage(r);
        let reason = text(r, "reason");
        let code_val = num(r, "code").map(|v| v as i64);
        let status = num(r, "status").map(|v| v as i64).or_else(|| code_val.filter(|c| (400..=599).contains(c)));
        let os_code = num(r, "os").map(|v| v as i64).or_else(|| code_val.filter(|c| matches!(c, 28 | 69 | 112 | 39 | 640)));
        if st == "pc_receive" || st == "pc_receive_end" {
            let (w, b) = (num(r, "write_ms"), num(r, "bytes").unwrap_or(0.0));
            if st == "pc_receive_end" {
                ended_bytes += b;
                if let Some(w) = w { ended_write_ms = Some(ended_write_ms.unwrap_or(0.0) + w); }
            } else {
                open_bytes = open_bytes.max(b);
                if let Some(w) = w { open_write_ms = Some(open_write_ms.map_or(w, |cur| cur.max(w))); }
            }
            if let Some(l) = num(r, "lock_wait_ms") {
                lock_wait_ms = Some(lock_wait_ms.map_or(l, |cur| cur.max(l)));
            }
        }
        if st == "pc_network" || (st == "incident" && !from_phone) {
            if let Some(k) = text(r, "kind") {
                pc_net_kind = Some(k);
            }
            if let Some(mbps) = num(r, "link_mbps").filter(|v| *v > 0.0) {
                pc_link_mbps = Some(mbps);
            }
        }
        if st == "piece_failed" || st == "piece_retry" {
            if let Some(rsn) = reason {
                if !piece_reasons.contains(&rsn) {
                    piece_reasons.push(rsn);
                }
            }
        }
        if reason == Some("disk") {
            if from_phone {
                has_phone_disk_err = true;
            } else {
                has_pc_disk_err = true;
            }
        }
        if reason == Some("body_ended") { has_body_ended = true; }
        // Build 83 (last points, #11): only 401 and `access_withdrawn` mean access ended;
        // other 403 responses follow the PC's reason word or fall back to "the PC refused it (403)".
        if st == "access_withdrawn" || reason == Some("access_withdrawn") || status == Some(401) {
            has_trust_ended = true;
        } else if matches!(reason, Some("level" | "rule_changed")) {
            // Build 87: its folders and levels in the PC's window.
            has_pc_refused_level = true;
        } else if reason == Some("old_open") {
            old_file_stayed = Some("a program on the PC had the old file open");
        } else if reason == Some("old_write_protected") {
            old_file_stayed = Some("the old file is write-protected on the PC");
        } else if status == Some(403) {
            if !from_phone {
                match reason {
                    Some("refused_by_system") => has_pc_refused_system = true,
                    Some("name") => has_pc_refused_name = true,
                    _ => has_pc_refused_403 = true,
                }
            } else {
                has_pc_refused_403 = true;
            }
        }
        // Build 83 (last points, #9): space errors belong to the side that wrote the row,
        // except HTTP 507 on the iPhone which is an answer from the PC.
        if from_phone {
            if status == Some(507) {
                has_pc_disk_full = true;
            } else if matches!(os_code, Some(28 | 69 | 640)) {
                has_phone_disk_full = true;
            }
        } else if reason == Some("disk_full") || status == Some(507) || matches!(os_code, Some(28 | 112 | 39)) {
            has_pc_disk_full = true;
        }
        if st == "checksum_mismatch" || reason == Some("checksum_mismatch") {
            has_checksum_mismatch = true;
        }
        if (!from_phone && st == "root_changed") || (from_phone && st == "piece_failed" && status == Some(409)) {
            has_mark_refused = true;
        }
        if st == "background_expired" || reason == Some("background_stopped") {
            has_bg_expired = true;
        }
    }

    let verified = bool_field(copy, "verified");
    let outcome_phrase = match outcome {
        "done" => {
            let dur = total_s.map(brief_duration).unwrap_or_else(|| "time not recorded".into());
            let ver = match verified {
                Some(true) => " The file is the same as the original.",
                Some(false) => " The file was not verified by checksum.",
                None => " Checksum verification: not recorded.",
            };
            format!("done in {dur}.{ver}")
        }
        "cancelled" => {
            let dur = total_s.map(brief_duration).unwrap_or_else(|| "time not recorded".into());
            if has_bg_expired {
                format!("stopped in the background after {dur}.")
            } else {
                format!("cancelled after {dur}.")
            }
        }
        "failed" => {
            let dur = total_s.map(brief_duration).unwrap_or_else(|| "time not recorded".into());
            format!("failed after {dur}.")
        }
        other => format!("{other}."),
    };

    out.push_str(&format!(
        "\n**{}, {} {}, {}**\n\n",
        direction_label(kind),
        size_part,
        way_part,
        outcome_phrase
    ));

    // Speed line + historical Wi-Fi / cable comparison from other copies.
    let mut wifi_rates: Vec<f64> = Vec::new();
    let mut cable_rates: Vec<f64> = Vec::new();
    let mut away_rates: Vec<f64> = Vec::new();
    let mut cable_fast = false;
    for c in &copies {
        if let (Some(b), Some(ms)) = (num(c, "bytes"), num(c, "total_ms")) {
            if b >= 1_000_000.0 && ms > 0.0 {
                let r = b / 1_000_000.0 / (ms / 1000.0);
                // A copy that changed its way says nothing about one of them.
                if text(c, "route_seq").is_some_and(|s| ["wifi", "usb", "away"].iter().filter(|w| s.contains(**w)).count() > 1) { continue; }
                cable_fast |= text(c, "transport") == Some("usb") && r >= 10.0;
                // Never both directions in one range: to the iPhone the cable is a third slower than to the PC.
                if text(c, "kind") != kind { continue; }
                match text(c, "transport") {
                    Some("wifi") => wifi_rates.push(r),
                    Some("usb") => cable_rates.push(r),
                    Some("away") => away_rates.push(r),
                    _ => {}
                }
            }
        }
    }
    let speed_str = speed_mbs.map(|r| format!("{r:.2} MB/s")).unwrap_or_else(|| "not recorded".into());
    let mut history_parts: Vec<String> = Vec::new();
    if !wifi_rates.is_empty() {
        let lo = wifi_rates.iter().copied().fold(f64::INFINITY, f64::min);
        let hi = wifi_rates.iter().copied().fold(0.0_f64, f64::max);
        history_parts.push(format!("over Wi-Fi {lo:.1} to {hi:.1}"));
    }
    if !cable_rates.is_empty() {
        let lo = cable_rates.iter().copied().fold(f64::INFINITY, f64::min);
        let hi = cable_rates.iter().copied().fold(0.0_f64, f64::max);
        history_parts.push(format!("over the cable {lo:.0} to {hi:.0}"));
    }
    if !away_rates.is_empty() {
        let lo = away_rates.iter().copied().fold(f64::INFINITY, f64::min);
        let hi = away_rates.iter().copied().fold(0.0_f64, f64::max);
        history_parts.push(format!("from outside {lo:.1} to {hi:.1}"));
    }
    if history_parts.is_empty() {
        out.push_str(&format!("- **Speed:** {speed_str}.\n"));
    } else {
        out.push_str(&format!("- **Speed:** {speed_str}. The last copies {}: {}.\n", direction_label(kind), history_parts.join(", ")));
    }

    // Where the time went (missing numbers -> "not recorded", never 0).
    let fmt_opt_s = |k: &str| num(copy, k).map(|v| format!("{:.1} s", v / 1000.0)).unwrap_or_else(|| "not recorded".into());
    let wait_s = num(copy, "max_wait_ms").map(|v| format!("{:.1} s", v / 1000.0)).unwrap_or_else(|| "not recorded".into());
    out.push_str(&format!(
        "- **Where the time went:** preparing {}, copying {}, {} {}. The longest wait for news was {}.{}\n",
        fmt_opt_s("prep_ms"),
        fmt_opt_s("xfer_ms"),
        // A copy that failed or was cancelled may never have come to the comparison.
        if outcome == "done" || num(copy, "final_ms").is_none() { "checking" } else { "after the last piece" },
        fmt_opt_s("final_ms"),
        wait_s,
        // Build 86: it stands nowhere else, so a copy looked as if it began late.
        num(copy, "answer_ms").filter(|v| *v > 0.0).map(|v| format!(" A question waited {:.1} s for an answer, which isn't counted.", v / 1000.0)).unwrap_or_default()
    ));

    // Sent again & Change of way.
    let sent_again = match num(copy, "retries") {
        None => "not recorded".to_string(),
        Some(r) if r <= 0.0 => "nothing".to_string(),
        Some(r) => {
            let n = r as u64;
            let rb = num(copy, "retry_bytes").filter(|v| *v > 0.0).map(|v| format!(" ({})", megabytes(v))).unwrap_or_default();
            let rsns = if piece_reasons.is_empty() { String::new() } else { format!(", reason: {}", piece_reasons.join(", ")) };
            format!("{n} {}{rb}{rsns}", if n == 1 { "piece" } else { "pieces" })
        }
    };
    let way_changes = match num(copy, "route_changes").or_else(|| num(copy, "switches")) {
        None => "not recorded".to_string(),
        Some(c) if c <= 0.0 => "none".to_string(),
        Some(c) => {
            let seq = text(copy, "route_seq").map(|s| format!(" ({s})")).unwrap_or_default();
            format!("{}{seq}", c as u64)
        }
    };
    out.push_str(&format!("- **Sent again:** {sent_again}. **Change of way:** {way_changes}.\n"));

    // The PC's network (never writes IP or Wi-Fi band).
    let pc_net_text = match (pc_net_kind, pc_link_mbps) {
        (Some(k), Some(mbps)) => format!("{}, {:.0} Mbit/s", route_label(Some(k)), mbps),
        (Some(k), None) => format!("{}, link speed not recorded", route_label(Some(k))),
        (None, _) => "not recorded".into(),
    };
    out.push_str(&format!("- **The PC's network:** {pc_net_text}.\n"));

    // Cause / Not a cause / Not known — strictly evidence-backed!
    let xfer_ms = num(copy, "xfer_ms").or(total_ms);
    // Build 83 (repair 2.1): judge the PC's disk ONLY by write time (lock wait sums across parallel streams).
    let _ = lock_wait_ms;
    let disk_write_ms = match (ended_write_ms, open_write_ms) {
        (Some(a), Some(b)) => Some(a.max(b)),
        (a, b) => a.or(b),
    };
    // Small files arrive in one piece, and nobody measures their writing. Without nearly all bytes, the disk isn't cleared.
    let disk_measured = bytes.is_some_and(|b| ended_bytes.max(open_bytes) >= 0.9 * b);
    let slow_disk = match (disk_write_ms, xfer_ms) {
        (Some(w), Some(x)) if x > 0.0 && w >= 1000.0 && (w / x) >= 0.30 => true,
        _ => false,
    };
    let fast_disk = match (disk_write_ms, xfer_ms) {
        (Some(w), Some(x)) if x > 0.0 && disk_measured && !slow_disk && !has_pc_disk_err && !has_pc_disk_full => (w / x) <= 0.15,
        _ => false,
    };
    let retries_n = num(copy, "retries").unwrap_or(0.0) as u64;

    let mut causes: Vec<String> = Vec::new();
    let mut not_causes: Vec<String> = Vec::new();
    let mut not_known: Vec<String> = Vec::new();

    if has_bg_expired {
        causes.push("the app was in the background and iOS ended its background time".into());
    }
    if has_mark_refused && outcome == "failed" {
        let end = utc(copy);
        let begin = end.saturating_sub(total_ms.unwrap_or(0.0) as u64);
        let restarted = all.iter().any(|r| {
            !is_phone(r) && stage(r) == "lifecycle" && (begin..=end).contains(&utc(r)) && text(r, "detail").is_some_and(|d| d.starts_with("start v"))
        });
        causes.push(if restarted {
            "NewExplorer Companion was closed or started again on the PC during the copy".into()
        } else {
            "the shared folder or NewExplorer Companion on the PC changed during the copy".into()
        });
    }
    if has_trust_ended {
        causes.push("this iPhone's access to the PC ended".into());
    }
    if has_pc_refused_system {
        causes.push("Windows didn't allow it in that folder".into());
    }
    if has_pc_refused_name {
        causes.push("the name has a character that Windows doesn't allow".into());
    }
    if has_pc_refused_level {
        causes.push("this device may not do that in this folder of the PC".into());
    }
    causes.extend(old_file_stayed.map(String::from));
    if has_pc_refused_403 && !has_trust_ended && !has_pc_refused_system && !has_pc_refused_name && !has_pc_refused_level && old_file_stayed.is_none() {
        causes.push("the PC refused it (403)".into());
    }
    if has_pc_disk_full {
        causes.push("not enough space on the PC's disk".into());
    }
    if has_phone_disk_full {
        causes.push(if kind == Some("to_iphone") {
            "not enough space on the iPhone".into()
        } else {
            "not enough space at the destination".into()
        });
    }
    if has_checksum_mismatch {
        causes.push("the copy didn't match the original (checksum mismatch)".into());
    }
    if has_pc_disk_err {
        causes.push("disk write error on the PC".into());
    }
    if has_phone_disk_err && !has_phone_disk_full {
        causes.push("the iPhone couldn't save the file".into());
    }
    if slow_disk {
        let w = disk_write_ms.unwrap_or(0.0) / 1000.0;
        causes.push(format!("slow disk on the PC ({w:.1} s of writing)"));
    }
    if outcome == "cancelled" && !has_bg_expired {
        causes.push("cancelled by the user".into());
    }
    if outcome == "done" && retries_n > 0 && (has_body_ended || piece_reasons.contains(&"route_lost") || piece_reasons.contains(&"timed_out")) {
        causes.push("connection dropped partway and resumed cleanly".into());
    }

    // Slow Wi-Fi path is only named when disk wasn't slow and measured Wi-Fi speed is low (< 5 MB/s) with fast disk or faster cable history.
    // Build 84: below 1 MB the time is mostly questions and answers, so it says nothing about the way.
    if causes.is_empty() && outcome == "done" && transport == Some("wifi") && !slow_disk && bytes.is_some_and(|b| b >= 1_000_000.0) {
        if let Some(r) = speed_mbs {
            if r < 5.0 && (fast_disk || cable_fast) {
                causes.push(format!("slow Wi-Fi path ({r:.2} MB/s)"));
                not_known.push("which half of the Wi-Fi was slow".into());
            }
        }
    }

    if fast_disk {
        if let Some(w) = disk_write_ms {
            not_causes.push(format!("the PC's disk, {:.1} s of writing", w / 1000.0));
        }
    } else if outcome == "cancelled" && has_body_ended && !has_pc_disk_err && !has_pc_disk_full {
        not_causes.push("the PC's disk (the ended transfers followed Cancel)".into());
    }

    if causes.is_empty() && outcome == "failed" {
        not_known.push("the cause of the failure (not enough evidence in the records)".into());
    }
    if disk_write_ms.is_none() && kind == Some("to_pc") {
        not_known.push("the PC's disk write time (not recorded)".into());
    }

    let has_problem = outcome != "done"
        || retries_n > 0
        || num(copy, "max_wait_ms").is_some_and(|w| w >= 10_000.0)
        || !piece_reasons.is_empty();

    if !causes.is_empty() {
        out.push_str(&format!("- **Cause:** {}.\n", causes.join("; ")));
    }
    if !not_causes.is_empty() {
        out.push_str(&format!("- **Not a cause:** {}.\n", not_causes.join("; ")));
    }
    if !not_known.is_empty() {
        out.push_str(&format!("- **Not known:** {}.\n", not_known.join("; ")));
    } else if causes.is_empty() && has_problem {
        out.push_str("- **Not known:** cause not known.\n");
    }

    let missing_note = match (input.phone, input.phone_missing) {
        (None, Some(why)) => format!(" (iPhone: {why})"),
        (None, None) => " (iPhone: not connected)".into(),
        (Some(_), _) => String::new(),
    };
    out.push_str(&format!(
        "- **Evidence:** iPhone {}, PC {}{}.\n",
        if ev_phone { "yes" } else { "no" },
        if ev_pc { "yes" } else { "no" },
        missing_note
    ));
    out
}

/// Build 83 (section 5, rule 3): collapses identical problems into one row with count, first time, and last time.
struct ProblemGroup {
    count: usize,
    first_utc: u64,
    last_utc: u64,
    side: String,
    /// Build 85: each version for itself.
    build: String,
    what: String,
    code: String,
}

fn grouped_problems(rows: &[&Value]) -> Vec<ProblemGroup> {
    let raw = problems(rows);
    let mut map: std::collections::HashMap<(String, String, String, String), ProblemGroup> = std::collections::HashMap::new();
    for (r, what, code) in raw {
        let t = utc(&r);
        let s = side(&r).to_string();
        let build = r.get("build").and_then(Value::as_str).unwrap_or("-").to_string();
        let key = (s.clone(), build.clone(), what.clone(), code.clone());
        map.entry(key)
            .and_modify(|g| {
                g.count += 1;
                if t < g.first_utc { g.first_utc = t; }
                if t > g.last_utc { g.last_utc = t; }
            })
            .or_insert(ProblemGroup { count: 1, first_utc: t, last_utc: t, side: s, build, what, code });
    }
    let mut groups: Vec<ProblemGroup> = map.into_values().collect();
    groups.sort_by(|a, b| b.last_utc.cmp(&a.last_utc).then_with(|| b.count.cmp(&a.count)));
    groups
}

/// The report's text and the file with every record, from both sides, by time.
/// Build 86: how Away stands on this PC, from its last record, and what Dynu said last. None: it was never opened.
fn away_text(rows: &[Value], off: i32) -> Option<String> {
    let last = |st: &str| rows.iter().rev().find(|r| stage(r) == st);
    let r = last("away")?;
    let at: String = clock(utc(r), off).chars().take(8).collect();
    let always = if r["data"]["always"] == json!(true) { ", always" } else { "" };
    let mut out = match (text(r, "state"), text(r, "reason")) {
        (Some("open"), Some("restart")) => format!("open again since a restart, {at}{always}"),
        (Some("open"), _) => format!("open since {at}{always}"),
        (_, Some("time")) => format!("closed by itself, {at}"),
        (_, Some("over_while_off")) => format!("already closed when the Companion started at {at}, because its time had run out while it was off"),
        (_, Some("by_hand") | None) => format!("closed, {at}"),
        (_, Some(why)) => format!("stays closed, {at}: {}", why.replace('_', " ")),
    };
    if let Some(said) = last("away_name").and_then(|r| text(r, "outcome")) { out.push_str(&format!(" · name at Dynu: {}", said.replace('_', " "))); }
    Some(out)
}

/// Build 86: why the Companion ended the last time, and when. The next one tells it when the one before could say nothing.
fn end_text(rows: &[Value], off: i32) -> Option<String> {
    let r = rows.iter().rev().find(|r| stage(r) == "engine_end")?;
    let words = crate::ending::words(text(r, "reason").unwrap_or(""));
    Some(match num(r, "since") {
        Some(since) => format!("between {} and {}, {words}", date_time(since as u64, off), date_time(utc(r), off)),
        None => format!("{}, {words}", date_time(utc(r), off)),
    })
}

pub fn compose(input: &Input) -> (String, String) {
    let off = input.offset_min;
    let mut all: Vec<&Value> = input.pc_rows.iter().chain(input.phone.iter().flat_map(|p| p.rows.iter())).collect();
    all.sort_by_key(|r| (utc(r), is_phone(r), r.get("seq").and_then(Value::as_u64).unwrap_or(0)));
    let mut records = String::new();
    for r in &all {
        records.push_str(&r.to_string());
        records.push('\n');
    }

    let mut head = String::new();
    // 1. Title.
    head.push_str("# NewExplorer report\n\n");
    head.push_str(&format!(
        "Made {} ({}), asked {}.\n",
        date_time(input.now_ms, off),
        offset_text(off),
        match input.asker { Asker::Pc => "in NewExplorer Companion on the PC", Asker::Iphone => "in NewExplorer on the iPhone" }
    ));
    // 1a. Build 85: what went wrong comes first.
    head.push_str(&crate::wrong::section(input, &all));
    // 1b. Build 83 (section 5): then one copy + Evidence line.
    head.push_str("\n## The last copy\n");
    head.push_str(&compose_first_page(input, &all));
    head.push_str(&crate::wrong::changes(input, &all));

    // 2. The table.
    let s = input.phone.map(|p| &p.summary);
    let ps = |k: &str| s.and_then(|s| s.get(k)).cloned();
    let pt = |k: &str| ps(k).and_then(|v| v.as_str().map(str::to_string));
    let pn = |k: &str| ps(k).and_then(|v| v.as_i64());
    let pb = |k: &str| ps(k).and_then(|v| v.as_bool());
    let dash = || "-".to_string();
    let phone_rows = input.phone.map(|p| p.rows.as_slice()).unwrap_or(&[]);
    let (pf, pl, pc_count) = first_last(input.pc_rows, off);
    let (ff, fl, phone_count) = first_last(phone_rows, off);
    let phone_present = input.phone.is_some();
    let or = |present: bool, v: Option<String>| if present { v.unwrap_or_else(|| "not known".into()) } else { dash() };
    let list = |k: &str| ps(k).and_then(|v| v.as_array().map(|a| a.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(" + "))).filter(|t| !t.is_empty());
    let mut table = vec![
        ("App version", or(phone_present, pt("app_version").map(|v| match pt("app_build") { Some(b) => format!("{v} ({b})"), None => v })), input.pc.version.clone()),
        ("System", or(phone_present, pt("system").map(|v| match pt("model") { Some(m) => format!("{v} · {m}"), None => v })), input.pc.system.clone()),
        ("Battery", or(phone_present, pn("battery_percent").map(|n| {
            let state = pt("battery_state").unwrap_or_default();
            let low = if pb("low_power") == Some(true) { " · Low Power Mode" } else { "" };
            if n < 0 { format!("not known{low}") } else { format!("{n} % · {state}{low}") }
        })), input.pc.battery.clone()),
        ("Heat", or(phone_present, pt("thermal_state")), "not known".to_string()),
        ("Free space", or(phone_present, pn("free_bytes").filter(|n| *n >= 0).map(|n| megabytes(n as f64))), input.pc.free_bytes.map(|n| megabytes(n as f64)).unwrap_or_else(|| "not known".into())),
        ("Connection", or(phone_present, Some({
            let mut c = list("routes").unwrap_or_else(|| "none".into());
            if pb("usb_cable") == Some(true) { c.push_str(" · cable ready"); }
            if pb("wifi_link") == Some(true) { c.push_str(" · Wi-Fi link ready"); }
            c
        })), input.pc.connection.clone()),
    ];
    // Build 86: only where Away was used.
    let away = away_text(input.pc_rows, off);
    if away.is_some() || pt("away").is_some() {
        table.push(("Away", or(phone_present, pt("away").map(|w| w.replace('_', " "))), away.unwrap_or_else(|| "not used".into())));
    }
    if let Some(end) = end_text(input.pc_rows, off) { table.push(("The Companion ended last", dash(), end)); }
    // Build 83 (last points, #6): Advanced switch is gone; keep the row only when an older app still reports it "on".
    if pb("advanced") == Some(true) || input.pc.advanced {
        table.push((
            "Advanced",
            or(phone_present, pb("advanced").map(|a| if a { format!("on · {} saved settings", pn("saved_settings").unwrap_or(0)) } else { "off".into() })),
            if input.pc.advanced { format!("on · {} saved settings", input.pc.saved_settings) } else { "off".into() },
        ));
    }
    table.extend([
        ("First record", if phone_present { ff } else { dash() }, pf),
        ("Last record", if phone_present { fl } else { dash() }, pl),
        ("Records", if phone_present { format!("{phone_count}{}", pn("records_left_out").filter(|n| *n > 0).map(|n| format!(" ({n} older left out)")).unwrap_or_default()) } else { dash() }, pc_count.to_string()),
        ("Crash reports", if phone_present { pn("crash_reports").map(|n| if n > 0 { format!("{n} kept, of all versions") } else { "0".into() }).unwrap_or_else(|| "not known".into()) } else { dash() }, "-".into()),
    ]);
    head.push_str("\n| | iPhone | PC |\n| --- | --- | --- |\n");
    for (name, phone, pc) in table {
        head.push_str(&format!("| {name} | {} | {} |\n", cell(&phone), cell(&pc)));
    }

    // 3. Copies.
    // Build 80 (R1-04): a test's copies are in Tests, not here.
    let copies: Vec<&&Value> = all.iter().rev().filter(|r| stage(r) == "transfer_timing" && !is_trial(r)).collect();
    head.push_str(&format!("\n## Copies, newest first\n\n{} found{}. MB is 1,000,000 bytes.\n", copies.len(), if copies.len() > COPIES { format!(", the newest {COPIES} shown") } else { String::new() }));
    if !copies.is_empty() {
        head.push_str("\n| Time | Started on | Direction | Result | Size | Seconds | MB/s | Route history | Files | Sent again | Waits | Setting used | Operation |\n| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n");
        for r in copies.iter().take(COPIES) {
            let bytes = num(r, "bytes").unwrap_or(0.0);
            let secs = num(r, "total_ms").unwrap_or(0.0) / 1000.0;
            let speed = if secs > 0.0 { format!("{:.2}", bytes / 1_000_000.0 / secs) } else { "-".into() };
            let setting = format!(
                "{} · {} × {}",
                text(r, "profile").unwrap_or("default"),
                num(r, "chunk_eff").map(|c| format!("{} MiB", c / 1_048_576.0)).unwrap_or_else(|| "-".into()),
                num(r, "workers_eff").map(|w| w.to_string()).unwrap_or_else(|| "-".into())
            );
            let n = |k: &str| num(r, k).map(|v| v.to_string()).unwrap_or_else(|| "-".into());
            head.push_str(&format!(
                "| {} | {} | {} | {} | {} | {:.1} | {} | {} | {} | {} | {} | {} | {} |\n",
                clock(utc(r), off), text(r, "initiator").unwrap_or(side(r)), text(r, "kind").unwrap_or("-"), text(r, "outcome").unwrap_or("-"),
                megabytes(bytes), secs, speed, text(r, "route_seq").or_else(|| text(r, "transport")).unwrap_or("-"),
                n("files"), n("retries"), n("waits"), cell(&setting), op_short(r)
            ));
        }
    }

    // 5. Tests. Build 80 (R1-04): one row for each test copy, so one search can't hide the runs before it.
    let runs: Vec<&&Value> = all.iter().rev().filter(|r| stage(r) == "transfer_timing" && is_trial(r)).collect();
    head.push_str(&format!("\n## Tests, newest first\n\n{} test runs found{}. MB is 1,000,000 bytes.\n", runs.len(), if runs.len() > TESTS { format!(", the newest {TESTS} shown") } else { String::new() }));
    if !runs.is_empty() {
        head.push_str("\n| Time | Side | Test files | Setting | Result | Size | Seconds | MB/s | Sent again | Waits | Route history | Operation |\n| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |\n");
        for r in runs.iter().take(TESTS) {
            let bytes = num(r, "bytes").unwrap_or(0.0);
            let secs = num(r, "total_ms").unwrap_or(0.0) / 1000.0;
            let speed = if secs > 0.0 { format!("{:.2}", bytes / 1_000_000.0 / secs) } else { "-".into() };
            let setting = if field(r, "adaptive").and_then(Value::as_bool) == Some(true) {
                "adaptive".to_string()
            } else {
                setting_text(num(r, "chunk_eff").unwrap_or(0.0) as u64, num(r, "workers_eff").unwrap_or(0.0) as u64)
            };
            let n = |k: &str| num(r, k).map(|v| v.to_string()).unwrap_or_else(|| "-".into());
            head.push_str(&format!(
                "| {} | {} | {} | {} | {} | {} | {:.1} | {} | {} | {} | {} | {} |\n",
                clock(utc(r), off), side(r), text(r, "workload").unwrap_or("-"), cell(&setting), text(r, "outcome").unwrap_or("-"),
                megabytes(bytes), secs, speed, n("retries"), n("waits"), text(r, "route_seq").or_else(|| text(r, "transport")).unwrap_or("-"), op_short(r)
            ));
        }
    }
    match all.iter().enumerate().rev().find(|(_, r)| stage(r) == "optimize_end") {
        Some((at, r)) => {
            // The iPhone keeps numbers only: its code and the speed in bytes per second (TransferTesting.swift endCode).
            let (reason, kbs) = if is_phone(r) {
                (phone_end_word(num(r, "code")), num(r, "bytes").filter(|b| *b > 0.0).map(|b| b / 1000.0))
            } else {
                (text(r, "reason").unwrap_or("ended"), num(r, "speed_kbs"))
            };
            let chosen = if reason != "recommend" {
                None
            } else if is_phone(r) {
                // The iPhone writes the setting in an `optimize_choice` record right before its `optimize_end`.
                all[..at].iter().rev().find(|c| is_phone(c) && stage(c) == "optimize_choice").map(|c| {
                    if num(c, "code") == Some(1.0) { "adaptive".to_string() } else { setting_text(num(c, "bytes").unwrap_or(0.0) as u64, num(c, "item").unwrap_or(0.0) as u64) }
                })
            } else if field(r, "adaptive").and_then(Value::as_bool) == Some(true) {
                Some("adaptive".to_string())
            } else {
                num(r, "chunk").map(|c| setting_text(c as u64, num(r, "workers").unwrap_or(0.0) as u64))
            };
            head.push_str(&format!("\nLast search: {} on the {}{}{}.\n", reason, side(r),
                kbs.map(|k| format!(", measured {:.2} MB/s", k / 1000.0)).unwrap_or_default(),
                chosen.map(|c| format!(": {c}")).unwrap_or_default()))
        }
        None => head.push_str("\nNo search for the best setting ended in these records.\n"),
    }

    // 5b. Build 83 (section 5, rule 3): older problems at the end, equal ones in one row with count, first and last time.
    let groups = grouped_problems(&all);
    let total_problems: usize = groups.iter().map(|g| g.count).sum();
    head.push_str(&format!(
        "\n## Older problems, newest first\n\n{} found in {} group{}{}.\n",
        total_problems,
        groups.len(),
        if groups.len() == 1 { "" } else { "s" },
        if groups.len() > PROBLEMS { format!(", the newest {PROBLEMS} shown") } else { String::new() }
    ));
    if !groups.is_empty() {
        head.push_str("\n| Count | First | Last | Side | Version | What | Code or reason |\n| --- | --- | --- | --- | --- | --- | --- |\n");
        for g in groups.iter().take(PROBLEMS) {
            head.push_str(&format!(
                "| {} | {} | {} | {} | {} | {} | {} |\n",
                g.count,
                date_time(g.first_utc, off),
                date_time(g.last_utc, off),
                g.side,
                g.build,
                cell(&g.what),
                cell(&g.code)
            ));
        }
    }

    // 7. For the model reading this.
    let tail = format!(
        "\n## For the model reading this\n\nTimes are local ({}). The same operation number on both sides is the same copy. {} Repository: {REPOSITORY}. Build: {}.\n",
        offset_text(off),
        match input.records_file {
            Some(name) => format!("Every record of both sides, one JSON object on each line by time, is in `{name}` in the same folder."),
            None => format!("This report has no records file, because {PER_DAY} were already written today."),
        },
        input.pc.version
    );

    // 6. Last records, up to 400 from each side, merged by time; the oldest go first when the text is too long.
    let mut phone_left = LAST_RECORDS;
    let mut pc_left = LAST_RECORDS;
    let mut last: Vec<String> = Vec::new();
    for r in all.iter().rev() {
        let left = if is_phone(r) { &mut phone_left } else { &mut pc_left };
        if *left == 0 {
            continue;
        }
        *left -= 1;
        last.push(record_line(r, off));
    }
    last.reverse();
    let title = "\n## Last records\n\n```\n";
    let close = "```\n";
    let fixed = head.len() + title.len() + close.len() + tail.len();
    let mut size: usize = last.iter().map(|l| l.len() + 1).sum();
    let mut start = 0;
    while fixed + size > MAX_TEXT && start < last.len() {
        size -= last[start].len() + 1;
        start += 1;
    }
    let mut md = head;
    md.push_str(title);
    for l in &last[start..] {
        md.push_str(l);
        md.push('\n');
    }
    md.push_str(close);
    md.push_str(&tail);
    if md.len() > MAX_TEXT {
        let mut cut = MAX_TEXT;
        while !md.is_char_boundary(cut) {
            cut -= 1;
        }
        md.truncate(cut);
    }
    (md, records)
}

// MARK: - The files

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum WriteError {
    FolderMissing,
    /// Build 80 (R1-03): a LATEST-REPORT.md that NewExplorer didn't make is in the way.
    NameTaken,
    Full,
    Failed,
}

impl WriteError {
    pub fn word(self) -> &'static str {
        match self {
            WriteError::FolderMissing => "folder_missing",
            WriteError::NameTaken => "name_taken",
            WriteError::Full | WriteError::Failed => "write_failed",
        }
    }
    pub fn code(self) -> u16 {
        match self {
            WriteError::FolderMissing | WriteError::NameTaken => 409,
            WriteError::Full => 507,
            WriteError::Failed => 500,
        }
    }
}

fn failed(e: io::Error) -> WriteError {
    if e.kind() == io::ErrorKind::StorageFull { WriteError::Full } else { WriteError::Failed }
}

/// Writes the report into `<folder>/Reports/`: the dated pair first, each through a temporary file and a rename,
/// then `LATEST-REPORT.md`, overwritten in place so that it stays the same file in Google Drive. After `PER_DAY`
/// pairs in one day only the latest is written. The chosen folder is never created; nothing else is touched.
/// Returns whether a dated pair was written.
/// Build 80 (R1-04): where a report goes, chosen before its text is made, so that the text can name its records file.
#[derive(Debug, PartialEq)]
pub struct Plan {
    dir: PathBuf,
    /// The dated pair's name, or None when the 30 pairs of the day are used up.
    pub name: Option<String>,
}

impl Plan {
    pub fn records_file(&self) -> Option<String> {
        self.name.as_ref().map(|n| format!("{n}-records.txt"))
    }
}

/// Checks the folder and LATEST-REPORT.md and chooses the dated pair's name. Writes nothing but the Reports subfolder.
pub fn plan_files(folder: &Path, stem: &str) -> Result<Plan, WriteError> {
    if !folder.is_dir() {
        return Err(WriteError::FolderMissing);
    }
    let dir = folder.join(SUBFOLDER);
    match fs::create_dir(&dir) {
        Ok(()) => {}
        Err(e) if e.kind() == io::ErrorKind::AlreadyExists && dir.is_dir() => {}
        Err(e) => return Err(failed(e)),
    }
    // Build 80 (R1-03): only an own LATEST-REPORT.md is overwritten, and that is known before anything is written.
    if !own_latest(&dir.join(LATEST)) {
        return Err(WriteError::NameTaken);
    }
    // `NewExplorer-report-YYYYMMDD-`
    let day = &stem[..stem.len() - 6];
    let today = fs::read_dir(&dir)
        .map_err(failed)?
        .filter_map(|e| e.ok()?.file_name().into_string().ok())
        .filter(|n| n.starts_with(day) && n.ends_with(".md"))
        .count();
    let name = (today < PER_DAY).then(|| {
        let mut name = stem.to_string();
        let mut n = 1;
        while dir.join(format!("{name}.md")).exists() || dir.join(format!("{name}-records.txt")).exists() {
            n += 1;
            name = format!("{stem}-{n}");
        }
        name
    });
    Ok(Plan { dir, name })
}

/// Writes the planned files: the dated pair first, then LATEST-REPORT.md in place. True when a dated pair was written.
/// Build 86: when a later one of the three can't be written, the pair goes again. The report counts as not saved, and comes again whole.
pub fn write_planned(plan: &Plan, md: &str, records: &str) -> Result<bool, WriteError> {
    let latest = || overwrite_latest(&plan.dir.join(LATEST), md.as_bytes());
    let Some(name) = &plan.name else { return latest().map(|_| false) };
    let (text, rows) = (plan.dir.join(format!("{name}.md")), plan.dir.join(format!("{name}-records.txt")));
    write_through(&text, md.as_bytes()).map_err(failed)?;
    let done = write_through(&rows, records.as_bytes()).map_err(failed).and_then(|_| {
        latest().inspect_err(|_| { let _ = fs::remove_file(&rows); })
    });
    if done.is_err() {
        let _ = fs::remove_file(&text);
    }
    done.map(|_| true)
}

/// Plans and writes in one step, for the tests that don't look at the text.
#[cfg(test)]
pub fn write_files(folder: &Path, stem: &str, md: &str, records: &str) -> Result<bool, WriteError> {
    write_planned(&plan_files(folder, stem)?, md, records)
}

/// The start of every report, and of every LATEST-REPORT.md that NewExplorer made.
const REPORT_START: &[u8] = b"# NewExplorer report";

/// Whether the file's first bytes are empty or the start of a report.
fn starts_own(f: &mut fs::File) -> io::Result<bool> {
    use std::io::{Read, Seek};
    f.seek(io::SeekFrom::Start(0))?;
    let mut head = Vec::with_capacity(REPORT_START.len());
    Read::by_ref(f).take(REPORT_START.len() as u64).read_to_end(&mut head)?;
    Ok(head.is_empty() || head == REPORT_START)
}

/// Build 80 (R1-03): LATEST-REPORT.md is missing, empty, or a regular file (no link) that starts like a report.
fn own_latest(latest: &Path) -> bool {
    match fs::symlink_metadata(latest) {
        Err(e) => e.kind() == io::ErrorKind::NotFound,
        Ok(m) if !m.file_type().is_file() || reparse_point(&m) => false,
        Ok(_) => fs::File::open(latest).and_then(|mut f| starts_own(&mut f)).unwrap_or(false),
    }
}

#[cfg(windows)]
fn reparse_point(m: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    m.file_attributes() & 0x400 != 0
}

#[cfg(not(windows))]
fn reparse_point(_: &fs::Metadata) -> bool {
    false
}

/// Build 80 (R1-03): writes LATEST-REPORT.md in place, so that it stays the same file in Google Drive: opened without
/// truncation, its start checked again on the same handle, and only then cut to 0 and written.
fn overwrite_latest(latest: &Path, md: &[u8]) -> Result<(), WriteError> {
    use std::io::Seek;
    let mut f = fs::OpenOptions::new().read(true).write(true).create(true).open(latest).map_err(failed)?;
    let same = crate::file_id::file_identity(&f).is_some_and(|id| crate::file_id::is_at(latest, &id));
    if !same || !starts_own(&mut f).map_err(failed)? {
        return Err(WriteError::NameTaken);
    }
    (|| {
        f.set_len(0)?;
        f.seek(io::SeekFrom::Start(0))?;
        f.write_all(md)?;
        f.sync_all()
    })()
    .map_err(failed)
}

fn now_ms() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64
}

/// Makes and writes one report. The answer has numbers and fixed words only, never the folder's path.
pub fn make(asker: Asker, connection: &str, phone: Result<PhonePart, &str>, store: &Store) -> (u16, Value) {
    make_at(asker, &pc_facts(connection), &pc_rows(), phone, store, now_ms(), os::utc_offset_min())
}

fn make_at(asker: Asker, pc: &PcFacts, pc_rows: &[Value], phone: Result<PhonePart, &str>, store: &Store, now: u64, offset_min: i32) -> (u16, Value) {
    let from = if asker == Asker::Pc { "pc" } else { "iphone" };
    let Some(folder) = store.folder() else {
        store.note(from, "no_folder", now);
        return (409, json!({ "error": "no_folder" }));
    };
    let (phone, missing) = match &phone {
        Ok(p) => (Some(p), None),
        Err(why) => (None, Some(*why)),
    };
    let phone_records = phone.map(|p| p.rows.len()).unwrap_or(0);
    let written = plan_files(&folder, &stem(now, offset_min)).and_then(|plan| {
        let records_file = plan.records_file();
        let (md, records) = compose(&Input { now_ms: now, offset_min, asker, pc, pc_rows, phone, phone_missing: missing, records_file: records_file.as_deref() });
        write_planned(&plan, &md, &records).map(|dated| (dated, md.len()))
    });
    match written {
        Ok((dated, md_len)) => {
            let result = if phone.is_some() { "saved" } else { "pc_only" };
            store.note(from, result, now);
            crate::nxlog::event("report_written", "", json!({
                "outcome": "done", "kind": result, "pc_records": pc_rows.len(), "iphone_records": phone_records,
                "bytes": md_len, "dated": dated,
            }));
            (200, json!({ "ok": true, "pc_records": pc_rows.len(), "iphone_records": phone_records, "bytes": md_len, "dated": dated, "pc_only": phone.is_none() }))
        }
        Err(e) => {
            store.note(from, e.word(), now);
            crate::nxlog::event("report_written", "", json!({ "outcome": "failed", "reason": e.word(), "status": e.code() }));
            (e.code(), json!({ "error": e.word() }))
        }
    }
}

/// The words of the report, as before Build 84. What starts on this PC itself is no iPhone's connection.
fn connection_word(road: Road) -> &'static str {
    match road {
        Road::Cable => "usb",
        Road::Network => "wifi",
        Road::ThisPc | Road::Away => "none",
    }
}

/// `POST /_nx/v1/diagnostics/report`, from the iPhone: its records and summary, then this PC's own.
/// `road` is the way that it came: the report names the iPhone's connection by it. Build 86: `number` is the one of the tap.
pub fn from_phone(body: &[u8], number: Option<&str>, road: Road) -> (u16, Value) {
    once(number, &TURNS, store(), UNTIL_WRITTEN, || {
        let Some(phone) = parse_phone_body(body) else {
            return (400, json!({ "error": "bad_report" }));
        };
        make(Asker::Iphone, connection_word(road), Ok(phone), store())
    })
}

/// Build 86: one tap is one report. When the answer to it was lost, the iPhone sends it again with the same number. One that is saved already
/// is confirmed, and one that is still being written is waited for.
fn once(number: Option<&str>, turns: &Turns, store: &Store, most: Duration, write: impl FnOnce() -> (u16, Value)) -> (u16, Value) {
    let confirmed = || number.is_some_and(|n| store.has(n)).then(|| {
        crate::nxlog::event("report_written", "", json!({ "outcome": "done", "kind": "known_again" }));
        (200, json!({ "ok": true, "again": true }))
    });
    let began = Instant::now();
    let _turn = loop {
        if let Some(answer) = confirmed() { return answer; }
        if let Some(turn) = turns.take(Instant::now(), number) { break turn; }
        if !turns.writes(number) || began.elapsed() >= most {
            return (429, json!({ "error": "too_soon" }));
        }
        std::thread::sleep(Duration::from_millis(50));
    };
    // It can have been saved between the look and the turn.
    if let Some(answer) = confirmed() { return answer; }
    let answer = write();
    if let (200, Some(number)) = (answer.0, number) { store.remember(number); }
    answer
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp() -> PathBuf {
        let d = std::env::temp_dir().join(format!("nx-report-{}", crate::crypto::generate_hex_id().unwrap()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn pc_row(stage: &str, ms: u64, seq: u64, data: Value) -> Value {
        json!({ "schema": 72, "component": "engine", "build": "2.0.80", "utc_ms": ms, "uptime_ms": 5, "pid": 7, "seq": seq, "dropped": 0, "operation": "", "stage": stage, "data": data })
    }

    fn phone_line(stage: &str, ms: u64, seq: u64, extra: Value) -> String {
        let mut v = json!({ "schema": 72, "component": "iphone", "build": "2.0.80", "utc_ms": ms, "uptime_ms": 9, "pid": 3, "seq": seq, "dropped": 0, "operation": "a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4", "stage": stage });
        for (k, x) in extra.as_object().unwrap() { v[k] = x.clone(); }
        v.to_string()
    }

    fn summary() -> Value {
        json!({ "kind": "nx_report_summary", "schema": 80, "created_utc_ms": 1, "app_version": "2.0.80", "app_build": "80",
                "system": "iOS 27.2.1", "model": "iPhone18,2", "battery_percent": 81, "battery_state": "charging", "thermal_state": "nominal",
                "low_power": false, "free_bytes": 12_000_000_000u64, "routes": ["usb"], "usb_cable": true, "wifi_link": false,
                "pc_browsing": false, "companion_versions": ["2.0.80"], "advanced": false, "saved_settings": 0, "crash_reports": 2, "records": 3 })
    }

    fn pc() -> PcFacts {
        PcFacts { version: "2.0.80".into(), system: "Windows build 26200".into(), battery: "no battery".into(), free_bytes: Some(5_000_000), connection: "usb".into(), advanced: false, saved_settings: 0 }
    }

        /// Paths, names, addresses and sentences. A single plain word passes the word rule on both sides by design.
    const LEAKS: &[&str] = &["C:/Users/amine", "holiday.jpg", "192.168.1.20", "DESKTOP-AMINE", "Amine's iPhone", "my holiday photos", "pin-4321", "a@b.example"];

    /// A path, a name, an address and a sentence in every kind of field reach none of the files.
    #[test]
    fn nothing_private_reaches_the_files() {
        let mut bad = summary();
        bad["model"] = json!("Amine's iPhone");
        bad["system"] = json!("iOS 27 on DESKTOP-AMINE");
        bad["app_version"] = json!("C:/Users/amine");
        bad["battery_state"] = json!("my holiday photos");
        bad["routes"] = json!(["192.168.1.20"]);
        bad["companion_versions"] = json!(["holiday.jpg"]);
        bad["name"] = json!("Amine's iPhone");
        bad["path"] = json!("C:/Users/amine/holiday.jpg");
        let mut lines = vec![bad.to_string()];
        let words = crate::nxlog::WORD_FIELDS;
        for (i, leak) in LEAKS.iter().enumerate() {
            let mut extra = json!({ "name": leak, "path": leak, "host": leak, "detail": leak, "peer_build": leak, "pin": leak, "note": { "x": leak }, "list": [leak] });
            for w in words { extra[*w] = json!(leak); }
            lines.push(phone_line("transfer_error", 100 + i as u64, i as u64, extra));
        }
        let body = lines.join("\n");
        let phone = parse_phone_body(body.as_bytes()).unwrap();
        let mut pcr = Vec::new();
        for (i, leak) in LEAKS.iter().enumerate() {
            // The PC's own `detail` is written from constants and keeps the present export's rule (`safe_text`).
            let mut data = json!({ "path": leak, "name": leak, "host": leak });
            for w in words { data[*w] = json!(leak); }
            if let Some(clean) = crate::nxlog::export_line("save_end", "", data) {
                let mut v: Value = serde_json::from_str(&clean).unwrap();
                v["utc_ms"] = json!(200 + i as u64);
                pcr.push(v);
            }
        }
        let (md, records) = compose(&Input { now_ms: 1000, offset_min: 60, asker: Asker::Iphone, pc: &pc(), pc_rows: &pcr, phone: Some(&phone), phone_missing: None, records_file: Some("x-records.txt") });
        for leak in LEAKS {
            assert!(!md.contains(leak), "{leak} in the report:\n{md}");
            assert!(!records.contains(leak), "{leak} in the records:\n{records}");
        }
        assert!(md.contains("| App version | not known | 2.0.80 |"), "{md}");
    }

    /// Both cleaning rules agree on WORD_FIELDS: a word stays in each, a path or a sentence leaves both.
    #[test]
    fn full_build_in_report_keeps_only_known_forms() {
        let mut s = summary();
        for value in ["2.0.82.12bc945", "2.0.82.abc1234-laptop", "2.0.82.abc1234-laptop2"] {
            s["app_version"] = json!(value);
            assert_eq!(clean_phone_summary(&s).unwrap()["app_version"], value);
        }
        for value in ["2.0.82.1234567-personal", "2.0.82.1234567-laptop/path", "2.0.82.xyz1234"] {
            s["app_version"] = json!(value);
            assert!(!clean_phone_summary(&s).unwrap().contains_key("app_version"));
        }
    }

    #[test]
    fn both_cleaning_rules_agree_on_the_word_fields() {
        for w in crate::nxlog::WORD_FIELDS {
            let pc = crate::nxlog::export_line("x", "", json!({ *w: "some_word" })).unwrap();
            let phone = crate::nxlog::clean_phone_line(&phone_line("x", 1, 1, json!({ *w: "some_word" }))).unwrap();
            assert!(pc.contains(&format!(r#""{w}":"some_word""#)) && phone.contains(&format!(r#""{w}":"some_word""#)), "{w}");
            for bad in ["C:/Users/me/a.txt", "my holiday photos", "192.168.1.20", "a@b"] {
                assert!(!crate::nxlog::export_line("x", "", json!({ *w: bad })).unwrap().contains(bad));
                assert!(!crate::nxlog::clean_phone_line(&phone_line("x", 1, 1, json!({ *w: bad }))).unwrap().contains(bad));
            }
        }
        // Text in any other field is dropped; numbers, booleans and null stay.
        let kept = crate::nxlog::clean_phone_line(&phone_line("x", 1, 1, json!({ "other": "word", "n": -1001, "ok": true, "none": null }))).unwrap();
        assert!(!kept.contains("other") && kept.contains(r#""n":-1001"#) && kept.contains(r#""ok":true"#) && kept.contains(r#""none":null"#), "{kept}");
        assert!(crate::nxlog::clean_phone_line(&phone_line("x", 1, 1, json!({}))).is_some());
        assert!(crate::nxlog::clean_phone_line(&json!({ "schema": 72, "component": "engine", "utc_ms": 1, "seq": 1 }).to_string()).is_none(), "only the iPhone's records");
    }

    #[test]
    fn a_missing_folder_isnt_created_and_other_files_are_untouched() {
        let base = temp();
        let gone = base.join("Google Drive");
        assert_eq!(write_files(&gone, &stem(0, 0), "a", "b"), Err(WriteError::FolderMissing));
        assert!(!gone.exists(), "the chosen folder is never created");
        let store = Store::in_memory();
        assert_eq!(store.set_folder(&json!({ "path": gone.to_str().unwrap() })), Err((409, "folder_missing")));
        fs::create_dir(&gone).unwrap();
        fs::write(gone.join("notes.txt"), b"mine").unwrap();
        fs::create_dir(gone.join(SUBFOLDER)).unwrap();
        fs::write(gone.join(SUBFOLDER).join("other.md"), b"also mine").unwrap();
        store.set_folder(&json!({ "path": gone.to_str().unwrap() })).unwrap();
        let (code, v) = make_at(Asker::Pc, &pc(), &[], Err("not connected"), &store, 1_766_400_000_000, 60);
        assert_eq!(code, 200, "{v}");
        assert!(!v.to_string().contains("Google Drive"), "the answer never names the folder");
        assert_eq!(fs::read(gone.join("notes.txt")).unwrap(), b"mine");
        assert_eq!(fs::read(gone.join(SUBFOLDER).join("other.md")).unwrap(), b"also mine");
        let names: Vec<String> = fs::read_dir(gone.join(SUBFOLDER)).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
        assert_eq!(names.len(), 4, "{names:?}");
        assert!(!names.iter().any(|n| n.contains(".tmp")), "{names:?}");
        let text = fs::read_to_string(gone.join(SUBFOLDER).join(LATEST)).unwrap();
        assert!(text.contains("**Evidence:** iPhone no, PC no (iPhone: not connected)."), "{text}");
        // Gone again (Google Drive not running): 409 folder_missing, and nothing is made.
        fs::remove_dir_all(&gone).unwrap();
        let (code, v) = make_at(Asker::Iphone, &pc(), &[], Err("x"), &store, 1_766_400_100_000, 60);
        assert_eq!((code, v["error"].as_str()), (409, Some("folder_missing")));
        assert!(!gone.exists());
        assert_eq!(store.status_json()["last"]["result"], "folder_missing");
        let none = Store::in_memory();
        assert_eq!(make_at(Asker::Iphone, &pc(), &[], Err("x"), &none, 1, 0).1["error"], "no_folder");
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn b84_the_report_names_the_way_of_the_connection() {
        let words = [Road::Cable, Road::Network, Road::ThisPc].map(connection_word);
        assert_eq!(words, ["usb", "wifi", "none"]);
        assert_eq!(words.map(|w| pc_facts(w).connection), ["usb", "wifi", "none"]);
    }

    /// A text that starts like a report, as every report does.
    fn md(text: &str) -> String {
        format!("# NewExplorer report\n\n{text}\n")
    }

    #[cfg(unix)]
    #[test]
    fn latest_is_the_same_file_after_two_reports_and_thirty_a_day() {
        use std::os::unix::fs::MetadataExt;
        let base = temp();
        let day = 1_766_400_000_000u64;
        write_files(&base, &stem(day, 0), &md("one"), "r1").unwrap();
        let latest = base.join(SUBFOLDER).join(LATEST);
        let first = fs::metadata(&latest).unwrap().ino();
        write_files(&base, &stem(day + 1000, 0), &md("two"), "r2").unwrap();
        assert_eq!(fs::metadata(&latest).unwrap().ino(), first, "LATEST-REPORT.md stays the same file");
        assert_eq!(fs::read_to_string(&latest).unwrap(), md("two"));
        for i in 2..PER_DAY as u64 {
            assert!(write_files(&base, &stem(day + i * 1000, 0), &md("n"), "r").unwrap());
        }
        assert!(!write_files(&base, &stem(day + 99_000, 0), &md("late"), "r").unwrap(), "after 30 in a day only the latest");
        assert_eq!(fs::read_to_string(&latest).unwrap(), md("late"));
        let count = |suffix: &str| fs::read_dir(base.join(SUBFOLDER)).unwrap().filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().ends_with(suffix)).count();
        assert_eq!(count("-records.txt"), PER_DAY);
        assert_eq!(count(".md"), PER_DAY + 1);
        assert!(write_files(&base, &stem(day + 86_400_000, 0), &md("next day"), "r").unwrap(), "a new day starts again");
        // Two reports in the same second get two pairs.
        let twice = temp();
        write_files(&twice, &stem(day, 0), &md("a"), "a").unwrap();
        write_files(&twice, &stem(day, 0), &md("b"), "b").unwrap();
        assert_eq!(fs::read_dir(twice.join(SUBFOLDER)).unwrap().count(), 5);
        let _ = fs::remove_dir_all(&base);
        let _ = fs::remove_dir_all(&twice);
    }

    /// Build 80 (R1-03): someone else's LATEST-REPORT.md keeps every byte and no dated file appears; an empty one and
    /// an own one are overwritten and stay the same file.
    #[test]
    fn only_an_own_latest_report_is_overwritten() {
        let day = 1_766_400_000_000u64;
        let base = temp();
        let dir = base.join(SUBFOLDER);
        fs::create_dir(&dir).unwrap();
        let latest = dir.join(LATEST);
        for theirs in [&b"my notes about the report"[..], b"# NewExplorer"] {
            fs::write(&latest, theirs).unwrap();
            assert_eq!(write_files(&base, &stem(day, 0), &md("x"), "r"), Err(WriteError::NameTaken));
            assert_eq!(fs::read(&latest).unwrap(), theirs);
            assert_eq!(fs::read_dir(&dir).unwrap().count(), 1, "no dated file");
        }
        assert_eq!((WriteError::NameTaken.code(), WriteError::NameTaken.word()), (409, "name_taken"));
        fs::remove_file(&latest).unwrap();
        fs::create_dir(&latest).unwrap();
        assert_eq!(write_files(&base, &stem(day, 0), &md("x"), "r"), Err(WriteError::NameTaken), "a folder with the name");
        fs::remove_dir(&latest).unwrap();
        #[cfg(unix)]
        {
            let elsewhere = base.join("elsewhere.md");
            fs::write(&elsewhere, md("old")).unwrap();
            std::os::unix::fs::symlink(&elsewhere, &latest).unwrap();
            assert_eq!(write_files(&base, &stem(day, 0), &md("x"), "r"), Err(WriteError::NameTaken), "a link with the name");
            assert_eq!(fs::read_to_string(&elsewhere).unwrap(), md("old"));
            fs::remove_file(&latest).unwrap();
        }
        let id = |p: &Path| { let i = crate::file_id::file_identity(&fs::File::open(p).unwrap()).unwrap(); (i.volume, i.index) };
        fs::write(&latest, b"").unwrap();
        let empty = id(&latest);
        write_files(&base, &stem(day, 0), &md("after empty"), "r").unwrap();
        assert_eq!(fs::read_to_string(&latest).unwrap(), md("after empty"));
        assert_eq!(id(&latest), empty, "the empty one stays the same file");
        write_files(&base, &stem(day + 1000, 0), &md("own"), "r").unwrap();
        assert_eq!(fs::read_to_string(&latest).unwrap(), md("own"));
        assert_eq!(id(&latest), empty, "an own one stays the same file");
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn the_text_keeps_its_size_and_its_order() {
        let mut lines = vec![summary().to_string()];
        let mut pcr = Vec::new();
        for i in 0..3000u64 {
            lines.push(phone_line("transfer_error", 10_000 + i * 20 + 1, i, json!({ "code": -1001, "item": 1, "bytes": -1, "total": -1, "elapsed_ms": 0 })));
            pcr.push(pc_row("phone_send", 10_000 + i * 20, i, json!({ "transport": "usb", "bytes": i })));
        }
        let phone = parse_phone_body(lines.join("\n").as_bytes()).unwrap();
        let (md, records) = compose(&Input { now_ms: 100_000, offset_min: -300, asker: Asker::Pc, pc: &pc(), pc_rows: &pcr, phone: Some(&phone), phone_missing: None, records_file: Some("x-records.txt") });
        assert!(md.len() <= MAX_TEXT, "{}", md.len());
        assert!(md.contains("## For the model reading this"), "the end is kept");
        assert!(md.contains("UTC-05:00"));
        // The newest lines are kept and the oldest dropped.
        let newest = clock(10_000 + 2999 * 20 + 1, -300);
        assert!(md.contains(&format!("{newest} iPhone transfer_error code=-1001 item=1 op=a1b2c3d4")), "the example shape");
        assert!(!md.contains(&format!("{} PC phone_send", clock(10_000, -300))));
        // Every record is in the records file, by time.
        let times: Vec<u64> = records.lines().map(|l| serde_json::from_str::<Value>(l).unwrap()["utc_ms"].as_u64().unwrap()).collect();
        assert_eq!(times.len(), 6000);
        assert!(times.windows(2).all(|w| w[0] <= w[1]));
        // The order of the sections (Build 85: What went wrong comes first; Build 83, section 5 rule 3): first page -> versions -> Copies -> Tests -> Older problems -> Last records -> For the model.
        let at = |t: &str| md.find(t).unwrap_or_else(|| panic!("{t}"));
        assert!(at("# NewExplorer report") < at("## What went wrong") && at("## What went wrong") < at("**Evidence:**") && at("**Evidence:**") < at("| App version |")
            && at("| App version |") < at("## Copies") && at("## Copies") < at("## Tests")
            && at("## Tests") < at("## Older problems") && at("## Older problems") < at("## Last records")
            && at("## Last records") < at("## For the model"));
        // Equal problems collapse into one row with their count, first and last time.
        let problems: Vec<&str> = md.split("## Older problems").nth(1).unwrap().split("## Last records").next().unwrap().lines().filter(|l| l.starts_with("| ") && l.contains("transfer_error")).collect();
        assert_eq!(problems.len(), 1);
        assert!(problems[0].starts_with("| 3000 |"), "{}", problems[0]);
    }

    #[test]
    fn copies_problems_and_lost_records_are_read() {
        let timing = |ms: u64, outcome: &str| pc_row("transfer_timing", ms, ms, json!({ "kind": "to_iphone", "outcome": outcome, "initiator": "pc", "bytes": 64_000_000, "total_ms": 8000, "route_seq": "usb_wifi", "files": 2, "retries": 1, "waits": 0, "profile": "default", "chunk_eff": 4_194_304, "workers_eff": 4 }));
        let mut rows = vec![timing(1000, "done"), timing(2000, "failed"), pc_row("panic", 3000, 3, json!({ "source_line": 42 }))];
        let mut lost = pc_row("phone_send", 4000, 4, json!({}));
        lost["dropped"] = json!(3);
        rows.push(lost);
        let (md, _) = compose(&Input { now_ms: 5000, offset_min: 0, asker: Asker::Pc, pc: &pc(), pc_rows: &rows, phone: None, phone_missing: Some("not connected"), records_file: Some("x-records.txt") });
        assert!(md.contains("**Evidence:** iPhone no, PC yes (iPhone: not connected)."), "{md}");
        assert!(md.contains("| 00:00:01.000 | pc | to_iphone | done | 64.0 MB | 8.0 | 8.00 | usb_wifi | 2 | 1 | 0 | default · 4 MiB × 4 | - |"), "{md}");
        assert!(md.contains("| PC | 2.0.80 | transfer_timing failed |"));
        assert!(md.contains("| PC | 2.0.80 | panic | line 42 |"));
        assert!(md.contains("| PC | 2.0.80 | records lost | dropped +3 |"));
        // Build 85: the day stands beside the time.
        assert!(md.contains("| 1 | 1970-01-01 00:00:03 | 1970-01-01 00:00:03 | PC | 2.0.80 | panic |"), "{md}");
        assert!(md.contains("No search for the best setting ended"));
        assert!(md.contains("| App version | - | 2.0.80 |"));
    }

    #[test]
    fn one_report_at_a_time_and_one_every_five_seconds() {
        let turns = Turns::new();
        let t = Instant::now();
        let first = turns.take(t, None).expect("the first one");
        assert!(turns.take(t + Duration::from_secs(6), None).is_none(), "one at a time");
        drop(first);
        assert!(turns.take(t + Duration::from_secs(1), None).is_none(), "one every 5 s");
        assert!(turns.take(t + MIN_GAP, None).is_some());
    }

    /// Build 86: the answer to a report is lost, and the iPhone sends it again with the number of the same tap. It is confirmed and not saved
    /// twice, also after a restart and while the first one is still being written. What wasn't saved is written at once.
    #[test]
    fn b86_one_tap_is_saved_once() {
        let base = temp();
        let folder = base.join("Drive");
        fs::create_dir(&folder).unwrap();
        let (one, two, three) = ("a".repeat(32), "b".repeat(32), "c".repeat(32));
        let store = Store::open(&base);
        store.set_folder(&json!({ "path": folder.to_str().unwrap() })).unwrap();
        let phone = || parse_phone_body(summary().to_string().as_bytes()).unwrap();
        let day = 1_798_725_600_000u64;
        let write = |store: &Store, at: u64| make_at(Asker::Iphone, &pc(), &[], Ok(phone()), store, day + at, 0);
        let pairs = || fs::read_dir(folder.join(SUBFOLDER)).map_or(0, |d| d.filter(|e| e.as_ref().unwrap().file_name().to_string_lossy().ends_with("-records.txt")).count());
        let known = (200, json!({ "ok": true, "again": true }));
        let turns = Turns::new();
        let wait = Duration::from_secs(5);
        assert_eq!(once(Some(&one), &turns, &store, wait, || write(&store, 0)).0, 200);
        assert_eq!(once(Some(&one), &turns, &store, wait, || panic!("written twice")), known);
        // Another tap right after it is another report, and has to wait its 5 s. So has one of an app that sends no number.
        assert_eq!(once(Some(&two), &turns, &store, wait, || write(&store, 1000)).0, 429);
        assert_eq!(once(None, &turns, &store, wait, || write(&store, 1000)).0, 429);
        // The Companion starts again in between.
        let later = Store::open(&base);
        assert_eq!(once(Some(&one), &Turns::new(), &later, wait, || panic!("written twice")), known);
        assert_eq!(pairs(), 1);
        // The second try comes while the first one is still being written.
        let turns = Turns::new();
        std::thread::scope(|s| {
            let (begun, begins) = std::sync::mpsc::channel();
            let (two, turns, later, write) = (&two, &turns, &later, &write);
            let first = s.spawn(move || once(Some(two), turns, later, wait, || { begun.send(()).unwrap(); std::thread::sleep(Duration::from_millis(300)); write(later, 60_000) }).0);
            begins.recv().unwrap();
            assert_eq!(once(Some(two), turns, later, wait, || panic!("written twice")), known);
            assert_eq!(first.join().unwrap(), 200);
        });
        assert_eq!(pairs(), 2);
        // Nothing was saved the first time: no five seconds for the same tap, and then it is there.
        let turns = Turns::new();
        later.set_folder(&json!({ "clear": true })).unwrap();
        assert_eq!(once(Some(&three), &turns, &later, wait, || write(&later, 120_000)), (409, json!({ "error": "no_folder" })));
        later.set_folder(&json!({ "path": folder.to_str().unwrap() })).unwrap();
        assert_eq!(once(Some(&three), &turns, &later, wait, || write(&later, 121_000)).0, 200);
        assert_eq!(pairs(), 3);
        // Only the last ones are remembered, and nothing that isn't a number.
        for i in 0..REMEMBERED + 5 { later.remember(&format!("{i:032}")); }
        assert!(!later.has(&one) && later.has(&format!("{:032}", REMEMBERED + 4)));
        let file: Value = serde_json::from_slice(&fs::read(base.join(FILE_NAME)).unwrap()).unwrap();
        assert_eq!(file["numbers"].as_array().unwrap().len(), REMEMBERED);
        assert!(Saved::from_json(&json!({ "numbers": ["../x", "short", 7, null] })).numbers.is_empty());
        let _ = fs::remove_dir_all(&base);
    }

    /// Build 86: when the last of the three files can't be written, the report counts as not saved. So the dated pair goes, and the same tap
    /// brings one pair in the end and not two.
    #[test]
    fn b86_a_report_is_saved_whole_or_not_at_all() {
        let base = temp();
        let (stem, dir) = (stem(1_798_725_600_000, 0), base.join(SUBFOLDER));
        let plan = plan_files(&base, &stem).unwrap();
        fs::write(dir.join(LATEST), b"someone else's words").unwrap();
        assert_eq!(write_planned(&plan, "# NewExplorer report\n", "r"), Err(WriteError::NameTaken));
        let names = |d: &Path| { let mut n: Vec<_> = fs::read_dir(d).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect(); n.sort(); n };
        assert_eq!(names(&dir), [LATEST]);
        assert_eq!(fs::read(dir.join(LATEST)).unwrap(), b"someone else's words");
        fs::remove_file(dir.join(LATEST)).unwrap();
        // A folder stands where the records go.
        let plan = plan_files(&base, &stem).unwrap();
        fs::create_dir(dir.join(format!("{stem}-records.txt"))).unwrap();
        assert!(write_planned(&plan, "# NewExplorer report\n", "r").is_err());
        assert_eq!(names(&dir), [format!("{stem}-records.txt")]);
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn the_folder_setting_is_kept_and_cleared() {
        let base = temp();
        let store = Store::open(&base);
        assert_eq!(store.status_json()["folder"], Value::Null);
        assert_eq!(store.set_folder(&json!({})), Err((400, "no_path")));
        store.set_folder(&json!({ "path": base.to_str().unwrap() })).unwrap();
        let again = Store::open(&base);
        assert_eq!(again.folder(), Some(base.clone()));
        assert_eq!(again.status_json()["present"], true);
        assert!(fs::read_dir(&base).unwrap().all(|e| !e.unwrap().file_name().to_string_lossy().starts_with(".nx-report-check")));
        again.set_folder(&json!({ "clear": true })).unwrap();
        assert_eq!(Store::open(&base).folder(), None);
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn a_report_that_isnt_one_is_refused() {
        assert!(parse_phone_body(b"").is_none());
        assert!(parse_phone_body(b"{\"kind\":\"other\"}\n").is_none());
        assert!(parse_phone_body("\u{0}\u{ff}".as_bytes()).is_none());
        let p = parse_phone_body(format!("{}\nnot json\n{}\n", summary(), phone_line("x", 1, 1, json!({}))).as_bytes()).unwrap();
        assert_eq!(p.rows.len(), 1);
    }

    /// Build 80 (NX080-06): the iPhone's search end, which it records as numbers, reads in the PC's words.
    #[test]
    fn b80_the_iphones_search_end_reads_in_words() {
        let words: Vec<&str> = (0..=7).map(|c| phone_end_word(Some(c as f64))).collect();
        assert_eq!(words, ["stopped", "recommend", "keep", "too_slow", "no_good_run", "failed", "stopped", "left_app"]);
        assert_eq!(phone_end_word(None), "stopped");
    }

    /// Build 80 (R1-04): 20 test runs of three records each and one copy before them: 20 rows in Tests, the copy in
    /// Copies. A recommendation from each side shows its setting.
    #[test]
    fn tests_are_rows_and_a_recommendation_names_its_setting() {
        let mut lines = vec![summary().to_string()];
        lines.push(phone_line("transfer_timing", 1_000, 1, json!({ "timing_v": 2, "kind": "to_pc", "outcome": "done", "bytes": 5_000_000, "total_ms": 1000, "route_seq": "usb" })));
        for i in 0..20u64 {
            let t = 2_000 + i * 100;
            lines.push(phone_line("transfer_timing", t, 10 + i * 3, json!({ "timing_v": 2, "kind": "to_pc", "outcome": "done", "trial": "t1", "workload": "small_batch",
                "bytes": 33_554_432, "total_ms": 4000, "chunk_eff": 8_388_608, "workers_eff": 4, "adaptive": false, "retries": 0, "waits": 0, "route_seq": "wifi" })));
            lines.push(phone_line("trial_verification", t + 10, 11 + i * 3, json!({ "bytes": 33_554_432, "item": i })));
            lines.push(phone_line("retry_io", t + 20, 12 + i * 3, json!({ "item": 1, "code": -1001 })));
        }
        lines.push(phone_line("optimize_choice", 9_000, 90, json!({ "bytes": 8_388_608, "item": 4, "code": 0 })));
        lines.push(phone_line("optimize_end", 9_001, 91, json!({ "bytes": 23_400_000, "item": 20, "code": 1 })));
        let phone = parse_phone_body(lines.join("\n").as_bytes()).unwrap();
        let input = |pcr: &[Value]| -> String {
            compose(&Input { now_ms: 10_000, offset_min: 0, asker: Asker::Pc, pc: &pc(), pc_rows: pcr, phone: Some(&phone), phone_missing: None, records_file: Some("NewExplorer-report-20261222-114040-records.txt") }).0
        };
        let md = input(&[]);
        let section = |from: &str, to: &str| md[md.find(from).unwrap()..md.find(to).unwrap()].to_string();
        let copies = section("## Copies", "## Tests");
        let tests = section("## Tests", "## Last records");
        assert!(copies.contains("1 found") && copies.contains("| 5.0 MB |"), "{copies}");
        assert!(tests.contains("20 test runs found"), "{tests}");
        assert_eq!(tests.matches("| small_batch | 8 MB × 4 | done |").count(), 20, "{tests}");
        assert!(tests.contains("Last search: recommend on the iPhone, measured 23.40 MB/s: 8 MB × 4."), "{tests}");
        assert!(md.contains("is in `NewExplorer-report-20261222-114040-records.txt` in the same folder."), "{md}");
        // The PC's own recommendation, newer than the iPhone's.
        let pcr = [pc_row("optimize_end", 9_500, 1, json!({ "reason": "recommend", "runs": 9, "speed_kbs": 41_000, "chunk": 2_097_152, "workers": 2, "adaptive": false })),];
        assert!(input(&pcr).contains("Last search: recommend on the PC, measured 41.00 MB/s: 2 MB × 2."));
        let pcr = [pc_row("optimize_end", 9_500, 1, json!({ "reason": "recommend", "runs": 9, "speed_kbs": 41_000, "chunk": 0, "workers": 4, "adaptive": true }))];
        assert!(input(&pcr).contains("Last search: recommend on the PC, measured 41.00 MB/s: adaptive."));
        let no_file = compose(&Input { now_ms: 10_000, offset_min: 0, asker: Asker::Pc, pc: &pc(), pc_rows: &[], phone: Some(&phone), phone_missing: None, records_file: None }).0;
        assert!(no_file.contains("This report has no records file, because 30 were already written today."));
    }

    /// Build 80 (R1-04): the records file that the report names is in the folder, also for two reports in the same
    /// second; report 31 of a day says that it has none.
    #[test]
    fn the_named_records_file_exists() {
        let base = temp();
        let store = Store::in_memory();
        store.set_folder(&json!({ "path": base.to_str().unwrap() })).unwrap();
        let now = 1_766_400_000_000u64;
        let dir = base.join(SUBFOLDER);
        let named = |text: &str| -> Option<String> {
            let at = text.find("is in `")? + 7;
            Some(text[at..at + text[at..].find('`')?].to_string())
        };
        for i in 0..PER_DAY as u64 {
            // Two in each second.
            let (code, v) = make_at(Asker::Pc, &pc(), &[], Err("not connected"), &store, now + (i / 2) * 1000, 0);
            assert_eq!(code, 200, "{v}");
            let latest = fs::read_to_string(dir.join(LATEST)).unwrap();
            let name = named(&latest).unwrap_or_else(|| panic!("report {i}: {latest}"));
            assert!(dir.join(&name).is_file(), "report {i}: {name}");
            assert_eq!(fs::read_to_string(dir.join(name.replace("-records.txt", ".md"))).unwrap(), latest);
        }
        let (code, _) = make_at(Asker::Pc, &pc(), &[], Err("not connected"), &store, now + 50_000, 0);
        assert_eq!(code, 200);
        let latest = fs::read_to_string(dir.join(LATEST)).unwrap();
        assert!(latest.contains("This report has no records file, because 30 were already written today."), "{latest}");
        let _ = fs::remove_dir_all(&base);
    }

    /// Build 83 (section 5): all 10 injected cases prove the first page names the factual cause or "not known",
    /// never turns missing fields into 0, and prefers a recent troubled copy within 30 minutes.
    #[test]
    fn b83_first_page_injected_cases_name_real_cause_or_not_known() {
        let op = "11111111111111111111111111111111";
        let make_phone = |lines: Vec<String>| parse_phone_body(lines.join("\n").as_bytes()).unwrap();
        let p_row = |stage: &str, ms: u64, seq: u64, mut extra: Value| {
            extra["schema"] = json!(72);
            extra["component"] = json!("iphone");
            extra["build"] = json!("2.0.83");
            extra["utc_ms"] = json!(ms);
            extra["uptime_ms"] = json!(ms);
            extra["pid"] = json!(1);
            extra["seq"] = json!(seq);
            extra["dropped"] = json!(0);
            extra["operation"] = json!(op);
            extra["stage"] = json!(stage);
            extra.to_string()
        };
        let c_row = |stage: &str, ms: u64, seq: u64, data: Value| {
            json!({ "schema": 72, "component": "engine", "build": "2.0.83", "utc_ms": ms, "uptime_ms": ms, "pid": 2, "seq": seq, "dropped": 0, "operation": op, "stage": stage, "data": data })
        };

        // 1. Steady 0.9 MB/s on Wi-Fi with fast PC disk and cable history -> slow Wi-Fi path, not PC disk, not known which half.
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("transfer_timing", 200_000, 1, json!({"kind":"to_pc","outcome":"done","transport":"wifi","bytes":180_000_000,"prep_ms":100,"xfer_ms":199_700,"final_ms":200,"total_ms":200_000,"max_wait_ms":1400,"retries":0,"retry_bytes":0,"route_changes":0,"verified":true})),
                p_row("transfer_timing", 10_000, 0, json!({"kind":"to_pc","outcome":"done","transport":"usb","bytes":340_000_000,"total_ms":10_000})),
            ]);
            let pc_rows = vec![
                c_row("pc_network", 100_000, 1, json!({"kind":"wifi","link_mbps":144})),
                c_row("pc_receive_end", 199_900, 2, json!({"bytes":180_000_000,"write_ms":300,"lock_wait_ms":10,"max_read_gap_ms":1200})),
            ];
            let (md, _) = compose(&Input { now_ms: 210_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc_rows, phone: Some(&phone), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("slow Wi-Fi path (0.90 MB/s)"), "{md}");
            assert!(md.contains("**The PC's network:** Wi-Fi, 144 Mbit/s."), "{md}");
            assert!(md.contains("**Not a cause:** the PC's disk, 0.3 s of writing."), "{md}");
            assert!(md.contains("which half of the Wi-Fi was slow"), "{md}");
            assert!(md.contains("**Evidence:** iPhone yes, PC yes."), "{md}");
        }

        // 2. Slow disk on the PC -> names slow disk, does NOT claim disk isn't a cause, does NOT blame Wi-Fi.
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("transfer_timing", 100_000, 1, json!({"kind":"to_pc","outcome":"done","transport":"wifi","bytes":90_000_000,"prep_ms":100,"xfer_ms":99_700,"final_ms":200,"total_ms":100_000,"max_wait_ms":4000,"retries":0,"route_changes":0,"verified":true})),
            ]);
            let pc_rows = vec![
                c_row("pc_network", 1000, 1, json!({"kind":"wifi","link_mbps":300})),
                c_row("pc_receive_end", 99_900, 2, json!({"bytes":90_000_000,"write_ms":65_000,"lock_wait_ms":2000,"max_read_gap_ms":100})),
            ];
            let (md, _) = compose(&Input { now_ms: 110_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc_rows, phone: Some(&phone), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("slow disk on the PC (65.0 s of writing)"), "{md}");
            assert!(!md.contains("**Not a cause:** the PC's disk"), "{md}");
            assert!(!md.contains("slow Wi-Fi path"), "{md}");
        }

        // Build 84: after a tiny file there is no word about a slow way, from 1 MB on there is.
        for (bytes, slow) in [(40_000u64, false), (999_999, false), (1_000_000, true)] {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("transfer_timing", 100_000, 1, json!({"kind":"to_pc","outcome":"done","transport":"wifi","bytes":bytes,"prep_ms":100,"xfer_ms":900,"final_ms":100,"total_ms":1_100})),
                p_row("transfer_timing", 10_000, 0, json!({"kind":"to_pc","outcome":"done","transport":"usb","bytes":340_000_000,"total_ms":10_000})),
            ]);
            let (md, _) = compose(&Input { now_ms: 110_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone), phone_missing: None, records_file: None });
            assert_eq!(md.contains("slow Wi-Fi path"), slow, "{bytes}: {md}");
            assert_eq!(md.contains("which half of the Wi-Fi was slow"), slow, "{bytes}: {md}");
        }

        // Build 83 (review, 9): ten files, one after the other, each with one second of writing.
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("transfer_timing", 100_000, 1, json!({"kind":"to_pc","outcome":"done","transport":"wifi","bytes":40_000_000,"prep_ms":100,"xfer_ms":12_000,"final_ms":100,"total_ms":12_200})),
            ]);
            let rows: Vec<Value> = (1..=10u64)
                .map(|i| c_row("pc_receive_end", 88_000 + i * 1200, i, json!({"bytes":4_000_000,"write_ms":1000,"lock_wait_ms":0,"max_read_gap_ms":100})))
                .collect();
            let (md, _) = compose(&Input { now_ms: 110_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &rows, phone: Some(&phone), phone_missing: None, records_file: None });
            assert!(md.contains("slow disk on the PC (10.0 s of writing)"), "{md}");
            assert!(!md.contains("slow Wi-Fi path"), "{md}");
            assert!(!md.contains("**Not a cause:** the PC's disk"), "{md}");
            // Most of this copy were small files, and nobody measured their writing.
            let (md, _) = compose(&Input { now_ms: 110_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &rows[..1], phone: Some(&phone), phone_missing: None, records_file: None });
            assert!(!md.contains("**Not a cause:** the PC's disk"), "{md}");
            assert!(!md.contains("slow Wi-Fi path"), "{md}");
        }

        // 3. Connection ends once and goes on.
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("transfer_timing", 50_000, 2, json!({"kind":"to_pc","outcome":"done","transport":"wifi","bytes":50_000_000,"prep_ms":100,"xfer_ms":49_700,"final_ms":200,"total_ms":50_000,"max_wait_ms":6000,"retries":1,"retry_bytes":4_000_000,"route_changes":0,"verified":true})),
            ]);
            let pc_rows = vec![
                c_row("piece_failed", 25_000, 1, json!({"offset":0,"length":4_000_000,"received":1_000_000,"duration_ms":3000,"attempt":1,"reason":"body_ended"})),
                c_row("pc_receive_end", 49_900, 2, json!({"bytes":50_000_000,"write_ms":200,"lock_wait_ms":5,"max_read_gap_ms":500})),
            ];
            let (md, _) = compose(&Input { now_ms: 60_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc_rows, phone: Some(&phone), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("1 piece (4.0 MB), reason: body_ended"), "{md}");
            assert!(md.contains("connection dropped partway and resumed cleanly"), "{md}");
        }

        // 4. Cancel (with PC body_ended around cancel -> not a disk error).
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("transfer_timing", 35_000, 1, json!({"kind":"to_pc","outcome":"cancelled","transport":"wifi","bytes":16_000_000,"prep_ms":100,"xfer_ms":30_000,"final_ms":100,"total_ms":30_200,"retries":0,"route_changes":0})),
            ]);
            let pc_rows = vec![
                c_row("filesystem_error", 35_100, 1, json!({"status":500,"reason":"body_ended"})),
            ];
            let (md, _) = compose(&Input { now_ms: 40_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc_rows, phone: Some(&phone), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("cancelled after 30.2 s"), "{md}");
            assert!(md.contains("cancelled by the user"), "{md}");
            assert!(md.contains("the PC's disk (the ended transfers followed Cancel)"), "{md}");
        }

        // 5. Trust ended.
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("transfer_timing", 20_000, 1, json!({"kind":"to_pc","outcome":"failed","transport":"wifi","bytes":8_000_000,"total_ms":5000})),
            ]);
            let pc_rows = vec![c_row("access_withdrawn", 19_900, 1, json!({"reason":"access_withdrawn"}))];
            let (md, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc_rows, phone: Some(&phone), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("this iPhone's access to the PC ended"), "{md}");
        }

        // 6. Disk full.
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("transfer_timing", 20_000, 1, json!({"kind":"to_pc","outcome":"failed","transport":"usb","bytes":8_000_000,"total_ms":5000})),
            ]);
            let pc_rows = vec![c_row("filesystem_error", 19_900, 1, json!({"status":507,"reason":"disk_full"}))];
            let (md, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc_rows, phone: Some(&phone), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("not enough space on the PC's disk"), "{md}");
        }

        // 7. Different checksum.
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("checksum_mismatch", 19_900, 1, json!({"reason":"checksum_mismatch"})),
                p_row("transfer_timing", 20_000, 2, json!({"kind":"to_iphone","outcome":"failed","transport":"wifi","bytes":10_000_000,"total_ms":4000})),
            ]);
            let (md, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("checksum mismatch"), "{md}");
        }

        // 8. App in the background.
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("background_expired", 19_900, 1, json!({"reason":"background_stopped"})),
                p_row("transfer_timing", 20_000, 2, json!({"kind":"to_pc","outcome":"cancelled","transport":"wifi","bytes":10_000_000,"total_ms":20_000})),
            ]);
            let (md, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("the app was in the background and iOS ended its background time"), "{md}");
        }

        // 9. Older app with new Companion: missing phone fields say "not recorded" (never 0), PC fields shown.
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("transfer_timing", 30_000, 1, json!({"kind":"to_pc","outcome":"failed","transport":"wifi","bytes":12_000_000,"total_ms":10_000})),
            ]);
            let pc_rows = vec![c_row("pc_network", 25_000, 1, json!({"kind":"cable","link_mbps":1000}))];
            let (md, _) = compose(&Input { now_ms: 35_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc_rows, phone: Some(&phone), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("preparing not recorded, copying not recorded, checking not recorded. The longest wait for news was not recorded."), "{md}");
            assert!(md.contains("**The PC's network:** cable, 1000 Mbit/s."), "{md}");
            assert!(md.contains("**Not known:**"), "{md}");
            assert!(md.contains("**Evidence:** iPhone yes, PC yes."), "{md}");
        }

        // 10. New app with older Companion: PC network and disk say "not recorded" (never 0).
        {
            let phone = make_phone(vec![
                summary().to_string(),
                p_row("transfer_timing", 30_000, 1, json!({"kind":"to_pc","outcome":"done","transport":"wifi","bytes":50_000_000,"prep_ms":100,"xfer_ms":10_000,"final_ms":200,"total_ms":10_300,"max_wait_ms":900,"retries":0,"route_changes":0,"verified":true})),
            ]);
            let pc_rows = vec![c_row("committed", 30_000, 1, json!({"bytes":50_000_000}))];
            let (md, _) = compose(&Input { now_ms: 35_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc_rows, phone: Some(&phone), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("**The PC's network:** not recorded."), "{md}");
            assert!(md.contains("the PC's disk write time (not recorded)"), "{md}");
            assert!(!md.contains("0.0 s of writing"), "{md}");
            assert!(md.contains("**Evidence:** iPhone yes, PC yes."), "{md}");
        }

        // 11. Focus selection (rule 1): a failed copy within 30 min wins over a newer clean copy.
        {
            let op_fail = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
            let op_ok = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
            let rows = vec![
                json!({"schema":72,"component":"engine","build":"2.0.83","utc_ms":1_000_000,"seq":1,"operation":op_fail,"stage":"transfer_timing","data":{"kind":"to_pc","outcome":"failed","transport":"wifi","bytes":5_000_000,"total_ms":5000}}),
                json!({"schema":72,"component":"engine","build":"2.0.83","utc_ms":1_050_000,"seq":2,"operation":op_ok,"stage":"transfer_timing","data":{"kind":"to_pc","outcome":"done","transport":"usb","bytes":100_000_000,"total_ms":3000,"verified":true}}),
            ];
            let (md, _) = compose(&Input { now_ms: 1_100_000, offset_min: 0, asker: Asker::Pc, pc: &pc(), pc_rows: &rows, phone: None, phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains("5.0 MB over Wi-Fi, failed"), "failed copy in last 30 min must be chosen first: {md}");
        }
    }

    /// Build 83 (repairs 2.1 & 2.6): lock wait 40% + write 10% is NOT a slow disk;
    /// piece_failed with HTTP code 503 (no reason) is NOT called a dropped connection;
    /// piece_failed with HTTP code 507 names "not enough space".
    #[test]
    fn b83_r21_r26_lock_wait_not_slow_disk_and_http_codes_not_dropped_connection() {
        let make_phone = |lines: Vec<String>| parse_phone_body(lines.join("\n").as_bytes()).unwrap();
        let p_row = |op: &str, stage: &str, ms: u64, seq: u64, mut extra: Value| {
            extra["schema"] = json!(72);
            extra["component"] = json!("iphone");
            extra["build"] = json!("2.0.83");
            extra["utc_ms"] = json!(ms);
            extra["uptime_ms"] = json!(ms);
            extra["pid"] = json!(1);
            extra["seq"] = json!(seq);
            extra["dropped"] = json!(0);
            extra["operation"] = json!(op);
            extra["stage"] = json!(stage);
            extra.to_string()
        };
        let c_row = |op: &str, stage: &str, ms: u64, seq: u64, data: Value| {
            json!({ "schema": 72, "component": "engine", "build": "2.0.83", "utc_ms": ms, "uptime_ms": ms, "pid": 2, "seq": seq, "dropped": 0, "operation": op, "stage": stage, "data": data })
        };

        // Repair 2.1: 40% lock wait (4000 ms), 10% write time (1000 ms) on a 10 s transfer -> NOT a slow disk.
        let op1 = "10101010101010101010101010101010";
        let phone1 = make_phone(vec![
            summary().to_string(),
            p_row(op1, "transfer_timing", 20_000, 1, json!({"kind":"to_pc","outcome":"done","transport":"usb","bytes":50_000_000,"total_ms":10_200,"prep_ms":100,"xfer_ms":10_000,"final_ms":100,"verified":true})),
        ]);
        let pc1 = vec![
            c_row(op1, "pc_receive_end", 20_000, 1, json!({"bytes":50_000_000,"write_ms":1000,"lock_wait_ms":4000,"max_read_gap_ms":10})),
        ];
        let (md1, _) = compose(&Input { now_ms: 30_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc1, phone: Some(&phone1), phone_missing: None, records_file: Some("r.txt") });
        assert!(!md1.contains("slow disk"), "lock wait 40% + write 10% must not call disk slow:\n{md1}");
        assert!(md1.contains("**Not a cause:** the PC's disk, 1.0 s of writing"), "{md1}");

        // Repair 2.6a: 503 retry (code 503, no reason) followed by success -> must NOT say "connection dropped".
        let op2 = "20202020202020202020202020202020";
        let phone2 = make_phone(vec![
            summary().to_string(),
            p_row(op2, "piece_failed", 15_000, 1, json!({"offset":0,"length":524_288,"duration_ms":40,"attempt":1,"code":503})),
            p_row(op2, "transfer_timing", 20_000, 2, json!({"kind":"to_pc","outcome":"done","transport":"wifi","bytes":10_000_000,"total_ms":5_000,"prep_ms":100,"xfer_ms":4_800,"final_ms":100,"retries":1,"retry_bytes":524_288,"verified":true})),
        ]);
        let (md2, _) = compose(&Input { now_ms: 30_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone2), phone_missing: None, records_file: Some("r.txt") });
        assert!(!md2.contains("connection dropped"), "HTTP 503 without reason must not be called a dropped connection:\n{md2}");

        // Repair 2.6b: HTTP 507 on piece_failed -> report says "not enough space".
        let op3 = "30303030303030303030303030303030";
        let phone3 = make_phone(vec![
            summary().to_string(),
            p_row(op3, "piece_failed", 15_000, 1, json!({"offset":0,"length":524_288,"duration_ms":40,"attempt":1,"code":507})),
            p_row(op3, "transfer_timing", 20_000, 2, json!({"kind":"to_pc","outcome":"failed","transport":"wifi","bytes":0,"total_ms":500,"prep_ms":100,"xfer_ms":400,"final_ms":0})),
        ]);
        let (md3, _) = compose(&Input { now_ms: 30_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone3), phone_missing: None, records_file: Some("r.txt") });
        assert!(md3.contains("not enough space"), "HTTP 507 must report not enough space:\n{md3}");
        assert!(!md3.contains("connection dropped"), "HTTP 507 must not say connection dropped:\n{md3}");
    }


    /// Build 83 (part 3, small fix 3.6): a healthy copy omits "Not known: cause not known";
    /// "which half of the Wi-Fi was slow" appears only next to slow Wi-Fi as a cause;
    /// "the PC's disk write time (not recorded)" appears only for copies to the PC.
    #[test]
    fn b83_s36_good_copy_omits_not_known_wifi_half_and_to_iphone_disk() {
        let make_phone = |lines: Vec<String>| parse_phone_body(lines.join("\n").as_bytes()).unwrap();
        let p_row = |op: &str, stage: &str, ms: u64, seq: u64, mut extra: Value| {
            extra["schema"] = json!(72);
            extra["component"] = json!("iphone");
            extra["build"] = json!("2.0.83");
            extra["utc_ms"] = json!(ms);
            extra["uptime_ms"] = json!(ms);
            extra["pid"] = json!(1);
            extra["seq"] = json!(seq);
            extra["dropped"] = json!(0);
            extra["operation"] = json!(op);
            extra["stage"] = json!(stage);
            extra.to_string()
        };
        let c_row = |op: &str, stage: &str, ms: u64, seq: u64, data: Value| {
            json!({ "schema": 72, "component": "engine", "build": "2.0.83", "utc_ms": ms, "uptime_ms": ms, "pid": 2, "seq": seq, "dropped": 0, "operation": op, "stage": stage, "data": data })
        };

        // 1. Healthy fast Wi-Fi copy to PC with recorded disk write -> no "Not known" line at all.
        let op1 = "36363636363636363636363636363631";
        let phone1 = make_phone(vec![
            summary().to_string(),
            p_row(op1, "transfer_timing", 50_000, 1, json!({"kind":"to_pc","outcome":"done","transport":"wifi","bytes":100_000_000,"prep_ms":100,"xfer_ms":4_800,"final_ms":100,"total_ms":5_000,"max_wait_ms":300,"retries":0,"route_changes":0,"verified":true})),
        ]);
        let pc1 = vec![
            c_row(op1, "pc_receive_end", 49_900, 1, json!({"bytes":100_000_000,"write_ms":250,"lock_wait_ms":10,"max_read_gap_ms":120})),
        ];
        let (md1, _) = compose(&Input { now_ms: 60_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc1, phone: Some(&phone1), phone_missing: None, records_file: Some("r.txt") });
        assert!(!md1.contains("**Not known:**"), "healthy to_pc Wi-Fi copy must omit Not known:\n{md1}");
        assert!(!md1.contains("which half of the Wi-Fi was slow"), "{md1}");

        // 2. Healthy Wi-Fi copy to iPhone (PC sends, writes nothing) -> no disk write time and no Wi-Fi half.
        let op2 = "36363636363636363636363636363632";
        let phone2 = make_phone(vec![
            summary().to_string(),
            p_row(op2, "transfer_timing", 50_000, 1, json!({"kind":"to_iphone","outcome":"done","transport":"wifi","bytes":100_000_000,"prep_ms":100,"xfer_ms":4_800,"final_ms":100,"total_ms":5_000,"max_wait_ms":300,"retries":0,"route_changes":0,"verified":true})),
        ]);
        let (md2, _) = compose(&Input { now_ms: 60_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone2), phone_missing: None, records_file: Some("r.txt") });
        assert!(!md2.contains("**Not known:**"), "healthy to_iphone copy must omit Not known:\n{md2}");
        assert!(!md2.contains("disk write time"), "to_iphone must never ask for PC disk write time:\n{md2}");
        assert!(!md2.contains("which half of the Wi-Fi was slow"), "{md2}");
    }

    #[test]
    fn b86_the_report_says_why_the_companion_ended_last() {
        let line = |rows: &[Value]| {
            let (md, _) = compose(&Input { asker: Asker::Pc, now_ms: 9_000_000, offset_min: 0, pc: &pc(), pc_rows: rows, phone: None, phone_missing: None, records_file: None });
            md.lines().find(|l| l.starts_with("| The Companion ended last |")).map(str::to_string)
        };
        let end = |ms, seq, data| pc_row("engine_end", ms, seq, data);
        assert_eq!(line(&[]), None);
        assert_eq!(line(&[end(60_000, 1, json!({ "reason": "update" })), end(120_000, 2, json!({ "reason": "quit" }))]).unwrap(),
                   "| The Companion ended last | - | 1970-01-01 00:02:00, Quit in the menu of its icon |");
        assert_eq!(line(&[end(180_000, 1, json!({ "reason": "no_word", "since": 60_000 }))]).unwrap(),
                   "| The Companion ended last | - | between 1970-01-01 00:01:00 and 1970-01-01 00:03:00, without a word: stopped from outside, by a setup or Task Manager, or a crash |");
    }

    /// The first try over mobile data: the report said "over an unrecorded way" and "not recorded" for the PC's network. And a copy that had
    /// waited two seconds for the answer to "already there" looked as if it began late.
    #[test]
    fn b86_the_report_knows_a_copy_from_outside_and_the_wait_for_an_answer() {
        let (outside, home) = ("36363636363636363636363636363631", "36363636363636363636363636363632");
        let copy = |op: &str, ms: u64, way: &str, mut more: Value| {
            for (k, v) in json!({ "schema": 72, "component": "iphone", "build": "2.0.86", "utc_ms": ms, "uptime_ms": ms, "pid": 1, "seq": ms / 1000, "dropped": 0, "operation": op, "stage": "transfer_timing",
                "kind": "to_pc", "outcome": "done", "transport": way, "route_seq": way, "bytes": 45_000_000, "prep_ms": 700, "xfer_ms": 39_000, "final_ms": 300, "total_ms": 40_000 }).as_object().unwrap() {
                more.as_object_mut().unwrap().entry(k.clone()).or_insert(v.clone());
            }
            more.to_string()
        };
        let said = |rows: Vec<String>| {
            let phone = parse_phone_body(std::iter::once(summary().to_string()).chain(rows).collect::<Vec<_>>().join("\n").as_bytes()).unwrap();
            let pc_rows = [json!({ "schema": 72, "component": "engine", "build": "2.0.86", "utc_ms": 101_000, "uptime_ms": 1, "pid": 2, "seq": 1, "dropped": 0, "operation": outside, "stage": "pc_network", "data": { "kind": "wifi", "link_mbps": 144 } })];
            compose(&Input { now_ms: 900_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc_rows, phone: Some(&phone), phone_missing: None, records_file: None }).0
        };
        let md = said(vec![copy(home, 50_000, "wifi", json!({ "total_ms": 10_000 })),
                           copy("36363636363636363636363636363633", 60_000, "wifi", json!({ "total_ms": 5_000, "route_seq": "wifi_away" })),
                           copy(outside, 800_000, "away", json!({ "answer_ms": 1_961 }))]);
        assert!(md.contains("**iPhone → PC, 45.0 MB from outside (Away), done in 40.0 s."), "{md}");
        assert!(md.contains("- **The PC's network:** Wi-Fi, 144 Mbit/s."), "{md}");
        assert!(md.contains("over Wi-Fi 4.5 to 4.5, from outside 1.1 to 1.1."), "a copy that went on from outside counts for neither: {md}");
        assert!(md.contains("A question waited 2.0 s for an answer, which isn't counted."), "{md}");
        let md = said(vec![copy(outside, 800_000, "away", json!({}))]);
        assert!(!md.contains("A question waited"), "{md}");
    }

    #[test]
    fn b86_the_report_says_how_away_stands_and_never_an_address() {
        let away = |ms, seq, state: &str, reason: &str| pc_row("away", ms, seq, json!({ "state": state, "reason": reason, "left": 43200 }));
        let line = |rows: &[Value]| {
            let (md, _) = compose(&Input { asker: Asker::Pc, now_ms: 9_000_000, offset_min: 0, pc: &pc(), pc_rows: rows, phone: None, phone_missing: None, records_file: None });
            md.lines().find(|l| l.starts_with("| Away |")).map(str::to_string)
        };
        assert_eq!(line(&[]), None, "never opened: no line about it");
        assert_eq!(line(&[away(60_000, 1, "open", "by_hand")]).unwrap(), "| Away | - | open since 00:01:00 |");
        let mut without_an_end = away(60_000, 1, "open", "by_hand");
        without_an_end["data"]["always"] = json!(true);
        assert_eq!(line(&[without_an_end]).unwrap(), "| Away | - | open since 00:01:00, always |");
        assert_eq!(line(&[away(60_000, 1, "open", "by_hand"), away(120_000, 2, "closed", "time")]).unwrap(), "| Away | - | closed by itself, 00:02:00 |");
        assert_eq!(line(&[away(60_000, 1, "closed", "clock_back")]).unwrap(), "| Away | - | stays closed, 00:01:00: clock back |");
        // Opened at 14:00 for 12 hours. The PC goes off at 22:00 and starts again at 09:00. Nobody closed it at 09:00, so the report doesn't say that.
        const HOUR: u64 = 3_600_000;
        let (state, reason) = crate::away::tests::said_at_the_start(11 * 3600);
        assert_eq!(line(&[away(14 * HOUR, 1, "open", "by_hand"), away(33 * HOUR, 2, state, reason)]).unwrap(),
                   "| Away | - | already closed when the Companion started at 09:00:00, because its time had run out while it was off |");
        // Back before the end: it goes on.
        let (state, reason) = crate::away::tests::said_at_the_start(2 * 3600);
        assert_eq!(line(&[away(14 * HOUR, 1, "open", "by_hand"), away(24 * HOUR, 2, state, reason)]).unwrap(), "| Away | - | open again since a restart, 00:00:00 |");
        let named = [away(60_000, 1, "open", "restart"), pc_row("away_name", 61_000, 2, json!({ "outcome": "bad_login" }))];
        assert_eq!(line(&named).unwrap(), "| Away | - | open again since a restart, 00:01:00 · name at Dynu: bad login |");
        // The records as they leave this PC: the words and the seconds stay, an address wouldn't.
        let kept = crate::nxlog::export_line("away", "", json!({ "state": "open", "reason": "by_hand", "left": 43200, "address": "203.0.113.7" })).unwrap();
        assert!(kept.contains("by_hand") && kept.contains("43200") && !kept.contains("203.0"), "{kept}");
        assert!(crate::nxlog::export_line("away_name", "", json!({ "outcome": "good" })).unwrap().contains("good"));
        let summary = clean_phone_summary(&json!({ "kind": "nx_report_summary", "away": "closed" })).unwrap();
        assert_eq!(summary["away"], "closed");
        assert!(clean_phone_summary(&json!({ "kind": "nx_report_summary", "away": "203.0.113.7" })).unwrap().get("away").is_none());
    }

    /// Build 83 (last points, #6): the Advanced row is omitted when off and shown only when an older app says "on".
    #[test]
    fn b83_lp6_advanced_row_shown_only_when_older_app_says_on() {
        let phone_off = parse_phone_body(summary().to_string().as_bytes()).unwrap();
        let (md_off, _) = compose(&Input { now_ms: 10_000, offset_min: 0, asker: Asker::Pc, pc: &pc(), pc_rows: &[], phone: Some(&phone_off), phone_missing: None, records_file: Some("r.txt") });
        assert!(!md_off.contains("| Advanced |"), "Advanced row must be omitted when off:\n{md_off}");

        let mut old_sum = summary();
        old_sum["advanced"] = json!(true);
        old_sum["saved_settings"] = json!(2);
        let phone_on = parse_phone_body(old_sum.to_string().as_bytes()).unwrap();
        let (md_on, _) = compose(&Input { now_ms: 10_000, offset_min: 0, asker: Asker::Pc, pc: &pc(), pc_rows: &[], phone: Some(&phone_on), phone_missing: None, records_file: Some("r.txt") });
        assert!(md_on.contains("| Advanced | on · 2 saved settings | off |"), "older app with Advanced on must still show the row:\n{md_on}");
    }

    /// Build 83 (last points, #9, #10, #11): space/disk errors follow the side that wrote the row,
    /// and 403 distinguishes access_withdrawn, refused_by_system, name, and phone-only 403.
    #[test]
    fn b83_lp9_10_11_side_scoped_space_disk_and_403_causes() {
        let make_phone = |lines: Vec<String>| parse_phone_body(lines.join("\n").as_bytes()).unwrap();
        let p_row = |op: &str, stage: &str, ms: u64, seq: u64, mut extra: Value| {
            extra["schema"] = json!(72);
            extra["component"] = json!("iphone");
            extra["build"] = json!("2.0.83");
            extra["utc_ms"] = json!(ms);
            extra["uptime_ms"] = json!(ms);
            extra["pid"] = json!(1);
            extra["seq"] = json!(seq);
            extra["dropped"] = json!(0);
            extra["operation"] = json!(op);
            extra["stage"] = json!(stage);
            extra.to_string()
        };
        let c_row = |op: &str, stage: &str, ms: u64, seq: u64, data: Value| {
            json!({ "schema": 72, "component": "engine", "build": "2.0.83", "utc_ms": ms, "uptime_ms": ms, "pid": 2, "seq": seq, "dropped": 0, "operation": op, "stage": stage, "data": data })
        };

        // #9a: transfer_error code 28 on copy to iPhone -> "not enough space on the iPhone", NOT PC.
        let op9a = "90909090909090909090909090909001";
        let phone9a = make_phone(vec![
            summary().to_string(),
            p_row(op9a, "transfer_error", 19_000, 1, json!({"code": 28})),
            p_row(op9a, "transfer_timing", 20_000, 2, json!({"kind":"to_iphone","outcome":"failed","transport":"usb","bytes":5_000_000,"total_ms":3_000})),
        ]);
        let (md9a, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone9a), phone_missing: None, records_file: Some("r.txt") });
        assert!(md9a.contains("not enough space on the iPhone"), "{md9a}");
        assert!(!md9a.contains("not enough space on the PC's disk"), "{md9a}");

        // #9b: transfer_error code 640 on copy to iPhone -> "not enough space on the iPhone".
        let op9b = "90909090909090909090909090909002";
        let phone9b = make_phone(vec![
            summary().to_string(),
            p_row(op9b, "transfer_error", 19_000, 1, json!({"code": 640})),
            p_row(op9b, "transfer_timing", 20_000, 2, json!({"kind":"to_iphone","outcome":"failed","transport":"wifi","bytes":5_000_000,"total_ms":3_000})),
        ]);
        let (md9b, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone9b), phone_missing: None, records_file: Some("r.txt") });
        assert!(md9b.contains("not enough space on the iPhone"), "{md9b}");
        assert!(!md9b.contains("not enough space on the PC's disk"), "{md9b}");

        // #9c: code 28 on non-to_iphone copy (e.g. local/other destination) -> "not enough space at the destination".
        let op9c = "90909090909090909090909090909003";
        let phone9c = make_phone(vec![
            summary().to_string(),
            p_row(op9c, "transfer_error", 19_000, 1, json!({"code": 69})),
            p_row(op9c, "transfer_timing", 20_000, 2, json!({"kind":"to_pc","outcome":"failed","transport":"wifi","bytes":5_000_000,"total_ms":3_000})),
        ]);
        let (md9c, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone9c), phone_missing: None, records_file: Some("r.txt") });
        assert!(md9c.contains("not enough space at the destination"), "{md9c}");
        assert!(!md9c.contains("not enough space on the PC's disk"), "{md9c}");

        // #9d: HTTP 507 in iPhone row on copy to PC -> PC disk full.
        let op9d = "90909090909090909090909090909004";
        let phone9d = make_phone(vec![
            summary().to_string(),
            p_row(op9d, "transfer_error", 19_000, 1, json!({"code": 507})),
            p_row(op9d, "transfer_timing", 20_000, 2, json!({"kind":"to_pc","outcome":"failed","transport":"usb","bytes":5_000_000,"total_ms":3_000})),
        ]);
        let (md9d, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone9d), phone_missing: None, records_file: Some("r.txt") });
        assert!(md9d.contains("not enough space on the PC's disk"), "{md9d}");

        // #10 (report side): `disk` from iPhone row says "the iPhone couldn't save the file", never names the PC.
        let op10 = "90909090909090909090909090909010";
        let phone10 = make_phone(vec![
            summary().to_string(),
            p_row(op10, "piece_failed", 19_000, 1, json!({"offset":0,"length":1_048_576,"duration_ms":20,"attempt":1,"reason":"disk","code":5})),
            p_row(op10, "transfer_timing", 20_000, 2, json!({"kind":"to_iphone","outcome":"failed","transport":"usb","bytes":1_048_576,"total_ms":1_000})),
        ]);
        let (md10, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone10), phone_missing: None, records_file: Some("r.txt") });
        assert!(md10.contains("the iPhone couldn't save the file"), "{md10}");
        assert!(!md10.contains("disk write error on the PC"), "iPhone disk error must never blame PC:\n{md10}");

        // #11a: PC filesystem_error 403 refused_by_system -> "Windows didn't allow it in that folder".
        let op11a = "90909090909090909090909090909011";
        let phone11a = make_phone(vec![
            summary().to_string(),
            p_row(op11a, "piece_failed", 19_000, 1, json!({"offset":0,"length":1024,"duration_ms":10,"attempt":1,"code":403})),
            p_row(op11a, "transfer_timing", 20_000, 2, json!({"kind":"to_pc","outcome":"failed","transport":"usb","bytes":1024,"total_ms":500})),
        ]);
        let pc11a = vec![c_row(op11a, "filesystem_error", 19_000, 1, json!({"status":403,"reason":"refused_by_system"}))];
        let (md11a, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc11a, phone: Some(&phone11a), phone_missing: None, records_file: Some("r.txt") });
        assert!(md11a.contains("Windows didn't allow it in that folder"), "{md11a}");
        assert!(!md11a.contains("access to the PC ended"), "{md11a}");
        assert!(!md11a.contains("the PC refused it (403)"), "{md11a}");

        // #11b: PC filesystem_error 403 name -> "the name has a character that Windows doesn't allow".
        let op11b = "90909090909090909090909090909012";
        let phone11b = make_phone(vec![
            summary().to_string(),
            p_row(op11b, "transfer_timing", 20_000, 2, json!({"kind":"to_pc","outcome":"failed","transport":"usb","bytes":1024,"total_ms":500})),
        ]);
        let pc11b = vec![c_row(op11b, "filesystem_error", 19_000, 1, json!({"status":403,"reason":"name"}))];
        let (md11b, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc11b, phone: Some(&phone11b), phone_missing: None, records_file: Some("r.txt") });
        assert!(md11b.contains("the name has a character that Windows doesn't allow"), "{md11b}");
        assert!(!md11b.contains("access to the PC ended"), "{md11b}");

        // #11c: PC filesystem_error 403 access_withdrawn -> "this iPhone's access to the PC ended".
        let op11c = "90909090909090909090909090909013";
        let phone11c = make_phone(vec![
            summary().to_string(),
            p_row(op11c, "transfer_timing", 20_000, 2, json!({"kind":"to_pc","outcome":"failed","transport":"usb","bytes":1024,"total_ms":500})),
        ]);
        let pc11c = vec![c_row(op11c, "filesystem_error", 19_000, 1, json!({"status":403,"reason":"access_withdrawn"}))];
        let (md11c, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &pc11c, phone: Some(&phone11c), phone_missing: None, records_file: Some("r.txt") });
        assert!(md11c.contains("this iPhone's access to the PC ended"), "{md11c}");

        // Build 84: what kept the old file in its place, after an answer (with its status) and after a copy inside the PC (without).
        for (stage, reason, words) in [("filesystem_error", "old_open", "a program on the PC had the old file open"),
                                       ("pc_copy_failed", "old_open", "a program on the PC had the old file open"),
                                       ("filesystem_error", "rule_changed", "this device may not do that in this folder of the PC"),
                                       ("rule_changed", "rule_changed", "this device may not do that in this folder of the PC"),
                                       ("filesystem_error", "old_write_protected", "the old file is write-protected on the PC")] {
            let mut data = json!({"reason":reason});
            if stage == "filesystem_error" { data["status"] = json!(403); }
            let (md, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[c_row(op11a, stage, 19_000, 1, data)], phone: Some(&phone11a), phone_missing: None, records_file: Some("r.txt") });
            assert!(md.contains(words), "{md}");
            for other in ["Windows didn't allow it", "access to the PC ended", "the PC refused it (403)"] { assert!(!md.contains(other), "{md}"); }
        }

        // #11d: 403 that only the iPhone wrote -> "the PC refused it (403)", NOT access ended.
        let op11d = "90909090909090909090909090909014";
        let phone11d = make_phone(vec![
            summary().to_string(),
            p_row(op11d, "piece_failed", 19_000, 1, json!({"offset":0,"length":1024,"duration_ms":10,"attempt":1,"code":403})),
            p_row(op11d, "transfer_timing", 20_000, 2, json!({"kind":"to_pc","outcome":"failed","transport":"usb","bytes":1024,"total_ms":500})),
        ]);
        let (md11d, _) = compose(&Input { now_ms: 25_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone11d), phone_missing: None, records_file: Some("r.txt") });
        assert!(md11d.contains("the PC refused it (403)"), "{md11d}");
        assert!(!md11d.contains("access to the PC ended"), "{md11d}");
    }

    /// Build 83 (29 December): a copy that failed because the Companion was closed and started again, as it happened.
    #[test]
    fn b83_a_restart_of_the_companion_is_named_and_not_the_wifi() {
        let make_phone = |lines: Vec<String>| parse_phone_body(lines.join("\n").as_bytes()).unwrap();
        let phone_rows = |outcome: &str, seq: &str| vec![
            summary().to_string(),
            // An older copy over both ways and one over the cable: neither says anything about the Wi-Fi alone.
            json!({"schema":72,"component":"iphone","utc_ms":10_000,"seq":1,"stage":"transfer_timing","operation":"b".repeat(32),"kind":"to_pc","outcome":"done","transport":"wifi","route_seq":"wifi_usb_wifi","bytes":3_112_000_000u64,"prep_ms":10,"xfer_ms":166_000,"final_ms":10,"total_ms":166_800}).to_string(),
            json!({"schema":72,"component":"iphone","utc_ms":20_000,"seq":2,"stage":"transfer_timing","operation":"c".repeat(32),"kind":"to_iphone","outcome":"done","transport":"usb","route_seq":"usb","bytes":406_000_000u64,"prep_ms":10,"xfer_ms":16_000,"final_ms":10,"total_ms":16_600}).to_string(),
            json!({"schema":72,"component":"iphone","utc_ms":98_600,"seq":3,"stage":"piece_failed","operation":"a".repeat(32),"code":409,"attempt":1}).to_string(),
            json!({"schema":72,"component":"iphone","utc_ms":100_000,"seq":4,"stage":"transfer_timing","operation":"a".repeat(32),"kind":"to_iphone","outcome":outcome,"transport":"wifi","route_seq":seq,"bytes":84_934_656u64,"prep_ms":5700,"xfer_ms":34_900,"final_ms":11_600,"total_ms":52_200,"retries":2,"retry_bytes":1_048_576,"max_wait_ms":11_600}).to_string(),
        ];
        let engine = |stage: &str, at: u64, op: &str, data: Value| json!({"schema":72,"component":"engine","utc_ms":at,"seq":at,"stage":stage,"operation":op,"data":data});
        let start = engine("lifecycle", 97_600, "", json!({"detail":"start v2.0.83 (dashboard port 8089, background true)"}));
        let refused = engine("root_changed", 98_700, &"a".repeat(32), json!({}));
        let page = |rows: &[Value], outcome: &str, seq: &str| {
            let phone = make_phone(phone_rows(outcome, seq));
            let (md, _) = compose(&Input { now_ms: 110_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: rows, phone: Some(&phone), phone_missing: None, records_file: None });
            md
        };
        let md = page(&[start.clone(), refused.clone()], "failed", "wifi");
        assert!(md.contains("**Cause:** NewExplorer Companion was closed or started again on the PC during the copy."), "{md}");
        assert!(!md.contains("slow Wi-Fi path"), "{md}");
        // It never came to the comparison.
        assert!(md.contains("after the last piece 11.6 s"), "{md}");
        assert!(!md.contains("checking 11.6 s"), "{md}");
        // 18.7 MB/s came from the cable.
        assert!(md.contains("over Wi-Fi 1.6 to 1.6"), "{md}");
        // Without a start in that time nobody knows more than that the PC's mark changed.
        let md = page(&[refused.clone()], "failed", "wifi");
        assert!(md.contains("**Cause:** the shared folder or NewExplorer Companion on the PC changed during the copy."), "{md}");
        // A slow Wi-Fi alone never makes a copy fail.
        let md = page(&[], "failed", "wifi");
        assert!(!md.contains("slow Wi-Fi path"), "{md}");
        // The same marks at the start of a copy that went well are no cause.
        let md = page(&[start, refused], "done", "wifi");
        assert!(!md.contains("NewExplorer Companion was closed"), "{md}");
    }

    /// Build 83 (29 December): 22 MB/s to the iPhone looked slow beside "over the cable 17 to 34", but the 34 were to the PC.
    #[test]
    fn b83_the_last_copies_count_only_the_same_direction() {
        let row = |n: u64, kind: &str, transport: &str, mb: u64| {
            json!({"schema":72,"component":"iphone","utc_ms":n * 100_000,"seq":n,"stage":"transfer_timing","operation":format!("{n:032x}"),"kind":kind,"outcome":"done","transport":transport,"route_seq":transport,"bytes":mb * 1_000_000,"total_ms":10_000}).to_string()
        };
        let page = |last: String| {
            let lines = vec![summary().to_string(), row(1, "to_pc", "usb", 340), row(2, "to_pc", "wifi", 50), row(3, "to_iphone", "usb", 220), row(4, "to_iphone", "wifi", 40), last];
            let phone = parse_phone_body(lines.join("\n").as_bytes()).unwrap();
            compose(&Input { now_ms: 510_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone), phone_missing: None, records_file: None }).0
        };
        let md = page(row(5, "to_iphone", "usb", 250));
        assert!(md.contains("The last copies PC → iPhone: over Wi-Fi 4.0 to 4.0, over the cable 22 to 25."), "{md}");
        let md = page(row(5, "to_pc", "usb", 360));
        assert!(md.contains("The last copies iPhone → PC: over Wi-Fi 5.0 to 5.0, over the cable 34 to 36."), "{md}");
        // A copy between two PC folders uses neither way.
        let md = page(row(5, "on_pc", "local", 5_000));
        assert!(md.contains("- **Speed:** 500.00 MB/s.\n"), "{md}");
        // That the cable is fast counts from both directions.
        let slow = vec![summary().to_string(), row(3, "to_iphone", "usb", 220), row(5, "to_pc", "wifi", 9)];
        let phone = parse_phone_body(slow.join("\n").as_bytes()).unwrap();
        let (md, _) = compose(&Input { now_ms: 510_000, offset_min: 0, asker: Asker::Iphone, pc: &pc(), pc_rows: &[], phone: Some(&phone), phone_missing: None, records_file: None });
        assert!(md.contains("slow Wi-Fi path (0.90 MB/s)"), "{md}");
    }
}
