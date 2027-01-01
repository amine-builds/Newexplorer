//! A small log file beside config.json (`companion.log`), so a failure on someone's PC shows its
//! cause afterwards: start-up, ports that couldn't be opened, PIN checks and the Wi-Fi link.
//! It never records a PIN, token or file name. It starts over at about 1 MB, keeping the old one
//! as `companion.old.log`.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_BYTES: u64 = 1024 * 1024;

static LOCK: Mutex<()> = Mutex::new(());

/// Where the log goes: beside config.json, or a private temp folder during tests (Build 83, section 5 rule 10).
pub fn path() -> PathBuf {
    #[cfg(test)]
    {
        static TEST_DIR: OnceLock<PathBuf> = OnceLock::new();
        let dir = TEST_DIR.get_or_init(|| {
            let d = std::env::temp_dir().join(format!(
                "nx-test-nxlog-{}-{}",
                std::process::id(),
                crate::crypto::generate_hex_id().unwrap_or_else(|_| "0".into())
            ));
            let _ = fs::create_dir_all(&d);
            d
        });
        return dir.join("companion.log");
    }
    #[cfg(not(test))]
    {
        crate::config::AppConfig::default_config_path().with_file_name("companion.log")
    }
}

/// Build 83 (section 5, rule 6): separate file for the PC's last 20 incidents (<= 16 KB each).
pub fn incidents_path() -> PathBuf {
    path().with_file_name("incidents.jsonl")
}

/// Build 85: the problems have a file of their own, so that a long copy doesn't push them out of the log.
pub fn problems_path() -> PathBuf {
    path().with_file_name("problems.jsonl")
}

use std::sync::{OnceLock, atomic::{AtomicU64, Ordering}, mpsc};
use std::time::{Duration, Instant};
use serde_json::{json,Value};
use crate::road::Road;

static LOST: AtomicU64 = AtomicU64::new(0);
static SEQ: AtomicU64 = AtomicU64::new(0);
static BOOT: OnceLock<Instant> = OnceLock::new();
/// A row for the log. `problem`: it also goes into the file of the problems.
enum Line { Row { row: Vec<u8>, problem: bool }, Flush(mpsc::Sender<()>) }
fn writer() -> &'static mpsc::SyncSender<Line> {
    static TX: OnceLock<mpsc::SyncSender<Line>> = OnceLock::new();
    TX.get_or_init(|| {
        let (tx,rx) = mpsc::sync_channel(256);
        let _ = std::thread::Builder::new().name("diagnostics".into()).spawn(move || {
            for line in rx {
                match line {
                    Line::Row { row, problem } => save(&row, problem),
                    Line::Flush(done) => { let _ = done.send(()); }
                }
            }
        });
        tx
    })
}

fn save(row: &[u8], problem: bool) {
    let _guard = LOCK.lock().unwrap_or_else(|p| p.into_inner());
    if append(&path(), row).is_err() { LOST.fetch_add(1, Ordering::Relaxed); }
    if problem { let _ = append_problem(&problems_path(), row); }
}

/// Build 85: the last problems, at most this many.
pub const MAX_PROBLEMS: usize = 200;
/// One kind of problem takes at most this many of them, so that a folder of a thousand refused files leaves room.
const MAX_SAME_PROBLEM: usize = 40;
const PROBLEM_FILE_BYTES: u64 = 192 * 1024;

fn append_problem(file: &std::path::Path, row: &[u8]) -> std::io::Result<()> {
    if let Some(dir) = file.parent() { fs::create_dir_all(dir)?; }
    OpenOptions::new().append(true).create(true).open(file)?.write_all(row)?;
    if fs::metadata(file)?.len() > PROBLEM_FILE_BYTES {
        let mut text = kept_problems(&fs::read_to_string(file)?).join("\n");
        text.push('\n');
        let tmp = file.with_extension("jsonl.tmp");
        fs::write(&tmp, text)?;
        fs::rename(&tmp, file)?;
    }
    Ok(())
}

/// The newest problems that stay: 200, and of one kind 40. Oldest first.
fn kept_problems(text: &str) -> Vec<String> {
    let mut seen: std::collections::HashMap<String, usize> = std::collections::HashMap::new();
    let mut kept: Vec<String> = Vec::new();
    for line in text.lines().rev() {
        let Some(clean) = clean_line(line) else { continue };
        let key = problem_key(&clean);
        let n = seen.entry(key).or_insert(0);
        if *n >= MAX_SAME_PROBLEM { continue; }
        *n += 1;
        kept.push(clean);
        if kept.len() == MAX_PROBLEMS { break; }
    }
    kept.reverse();
    kept
}

/// What makes two problems the same: the stage and the words and numbers that say what it was and where.
fn problem_key(line: &str) -> String {
    let v = serde_json::from_str::<Value>(line).unwrap_or(Value::Null);
    let data = &v["data"];
    ["reason", "status", "os", "src_file", "src_line", "doing"].iter()
        .fold(v["stage"].to_string(), |k, f| format!("{k}|{}", data[*f]))
}

fn append(file: &std::path::Path, row: &[u8]) -> std::io::Result<()> {
    if let Some(dir) = file.parent() { fs::create_dir_all(dir)?; }
    if fs::metadata(file).is_ok_and(|m| m.len() + row.len() as u64 > MAX_BYTES) {
        fs::rename(file, file.with_file_name("companion.old.log"))?;
    }
    OpenOptions::new().append(true).create(true).open(file)?.write_all(row)
}

pub fn op(s: &str) -> &str {
    if s.len()==32 && s.bytes().all(|b| b.is_ascii_hexdigit()) { s } else { "" }
}

fn entry(stage: &str, id: &str, fields: Value) -> Vec<u8> {
    let boot = BOOT.get_or_init(Instant::now);
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    let ms = now.as_millis() as u64;
    let mut buf = json!({"schema":72, "component":"engine","build":crate::self_update::build_name(),
        "utc_ms":ms,"uptime_ms":boot.elapsed().as_millis() as u64,"pid":std::process::id(),
        "seq":SEQ.fetch_add(1, Ordering::Relaxed), "dropped":LOST.load(Ordering::Relaxed),
        "operation":op(id), "stage":stage, "data":fields}).to_string().into_bytes();
    buf.push(b'\n');
    buf
}

// Only fixed stages, numbers and closed enums. Never pass display strings, paths, URLs or errors.
pub fn event(stage: &'static str, id: &str, fields: Value) {
    send(entry(stage, id, fields), false);
}

/// The same, written before this returns: for the last word before the end.
pub fn event_now(stage: &'static str, fields: Value) { save(&entry(stage, "", fields), false); }

fn send(row: Vec<u8>, problem: bool) {
    if writer().try_send(Line::Row { row, problem }).is_err() { LOST.fetch_add(1,Ordering::Relaxed); }
}

/// Build 85: what was changed in the PC's window, one line in the order of the other steps: what and how many, never a name.
pub fn window_step(doing: &'static str, count: usize) {
    event("step", "", json!({ "kind": "window", "doing": doing, "place": "pc", "count": count }));
}

/// Build 85: something that failed, with the file and the line in this program's code. It also goes into the file of
/// the problems, except when the item just isn't there: the iPhone asks that before each copy.
pub fn failed_at(stage: &'static str, id: &str, at: crate::fs_ops::Place, mut fields: Value) {
    fields["src_file"] = json!(source_name(at.file()));
    fields["src_line"] = json!(at.line());
    let problem = fields["reason"] != "not_found";
    send(entry(stage, id, fields), problem);
}

/// Build 85: `server` of `src/server.rs`. A path of the PC that built it never stays.
pub fn source_name(file: &str) -> String {
    let name = file.rsplit(['/', '\\']).next().unwrap_or("");
    word_of(name.strip_suffix(".rs").unwrap_or(name))
}

fn word_of(text: &str) -> String {
    text.chars().take(32).map(|c| if c.is_ascii_alphanumeric() { c } else { '_' }).collect()
}

/// Build 85: with the file and the thread. The threads' names are this program's own words.
pub fn panic_at(file: &str, line: u32, thread: Option<&str>) {
    save(&panic_row(file, line, thread), true);
}

/// Build 85: what the window may say that it was doing, and what kind of error it met. Anything else becomes "window" or "error".
const WINDOW_DOING: &[&str] = &[
    "open_folder", "search", "info", "checksum", "new_folder", "rename", "delete", "open_file", "copy", "compare", "duplicates",
    "zip", "unpack", "thumbnail", "export_log", "viewer", "transfer", "connect", "trust", "settings", "send_report", "clean_up",
    "status", "photos", "iphone", "open_page", "script", "window", "device", "clipboard", "away",
];
const WINDOW_ERRORS: &[&str] = &["answer", "type_error", "range_error", "reference_error", "syntax_error", "browser", "message", "error"];

/// Build 85: at most one a second and 200 a day, whatever the page does.
struct Limit { last: Option<u64>, day: u64, count: u32 }
impl Limit {
    fn take(&mut self, now_ms: u64) -> bool {
        let day = now_ms / 86_400_000;
        if self.day != day { self.day = day; self.count = 0; }
        if self.count >= 200 || self.last.is_some_and(|t| now_ms.saturating_sub(t) < 1000) { return false; }
        self.last = Some(now_ms);
        self.count += 1;
        true
    }
}
static WINDOW_LIMIT: Mutex<Limit> = Mutex::new(Limit { last: None, day: 0, count: 0 });

/// Build 85: `POST /_nx_ui/problem`, an error in the page of the window. Only numbers and words of the lists above are kept.
/// False when there were too many.
pub fn window_problem(body: &Value) -> bool {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64;
    if !WINDOW_LIMIT.lock().unwrap_or_else(|p| p.into_inner()).take(now) { return false; }
    send(entry("problem", "", window_fields(body)), true);
    true
}

pub(crate) fn window_fields(body: &Value) -> Value {
    let known = |key: &str, list: &[&'static str], other: &'static str| {
        body.get(key).and_then(Value::as_str).and_then(|w| list.iter().find(|x| **x == w).copied()).unwrap_or(other)
    };
    let number = |key: &str, most: u64| body.get(key).and_then(Value::as_u64).filter(|n| *n <= most);
    let mut data = json!({
        "kind": "window",
        "doing": known("doing", WINDOW_DOING, "window"),
        "place": known("place", &["pc", "iphone", "window"], "window"),
        "error": known("error", WINDOW_ERRORS, "error"),
    });
    if let Some(status) = number("status", 999) { data["status"] = json!(status); }
    for (key, file) in [("src_line", "src_file"), ("msg_line", "msg_file")] {
        if let Some(line) = number(key, 100_000).filter(|n| *n > 0) {
            data[key] = json!(line);
            data[file] = json!("app_js");
        }
    }
    if let Some(late) = number("late_ms", 120_000).filter(|n| *n > 1000) { data["late_ms"] = json!(late); }
    data
}

pub(crate) fn panic_row(file: &str, line: u32, thread: Option<&str>) -> Vec<u8> {
    entry("panic", "", json!({ "src_file": source_name(file), "src_line": line, "thread": word_of(thread.unwrap_or("unnamed")) }))
}

// Legacy lifecycle/health messages are assembled at their call sites from constants and counters.
pub fn log(line: &str) {
    event("lifecycle","",json!({"detail":line.chars().take(220).collect::<String>()}));
}

#[cfg(test)]
fn safe_line(line: &str) -> bool { clean_line(line).is_some() }

/// B76-05/13: one record exactly as the PC would export it (written, then cleaned), for tests.
#[cfg(test)]
pub(crate) fn export_line(stage: &str, id: &str, fields: Value) -> Option<String> {
    let line = String::from_utf8(entry(stage, id, fields)).ok()?;
    clean_line(line.trim_end())
}

fn token(s: &str, max: usize) -> bool {
    s.len() <= max && s.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

/// Short text written by this program from constants and counters (lifecycle and watchdog lines).
/// Anything that could be a path, an address or an account is refused.
fn safe_text(s: &str) -> bool {
    if s.len() > 220 || !s.bytes().all(|b| (0x20..0x7f).contains(&b)) || s.contains(['/', '\\', '@', '"']) {
        return false;
    }
    // Four groups of digits joined by dots read as an address.
    !s.split(|c: char| !(c.is_ascii_digit() || c == '.')).any(|w| w.split('.').filter(|p| !p.is_empty()).count() >= 4)
}

/// The fields of `data` that may hold text. Each carries fixed words this program writes, or random hex.
/// Build 75 review (FIX-13): `from` and `to` carry the route words of route events.
/// Build 76 (NX076-01): the timing record's engine, initiator, route history, workload and profile are
/// words too, and its run and trial ids are random hex.
/// Build 79 (NX079-03): `phase`, `reason`, `state`, `control` and `preferred` say what a job was doing, why
/// something was refused or given up, how it ended, who asked for it and the route wanted. The iPhone's
/// report keeps the same list (`NXDiagnosticsReport.wordFields`); a test compares the two.
pub const WORD_FIELDS: &[&str] = &[
    "kind", "outcome", "transport", "from", "to", "engine", "initiator", "route_seq", "workload", "profile", "run", "trial",
    "phase", "reason", "state", "control", "preferred",
    // Build 85: what was being done, on what kind of place, what kind of error, and the files of the code.
    "doing", "place", "error", "src_file", "msg_file", "thread",
];

/// Build 74 review: a record leaves the PC only as a copy rebuilt from known fields, each checked for
/// its type, so a line that passes the schema check can't carry anything extra.
fn clean_line(line: &str) -> Option<String> {
    if line.len() > 2048 { return None; }
    let v = serde_json::from_str::<Value>(line).ok()?;
    let o = v.as_object()?;
    if o.get("schema")? != 72 || !o.get("utc_ms")?.is_u64() || !o.get("seq")?.is_u64() { return None; }
    let mut out = serde_json::Map::new();
    for (key, value) in o {
        let keep = match key.as_str() {
            "schema" | "utc_ms" | "uptime_ms" | "pid" | "seq" | "dropped" => value.is_u64(),
            "component" => matches!(value.as_str(), Some("engine" | "window")),
            "build" => value.as_str().is_some_and(build_text),
            "operation" => value.as_str().is_some_and(|id| op(id) == id),
            "stage" => value.as_str().is_some_and(|st| !st.is_empty() && token(st, 48)),
            "detail" => value.as_str().is_some_and(safe_text),
            "data" => {
                let mut data = serde_json::Map::new();
                for (k, x) in value.as_object()? {
                    let fits = token(k, 32) && match x {
                        Value::Null | Value::Bool(_) | Value::Number(_) => true,
                        Value::String(t) if k == "detail" => safe_text(t),
                        // Only the fields that hold a closed set of words may be text.
                        Value::String(t) => WORD_FIELDS.contains(&k.as_str()) && word(t),
                        // B76-13: an adaptive job's piece sizes, a short list of numbers.
                        Value::Array(a) => k == "chunk_sizes" && a.len() <= 16 && a.iter().all(Value::is_u64),
                        _ => false,
                    };
                    if fits { data.insert(k.clone(), x.clone()); }
                }
                out.insert(key.clone(), Value::Object(data));
                continue;
            }
            _ => false,
        };
        if keep { out.insert(key.clone(), value.clone()); }
    }
    if !matches!(out.get("component").and_then(Value::as_str), Some("engine" | "window")) { return None; }
    Some(Value::Object(out).to_string())
}

/// `Newexplorer+123456`: the name of a program or library, a plus and a number.
fn frame(t: &str) -> bool {
    t.rsplit_once('+').is_some_and(|(name, offset)| {
        (1..=48).contains(&name.len()) && name.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-' | b'+'))
            && (1..=20).contains(&offset.len()) && offset.bytes().all(|b| b.is_ascii_digit())
    })
}

fn word(t: &str) -> bool {
    t.len() <= 32 && t.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn build_text(b: &str) -> bool {
    crate::self_update::named_version(b).is_some() || b.len() <= 20 && b.bytes().all(|c| c.is_ascii_digit() || c == b'.')
}

/// Build 80 (NX080-05): one of the iPhone's records as it may enter a report on this PC. Its fields sit at the top
/// level, not under `data`. The known fields are checked as in `clean_line`. Any other field is kept only when its
/// name is a token of at most 32 characters and its value a number, a boolean or null; text only for
/// `WORD_FIELDS` and `peer_build`, by the same rule as there. Everything else is dropped, `detail` too.
pub fn clean_phone_line(line: &str) -> Option<String> {
    if line.len() > MAX_INCIDENT_BYTES { return None; }
    let v = serde_json::from_str::<Value>(line).ok()?;
    let o = v.as_object()?;
    if o.get("schema")? != 72 || !o.get("utc_ms")?.is_u64() || !o.get("seq")?.is_u64()
        || o.get("component")?.as_str() != Some("iphone") {
        return None;
    }
    let mut out = serde_json::Map::new();
    for (key, value) in o {
        let keep = match key.as_str() {
            "schema" | "utc_ms" | "uptime_ms" | "pid" | "seq" | "dropped" => value.is_u64(),
            "component" => true,
            "build" => value.as_str().is_some_and(build_text),
            "operation" => value.as_str().is_some_and(|id| op(id) == id),
            "stage" => value.as_str().is_some_and(|st| !st.is_empty() && token(st, 48)),
            // The iPhone writes no `detail`; free text from it never enters a report.
            k => token(k, 32) && match value {
                Value::Null | Value::Bool(_) | Value::Number(_) => true,
                Value::String(t) => (WORD_FIELDS.contains(&k) || k == "peer_build") && word(t),
                // Build 85: the places of a crash as iOS gives them, a program's name and an offset.
                Value::Array(a) if key == "frames" => a.len() <= 12 && a.iter().all(|f| f.as_str().is_some_and(frame)),
                Value::Array(a) if key == "samples" => a.len() <= 64 && a.iter().all(|row| row.as_array().is_some_and(|cols| cols.len() <= 10 && cols.iter().all(Value::is_number))),
                _ => false,
            },
        };
        if keep { out.insert(key.clone(), value.clone()); }
    }
    if out.get("stage").and_then(Value::as_str) != Some("incident") && line.len() > 2048 { return None; }
    Some(Value::Object(out).to_string())
}

/// Build 74: the saved records, oldest first, after the writer has flushed. Only lines that pass
/// `clean_line` (schema 72, engine or window, known fields only) are kept, so nothing older or malformed leaves the PC.
pub fn rows() -> std::io::Result<Vec<String>> {
    let (tx,rx) = mpsc::channel();
    writer().try_send(Line::Flush(tx)).map_err(|_|std::io::Error::other("Log busy. Try again."))?;
    rx.recv_timeout(Duration::from_secs(3)).map_err(|_|std::io::Error::other("Log unavailable."))?;
    let _guard = LOCK.lock().unwrap_or_else(|p| p.into_inner());
    Ok(read_rows(&path()))
}

fn read_rows(file: &std::path::Path) -> Vec<String> {
    let mut rows=Vec::new();
    for name in ["companion.old.log","companion.log","window.old.log","window.log"] {
        let p=file.with_file_name(name);
        if fs::metadata(&p).is_ok_and(|m| m.len() <= MAX_BYTES + 4096) {
            if let Ok(text) = fs::read_to_string(p) {
                rows.extend(text.lines().filter_map(clean_line));
            }
        }
    }
    let inc = file.with_file_name("incidents.jsonl");
    if fs::metadata(&inc).is_ok_and(|m| m.len() <= (MAX_INCIDENTS as u64) * (MAX_INCIDENT_BYTES as u64) + 4096) {
        if let Ok(text) = fs::read_to_string(inc) {
            rows.extend(text.lines().filter_map(clean_incident_line));
        }
    }
    if let Ok(text) = fs::read_to_string(file.with_file_name("problems.jsonl")) {
        // Most of them are in the log too.
        let there: std::collections::HashSet<String> = rows.iter().cloned().collect();
        rows.extend(kept_problems(&text).into_iter().filter(|r| !there.contains(r)));
    }
    rows.sort_by_cached_key(|r| serde_json::from_str::<Value>(r).ok().and_then(|v|v["utc_ms"].as_u64()).unwrap_or(0));
    rows
}

/// Build 74: the same records as one JSONL text, for the iPhone's diagnostics report
/// (`GET /_nx/v1/diagnostics`). Empty when nothing is saved yet.
pub fn export_text() -> std::io::Result<String> {
    let mut text = String::new();
    for r in rows()? { text.push_str(&r); text.push('\n'); }
    Ok(text)
}

/// Build 75 (NX075-11): Settings > About > Log file > Export diagnostics. Writes the cleaned records to
/// `NewExplorer-Diagnostics.jsonl` beside the log and returns it with the record count. With nothing saved
/// yet the file is still written, empty, so the export never fails just for being early.
pub fn export() -> std::io::Result<(PathBuf, usize)> {
    let rows = rows()?;
    let _guard = LOCK.lock().unwrap_or_else(|p| p.into_inner());
    let file = write_export(&path(), &rows)?;
    Ok((file, rows.len()))
}

/// Writes through a staged file and a rename, so a failed export leaves neither a partial report nor the stage.
fn write_export(log: &std::path::Path, rows: &[String]) -> std::io::Result<PathBuf> {
    let result = log.with_file_name("NewExplorer-Diagnostics.jsonl");
    let stage = log.with_file_name(format!(".diag-{}", crate::crypto::generate_hex_id()?));
    let written = (|| {
        // Build 75 review (MED-06): on a fresh install the log folder may not exist yet.
        if let Some(dir) = log.parent() { fs::create_dir_all(dir)?; }
        let mut out = std::fs::File::create_new(&stage)?;
        for r in rows { writeln!(out, "{r}")?; }
        out.sync_all()?;
        drop(out);
        fs::rename(&stage, &result)
    })();
    if written.is_err() { let _ = fs::remove_file(&stage); }
    written?;
    Ok(result)
}


// MARK: - Build 83 (section 5, rules 6 & 7): Incidents (60 s ring buffer, 20 x 16 KB) and PC network info

pub const MAX_INCIDENTS: usize = 20;
pub const MAX_INCIDENT_BYTES: usize = 16 * 1024;
const RING_SECONDS: usize = 60;

#[derive(Clone, Debug)]
struct RingSample {
    utc_ms: u64,
    op: String,
    bytes: u64,
    write_ms: u64,
    lock_wait_ms: u64,
    max_read_gap_ms: u64,
    open_chunks: u32,
}

static INCIDENT_RING: Mutex<std::collections::VecDeque<RingSample>> = Mutex::new(std::collections::VecDeque::new());
/// Build 83 (repair 2.3): last incident timestamp per operation id (1 incident per copy per 60 s).
static LAST_INCIDENT_AT: OnceLock<Mutex<std::collections::HashMap<String, u64>>> = OnceLock::new();
const INCIDENT_COOLDOWN_MS: u64 = 60_000;

/// Records at most one 1-second snapshot into the in-memory ring buffer (last 60 seconds).
pub fn record_tick(operation: &str, bytes: u64, write_ms: u64, lock_wait_ms: u64, max_read_gap_ms: u64, open_chunks: u32) {
    let now_ms = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64;
    let Ok(mut ring) = INCIDENT_RING.lock() else { return };
    if ring.back().is_some_and(|last| now_ms.saturating_sub(last.utc_ms) < 950 && last.op == op(operation)) {
        return;
    }
    ring.push_back(RingSample {
        utc_ms: now_ms,
        op: op(operation).to_string(),
        bytes,
        write_ms,
        lock_wait_ms,
        max_read_gap_ms,
        open_chunks,
    });
    while ring.len() > RING_SECONDS {
        ring.pop_front();
    }
}

/// Saves an incident with up to the last 60 1-second snapshots to `incidents.jsonl` (max 20 incidents, <= 16 KB each).
/// Build 83 (repair 2.3): at most one incident per copy within 60 seconds (the first one).
pub fn record_incident(operation: &str, reason: &'static str, net_kind: Option<&'static str>, link_mbps: Option<u64>) {
    let now_ms = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64;
    let _ = record_incident_at_ms(&incidents_path(), operation, reason, net_kind, link_mbps, now_ms);
}

#[cfg(test)]
fn record_incident_at(inc_file: &std::path::Path, operation: &str, reason: &'static str, net_kind: Option<&'static str>, link_mbps: Option<u64>) {
    let now_ms = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64;
    let _ = record_incident_at_ms(inc_file, operation, reason, net_kind, link_mbps, now_ms);
}

fn record_incident_at_ms(
    inc_file: &std::path::Path,
    operation: &str,
    reason: &'static str,
    net_kind: Option<&'static str>,
    link_mbps: Option<u64>,
    now_ms: u64,
) -> bool {
    let op_id = op(operation).to_string();
    // Build 83 (repair 2.3): deduplicate to one incident per copy within 60 s (scoped by file + op so tests stay isolated).
    let dedup_key = format!("{}|{}", inc_file.display(), op_id);
    {
        if let Ok(mut last) = LAST_INCIDENT_AT.get_or_init(|| Mutex::new(std::collections::HashMap::new())).lock() {
            if let Some(&prev) = last.get(&dedup_key) {
                if now_ms >= prev && now_ms.saturating_sub(prev) < INCIDENT_COOLDOWN_MS {
                    return false;
                }
            }
            if last.len() > 256 {
                last.retain(|_, &mut ts| now_ms.saturating_sub(ts) < INCIDENT_COOLDOWN_MS * 5);
            }
            last.insert(dedup_key, now_ms);
        }
    }
    let cutoff = now_ms.saturating_sub(60_000);
    let mut samples: Vec<Value> = {
        let Ok(ring) = INCIDENT_RING.lock() else { return false };
        ring.iter()
            .filter(|s| s.utc_ms >= cutoff && (op_id.is_empty() || s.op.is_empty() || s.op == op_id))
            .map(|s| json!([s.utc_ms, s.bytes, s.write_ms, s.lock_wait_ms, s.max_read_gap_ms, s.open_chunks]))
            .collect()
    };
    let boot = BOOT.get_or_init(Instant::now);
    let build_line = |samps: &[Value]| -> String {
        let mut data = serde_json::Map::new();
        data.insert("reason".into(), json!(reason));
        data.insert("samples_count".into(), json!(samps.len()));
        if let Some(k) = net_kind {
            data.insert("kind".into(), json!(k));
        }
        if let Some(mbps) = link_mbps {
            data.insert("link_mbps".into(), json!(mbps));
        }
        data.insert("samples".into(), Value::Array(samps.to_vec()));
        json!({
            "schema": 72,
            "component": "engine",
            "build": crate::self_update::build_name(),
            "utc_ms": now_ms,
            "uptime_ms": boot.elapsed().as_millis() as u64,
            "pid": std::process::id(),
            "seq": SEQ.fetch_add(1, Ordering::Relaxed),
            "dropped": LOST.load(Ordering::Relaxed),
            "operation": op_id,
            "stage": "incident",
            "data": Value::Object(data)
        }).to_string()
    };
    let mut line = build_line(&samples);
    while line.len() >= MAX_INCIDENT_BYTES && !samples.is_empty() {
        samples.remove(0);
        line = build_line(&samples);
    }
    if line.len() >= MAX_INCIDENT_BYTES {
        return false;
    }
    let _guard = LOCK.lock().unwrap_or_else(|p| p.into_inner());
    let mut existing: Vec<String> = fs::read_to_string(inc_file)
        .map(|t| t.lines().filter_map(clean_incident_line).collect())
        .unwrap_or_default();
    existing.push(line);
    if existing.len() > MAX_INCIDENTS {
        let drop_n = existing.len() - MAX_INCIDENTS;
        existing.drain(0..drop_n);
    }
    if let Some(dir) = inc_file.parent() {
        let _ = fs::create_dir_all(dir);
    }
    let tmp = inc_file.with_extension("jsonl.tmp");
    let mut body = existing.join("\n");
    if !body.is_empty() {
        body.push('\n');
    }
    if fs::write(&tmp, body).is_ok() {
        let _ = fs::rename(&tmp, inc_file);
    }
    true
}

/// Sanitizes an incident line (schema 72, <= 16 KB, numeric-only sample arrays, allowlisted word fields).
pub fn clean_incident_line(line: &str) -> Option<String> {
    if line.len() > MAX_INCIDENT_BYTES { return None; }
    let v = serde_json::from_str::<Value>(line).ok()?;
    let o = v.as_object()?;
    if o.get("schema")? != 72 || !o.get("utc_ms")?.is_u64() || !o.get("seq")?.is_u64() { return None; }
    if o.get("stage").and_then(Value::as_str) != Some("incident") { return clean_line(line); }
    let mut out = serde_json::Map::new();
    for (key, value) in o {
        let keep = match key.as_str() {
            "schema" | "utc_ms" | "uptime_ms" | "pid" | "seq" | "dropped" => value.is_u64(),
            "component" => matches!(value.as_str(), Some("engine" | "window" | "iphone")),
            "build" => value.as_str().is_some_and(build_text),
            "operation" => value.as_str().is_some_and(|id| op(id) == id),
            "stage" => value.as_str() == Some("incident"),
            "data" => {
                let mut data = serde_json::Map::new();
                for (k, x) in value.as_object()? {
                    let fits = token(k, 32) && match x {
                        Value::Null | Value::Bool(_) | Value::Number(_) => true,
                        Value::String(t) => WORD_FIELDS.contains(&k.as_str()) && word(t),
                        Value::Array(arr) if k == "samples" && arr.len() <= 64 => {
                            arr.iter().all(|row| row.as_array().is_some_and(|cols| cols.len() <= 10 && cols.iter().all(Value::is_number)))
                        }
                        _ => false,
                    };
                    if fits { data.insert(k.clone(), x.clone()); }
                }
                out.insert(key.clone(), Value::Object(data));
                continue;
            }
            _ => false,
        };
        if keep { out.insert(key.clone(), value.clone()); }
    }
    Some(Value::Object(out).to_string())
}

/// Build 83 (section 5, rule 7): PC network kind ("wifi", "cable", "usb", "other") and link speed in Mbit/s,
/// queried on Windows via GetBestInterfaceEx + GetIfEntry2 (NEVER Wlan*, NEVER WinRT Wi-Fi, NEVER writes IP).
/// Build 84: the cable is known from the connection itself. Windows is asked only about a connection from the network.
/// Build 86: from outside it is asked too: it says how the PC itself hangs on its router.
pub fn pc_network_info(road: Road, local_addr: Option<std::net::SocketAddr>) -> (&'static str, Option<u64>) {
    #[cfg(windows)]
    let ask = query_windows_interface;
    #[cfg(not(windows))]
    let ask = |_| None;
    network_of(road, local_addr, ask)
}

/// `ask`: the kind of the connection that has this address, and its speed out and in.
fn network_of(road: Road, local_addr: Option<std::net::SocketAddr>, ask: impl Fn(std::net::IpAddr) -> Option<(u32, u64, u64)>) -> (&'static str, Option<u64>) {
    match road {
        Road::Cable => return ("usb", None),
        Road::Network | Road::Away => {}
        Road::ThisPc => return ("other", None),
    }
    let Some((if_type, tx_bps, rx_bps)) = local_addr.and_then(|a| ask(a.ip().to_canonical())) else { return ("other", None) };
    let kind = match if_type {
        71 => "wifi",   // IF_TYPE_IEEE80211
        6 => "cable",   // IF_TYPE_ETHERNET_CSMACD
        _ => "other",
    };
    let bps = [tx_bps, rx_bps].into_iter().find(|b| *b > 0 && *b < u64::MAX);
    (kind, bps.map(|b| b / 1_000_000).filter(|&m| m > 0))
}

#[cfg(windows)]
#[repr(C)]
struct MibIfRow2 {
    interface_luid: u64,
    interface_index: u32,
    interface_guid: [u8; 16],
    alias: [u16; 257],
    description: [u16; 257],
    physical_address_length: u32,
    physical_address: [u8; 32],
    permanent_physical_address: [u8; 32],
    mtu: u32,
    if_type: u32,
    tunnel_type: u32,
    media_type: u32,
    physical_medium_type: u32,
    access_type: u32,
    direction_type: u32,
    interface_and_oper_status_flags: u8,
    oper_status: u32,
    admin_status: u32,
    media_connect_state: u32,
    network_guid: [u8; 16],
    connection_type: u32,
    transmit_link_speed: u64,
    receive_link_speed: u64,
    stats: [u64; 18],
}

#[cfg(windows)]
fn query_windows_interface(ip: std::net::IpAddr) -> Option<(u32, u64, u64)> {
    #[link(name = "iphlpapi")]
    extern "system" {
        fn GetBestInterfaceEx(dest_addr: *const u8, best_if_index: *mut u32) -> u32;
        fn GetIfEntry2(row: *mut MibIfRow2) -> u32;
    }
    let mut if_index: u32 = 0;
    let rc = match ip {
        std::net::IpAddr::V4(v4) => {
            let mut sa = [0u8; 16];
            sa[0..2].copy_from_slice(&2u16.to_ne_bytes()); // AF_INET
            sa[4..8].copy_from_slice(&v4.octets());
            unsafe { GetBestInterfaceEx(sa.as_ptr(), &mut if_index) }
        }
        std::net::IpAddr::V6(v6) => {
            let mut sa = [0u8; 28];
            sa[0..2].copy_from_slice(&23u16.to_ne_bytes()); // AF_INET6
            sa[8..24].copy_from_slice(&v6.octets());
            unsafe { GetBestInterfaceEx(sa.as_ptr(), &mut if_index) }
        }
    };
    if rc != 0 || if_index == 0 {
        return None;
    }
    let mut row: MibIfRow2 = unsafe { std::mem::zeroed() };
    row.interface_index = if_index;
    if unsafe { GetIfEntry2(&mut row) } != 0 {
        return None;
    }
    Some((row.if_type, row.transmit_link_speed, row.receive_link_speed))
}

#[cfg(test)]
/// Days since 1970-01-01 to a calendar date (Howard Hinnant's algorithm).
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let y = yoe + era * 400 + if m <= 2 { 1 } else { 0 };
    (y, m, d)
}

#[cfg(test)]
mod tests {
    use super::civil_from_days;

    #[test]
    fn diagnostic_id_and_legacy_filter() {
        assert!(!super::safe_line("2026-01-01 private/photo.jpg"));
        let row = super::entry("read","/private/file.jpg",serde_json::json!({"bytes":42}));
        let line=std::str::from_utf8(&row).unwrap();
        assert!(!line.contains("private"));
        assert!(super::safe_line(line));
        assert_eq!(super::op("abcdef1234567890abcdef1234567890").len(),32);
    }
    #[test]
    fn b75_clean_line_keeps_the_transport_word() {
        let usb=r#"{"schema":72,"component":"engine","utc_ms":1,"seq":1,"stage":"phone_send","data":{"transport":"usb"}}"#;
        let old=r#"{"schema":72,"component":"engine","utc_ms":1,"seq":2,"stage":"phone_send","data":{"transport":"Wi-Fi"}}"#;
        assert!(super::clean_line(usb).unwrap().contains(r#""transport":"usb""#));
        // Build 74 wrote the human name, which the export dropped.
        assert!(!super::clean_line(old).unwrap().contains("transport"));
    }
    /// Build 76 (NX076-01): the timing record's context words survive the export; a path or a
    /// sentence in the same fields does not.
    #[test]
    fn b76_clean_line_keeps_timing_context_words_only() {
        let good=r#"{"schema":72,"component":"engine","utc_ms":1,"seq":1,"stage":"transfer_timing","data":{"engine":"pc_upload_v2","initiator":"pc","route_seq":"usb_wifi_usb","run":"0123456789abcdef0123456789abcdef","profile":"default","timing_v":2,"verified":true}}"#;
        let line=super::clean_line(good).unwrap();
        for word in [r#""engine":"pc_upload_v2""#, r#""initiator":"pc""#, r#""route_seq":"usb_wifi_usb""#,
                     r#""run":"0123456789abcdef0123456789abcdef""#, r#""profile":"default""#, r#""timing_v":2"#, r#""verified":true"#] {
            assert!(line.contains(word), "{word} missing from {line}");
        }
        let bad=r#"{"schema":72,"component":"engine","utc_ms":1,"seq":2,"stage":"transfer_timing","data":{"engine":"C:/Users/me/a.bin","workload":"my holiday photos","run":"x"}}"#;
        let line=super::clean_line(bad).unwrap();
        assert!(!line.contains("Users") && !line.contains("holiday"), "{line}");
        assert!(line.contains(r#""run":"x""#), "a short word is allowed; the parser ignores ids that aren't hex");
    }
    /// NX079-03: every field that may hold a word survives this PC's export, and the iPhone's report keeps
    /// the same ones; a path or a sentence in them does not survive.
    #[test]
    fn b79_both_reports_keep_the_same_words() {
        let phone = include_str!("../../App/DiagnosticsReport.swift");
        let list = phone.split("static let wordFields: Set<String> = [").nth(1).and_then(|t| t.split(']').next()).expect("the phone's list");
        let mut theirs: Vec<&str> = list.split('"').skip(1).step_by(2).collect();
        let mut ours = super::WORD_FIELDS.to_vec();
        theirs.sort_unstable();
        ours.sort_unstable();
        assert_eq!(ours, theirs);
        for field in super::WORD_FIELDS {
            let kept = super::export_line("save_end", &"a".repeat(32), serde_json::json!({ *field: "some_word" })).unwrap();
            assert!(kept.contains(&format!(r#""{field}":"some_word""#)), "{kept}");
            for bad in ["C:/Users/me/a.txt", "my holiday photos", "192.168.1.20", "a@b"] {
                assert!(!super::export_line("save_end", "", serde_json::json!({ *field: bad })).unwrap().contains(bad));
            }
        }
    }
    /// Build 85: an error says the file and the line of this program's code, also after `?`, and never a path of the PC
    /// that built it.
    #[test]
    fn b85_errors_say_where_in_the_code() {
        use crate::fs_ops::{said, FsError};
        fn by_question_mark() -> Result<(), FsError> {
            std::fs::read("/nx-not-there/holiday.jpg")?; let line = line!();
            unreachable!("{line}")
        }
        fn by_hand() -> FsError { FsError::Conflict(said("Item already exists.")) }
        let first = by_question_mark().unwrap_err();
        assert_eq!(super::source_name(first.place().file()), "nxlog");
        // Linux says 2, Windows 3, because the folder isn't there either.
        assert!(matches!(first.os(), Some(2 | 3)), "the system's number stays, also when the error became words: {:?}", first.os());
        assert!(first.place().line() > 0 && first.place().line() != by_hand().place().line());
        let row = super::export_line("filesystem_error", "", serde_json::json!({
            "status": 404, "os": first.os(), "reason": first.reason(),
            "src_file": super::source_name(first.place().file()), "src_line": first.place().line() })).unwrap();
        assert!(row.contains(r#""src_file":"nxlog""#) && row.contains(r#""reason":"not_found""#), "{row}");
        assert!(!row.contains("holiday"));
        for (file, name) in [("src/server.rs", "server"), ("C:\\Users\\somebody\\.cargo\\registry\\src\\a-1.0\\src\\lib.rs", "lib"),
                             ("/rustc/abc/library/core/src/cell.rs", "cell"), ("src/bin/my tool.rs", "my_tool"), ("", "")] {
            assert_eq!(super::source_name(file), name);
        }
    }

    #[test]
    fn b85_a_panic_says_the_file_and_the_thread() {
        let row = String::from_utf8(super::panic_row("src/server_copy.rs", 612, Some("nx-copy"))).unwrap();
        let clean = super::clean_line(row.trim_end()).unwrap();
        for part in [r#""stage":"panic""#, r#""src_file":"server_copy""#, r#""src_line":612"#, r#""thread":"nx_copy""#] {
            assert!(clean.contains(part), "{part} missing from {clean}");
        }
    }

    /// Build 85: the window sends words of a fixed list and numbers. Whatever else a page would send stays out.
    #[test]
    fn b85_the_window_writes_numbers_and_known_words_only() {
        let row = super::export_line("problem", "", super::window_fields(&serde_json::json!({
            "doing": "rename", "place": "pc", "error": "answer", "status": 409, "src_line": 1460, "msg_line": 1461, "late_ms": 3 }))).unwrap();
        for part in [r#""doing":"rename""#, r#""status":409"#, r#""src_line":1460"#, r#""src_file":"app_js""#, r#""msg_line":1461"#, r#""kind":"window""#] {
            assert!(row.contains(part), "{part} missing from {row}");
        }
        assert!(!row.contains("late_ms"));
        let row = super::export_line("problem", "", super::window_fields(&serde_json::json!({
            "doing": "Holiday_photos", "place": "Somebody", "error": "Cannot_open_Holiday", "status": "Holiday", "src_line": -3,
            "message": "Holiday.jpg", "msg_line": 999_999 }))).unwrap();
        assert!(!row.contains("oliday") && !row.contains("Somebody") && !row.contains("999"), "{row}");
        assert!(row.contains(r#""doing":"window""#) && row.contains(r#""error":"error""#), "{row}");
        let mut limit = super::Limit { last: None, day: 0, count: 0 };
        assert_eq!((0..400_000u64).step_by(500).filter(|ms| limit.take(*ms)).count(), 200, "every second one in time, and 200 a day");
        assert!(!limit.take(500_000) && limit.take(86_400_000), "a new day begins again");
    }

    /// Build 85: a thousand lines of a copy, or a folder of refused files, leave room for the other problems.
    #[test]
    fn b85_the_problems_have_their_own_file() {
        let dir=std::env::temp_dir().join(crate::crypto::generate_hex_id().unwrap());
        let file=dir.join("problems.jsonl");
        let row=|reason: &str, n: u64| super::entry("filesystem_error","",serde_json::json!({"reason":reason,"status":500,"item":n}));
        super::append_problem(&file,&row("conflict",0)).unwrap();
        for n in 0..300 { super::append_problem(&file,&row("io",n)).unwrap(); }
        super::append_problem(&file,&row("disk",1)).unwrap();
        let kept=super::kept_problems(&std::fs::read_to_string(&file).unwrap());
        assert_eq!(kept.len(),42);
        assert!(kept[0].contains("conflict") && kept[41].contains("disk"), "the first and the last one are still there");
        assert!(kept[40].contains(r#""item":299"#), "of the same kind the newest stay");
        // They are part of what the PC gives out, once each, also when the log has them.
        std::fs::write(dir.join("companion.log"), row("name",7)).unwrap();
        let mut both=std::fs::read(dir.join("companion.log")).unwrap();
        both.extend(row("link",8));
        std::fs::write(&file,both).unwrap();
        let rows=super::read_rows(&dir.join("companion.log"));
        assert_eq!(rows.len(),2, "{rows:?}");
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn rotation_is_bounded_twice() {
        let dir=std::env::temp_dir().join(crate::crypto::generate_hex_id().unwrap());
        let path=dir.join("companion.log");
        let row=vec![32;super::MAX_BYTES as usize];
        for _ in 0..3 { super::append(&path,&row).unwrap(); }
        assert_eq!(std::fs::read_dir(&dir).unwrap().count(),2);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn read_rows_keeps_only_safe_lines_in_time_order() {
        let dir=std::env::temp_dir().join(crate::crypto::generate_hex_id().unwrap());
        std::fs::create_dir_all(&dir).unwrap();
        let late=r#"{"schema":72,"component":"engine","utc_ms":20,"seq":1,"stage":"b"}"#;
        let early=r#"{"schema":72,"component":"window","utc_ms":10,"seq":0,"stage":"a"}"#;
        std::fs::write(dir.join("companion.log"),format!("{late}\nC:/private/photo.jpg\n")).unwrap();
        std::fs::write(dir.join("window.log"),format!("{early}\n")).unwrap();
        let rows=super::read_rows(&dir.join("companion.log"));
        let parsed: Vec<serde_json::Value> = rows.iter().map(|r| serde_json::from_str(r).unwrap()).collect();
        let want: Vec<serde_json::Value> = [early, late].iter().map(|r| serde_json::from_str(r).unwrap()).collect();
        assert_eq!(parsed, want);
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn exported_records_keep_only_known_fields() {
        let line = r#"{"schema":72,"component":"engine","build":"2.0.74","utc_ms":5,"seq":1,"stage":"phone_reply","operation":"abcdef1234567890abcdef1234567890","path":"C:/Users/amine/photo.jpg","note":"secret","data":{"item":1,"status":201,"name":"photo.jpg","where":"C:/x","list":[1],"outcome":"arrived","kind":"NotFound","item_name":"photo","detail":"start v2.0.74"}}"#;
        let clean = super::clean_line(line).unwrap();
        let v: serde_json::Value = serde_json::from_str(&clean).unwrap();
        assert!(v.get("path").is_none() && v.get("note").is_none());
        assert_eq!(v["operation"], "abcdef1234567890abcdef1234567890");
        assert_eq!(v["data"], serde_json::json!({"item":1,"status":201,"outcome":"arrived","kind":"NotFound","detail":"start v2.0.74"}));
        assert!(!clean.contains("photo") && !clean.contains("secret") && !clean.contains("C:"));
        // A wrong type, a made-up operation or a path in a detail is dropped, not passed on.
        let odd = r#"{"schema":72,"component":"window","utc_ms":5,"seq":1,"stage":"watchdog","operation":"../x","pid":"9","detail":"opened \\\\server\\share"}"#;
        let v: serde_json::Value = serde_json::from_str(&super::clean_line(odd).unwrap()).unwrap();
        assert!(v.get("operation").is_none() && v.get("pid").is_none() && v.get("detail").is_none());
        assert!(super::clean_line(r#"{"schema":72,"component":"iphone","utc_ms":5,"seq":1}"#).is_none());
        assert!(!super::safe_text("bound to 192.168.1.20:8443"));
        assert!(super::safe_text("PIN check over USB: accepted in 12 ms"));
    }

    /// Build 75 (NX075-11): the Settings export keeps the route words and drops paths, user names,
    /// addresses and secrets, with records and with none.
    #[test]
    fn b75_settings_export_keeps_routes_and_drops_private_text() {
        let dir = std::env::temp_dir().join(crate::crypto::generate_hex_id().unwrap());
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("companion.log");

        // No records yet: a valid, empty report and no staged file left behind.
        let empty = super::read_rows(&log);
        let file = super::write_export(&log, &empty).unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "");

        let usb = r#"{"schema":72,"component":"engine","utc_ms":1,"seq":0,"stage":"route_switch","data":{"transport":"usb","item":1,"host":"amine-pc"}}"#;
        let wifi = r#"{"schema":72,"component":"window","utc_ms":2,"seq":1,"stage":"route_switch","data":{"transport":"wifi","code":2,"ip":"192.168.1.20"}}"#;
        let leaky = r#"{"schema":72,"component":"engine","utc_ms":3,"seq":2,"stage":"pin","user":"amine","token":"abc","data":{"detail":"saved C:/Users/amine/photo.jpg","password":"hunter2","transport":"C:/x"}}"#;
        std::fs::write(&log, format!("{usb}\n{leaky}\nC:/Users/amine/secret.txt\n")).unwrap();
        std::fs::write(dir.join("window.log"), format!("{wifi}\n")).unwrap();
        let rows = super::read_rows(&log);
        let file = super::write_export(&log, &rows).unwrap();
        let text = std::fs::read_to_string(&file).unwrap();
        let parsed: Vec<serde_json::Value> = text.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
        assert_eq!(parsed.len(), 3);
        assert_eq!(parsed[0]["data"]["transport"], "usb");
        assert_eq!(parsed[1]["data"]["transport"], "wifi");
        for private in ["amine", "192.168", "hunter2", "C:", "Users", "token", "password", "secret"] {
            assert!(!text.contains(private), "{private} leaked: {text}");
        }
        let staged = std::fs::read_dir(&dir).unwrap().filter_map(Result::ok)
            .filter(|e| e.file_name().to_string_lossy().starts_with(".diag-")).count();
        assert_eq!(staged, 0);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn b75r_route_events_keep_from_and_to_through_the_export() {
        let dir = std::env::temp_dir().join(crate::crypto::generate_hex_id().unwrap()).join("NewExplorer");
        // MED-06: the folder does not exist yet, as on a fresh install.
        assert!(!dir.exists());
        let log = dir.join("companion.log");
        let file = super::write_export(&log, &[]).unwrap();
        assert_eq!(std::fs::read_to_string(&file).unwrap(), "");

        let switched = r#"{"schema":72,"component":"engine","utc_ms":1,"seq":0,"stage":"route_switched","data":{"from":"usb","to":"wifi","switches":1}}"#;
        let refused = r#"{"schema":72,"component":"engine","utc_ms":2,"seq":1,"stage":"route_refused","data":{"to":"C:/Users/amine"}}"#;
        let waiting = r#"{"schema":72,"component":"engine","utc_ms":3,"seq":2,"stage":"route_reconnecting","data":{"from":"wifi"}}"#;
        std::fs::write(&log, format!("{switched}\n{refused}\n{waiting}\n")).unwrap();
        let rows = super::read_rows(&log);
        let text = std::fs::read_to_string(super::write_export(&log, &rows).unwrap()).unwrap();
        let parsed: Vec<serde_json::Value> = text.lines().map(|l| serde_json::from_str(l).unwrap()).collect();
        assert_eq!(parsed[0]["data"], serde_json::json!({"from":"usb","to":"wifi","switches":1}));
        assert_eq!(parsed[1]["data"], serde_json::json!({}), "a path is never a route word");
        assert_eq!(parsed[2]["data"], serde_json::json!({"from":"wifi"}));
        assert!(!text.contains("amine"));
        std::fs::remove_dir_all(dir.parent().unwrap()).unwrap();
    }

    #[test]
    fn writing_a_record_stays_cheap() {
        // The best of 200 short rounds counts: a busy machine makes a round slower, but never faster than the work is.
        let best = (0..200).map(|round| {
            let started = std::time::Instant::now();
            for i in 0..100 { let _ = super::entry("overhead", "", serde_json::json!({"item": round * 100 + i})); }
            started.elapsed()
        }).min().unwrap();
        // About 50 microseconds a record at most, even on a slow CI machine.
        assert!(best < std::time::Duration::from_millis(5), "{best:?}");
    }
    #[test]
    fn dates_come_out_right() {
        assert_eq!(civil_from_days(0), (1970, 1, 1));
        assert_eq!(civil_from_days(20_800), (2026, 12, 13));
        assert_eq!(civil_from_days(11_016), (2000, 2, 29));
    }

    #[test]
    fn b83_tests_write_into_isolated_temp_folder_automatically() {
        let p = super::path();
        assert!(p.starts_with(std::env::temp_dir()), "test log must be in temp_dir, got {p:?}");
        assert!(p.to_string_lossy().contains("nx-test-nxlog-"));
    }

    #[test]
    fn b83_incidents_keep_last_20_capped_at_16kb() {
        let dir = std::env::temp_dir().join(format!("nx-inc-test-{}", crate::crypto::generate_hex_id().unwrap()));
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("companion.log");
        let inc = dir.join("incidents.jsonl");
        let op = "a".repeat(32);
        for i in 0..5u64 {
            super::record_tick(&op, i * 1000, i * 10, i, i * 5, 2);
        }
        for i in 0..25u32 {
            let distinct_op = format!("{:032x}", i + 1);
            super::record_incident_at(&inc, &distinct_op, "stall_10s", Some("wifi"), Some(144));
        }
        let text = std::fs::read_to_string(&inc).unwrap();
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines.len(), super::MAX_INCIDENTS, "must cap at 20 incidents");
        for l in &lines {
            assert!(l.len() <= super::MAX_INCIDENT_BYTES);
            assert!(super::clean_incident_line(l).is_some());
        }
        let rows = super::read_rows(&log);
        assert_eq!(rows.len(), 20);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn b83_pc_network_info_and_no_wlan_or_winrt_wifi_calls() {
        use crate::road::Road;
        let loop_addr: std::net::SocketAddr = "127.0.0.1:8088".parse().unwrap();
        // Build 84: the way decides, never the address. Something else on this PC has the same address as the cable.
        assert_eq!(super::pc_network_info(Road::Cable, Some(loop_addr)), ("usb", None));
        assert_eq!(super::pc_network_info(Road::Cable, None), ("usb", None));
        assert_eq!(super::pc_network_info(Road::ThisPc, Some(loop_addr)), ("other", None));
        assert_eq!(super::pc_network_info(Road::Network, Some(loop_addr)).0, "other");
        assert_eq!(super::pc_network_info(Road::Network, None), ("other", None));
        #[cfg(windows)]
        {
            assert_eq!(std::mem::size_of::<super::MibIfRow2>(), 1352);
            let got = super::query_windows_interface(std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST));
            assert!(got.is_some(), "GetBestInterfaceEx + GetIfEntry2 must work on Windows loopback");
            assert_eq!(got.unwrap().0, 24, "loopback interface type is IF_TYPE_SOFTWARE_LOOPBACK (24)");
        }
        // Static guard (rule 7): no Wlan* API or WinRT Wi-Fi class anywhere in Companion/src.
        let src_dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        for entry in std::fs::read_dir(&src_dir).unwrap().flatten() {
            let p = entry.path();
            if p.extension().and_then(|e| e.to_str()) == Some("rs")
                && p.file_name().and_then(|n| n.to_str()) != Some("nxlog.rs")
            {
                let content = std::fs::read_to_string(&p).unwrap_or_default();
                assert!(!content.contains("WlanOpenHandle") && !content.contains("WlanQueryInterface") && !content.contains("WiFiAdapter"),
                        "forbidden Wlan/WinRT Wi-Fi call in {p:?}");
            }
        }
    }

    /// Build 86: a copy from outside has the PC's own network in its records too, as one at home.
    #[test]
    fn b86_a_copy_from_outside_knows_the_pcs_network() {
        use crate::road::Road;
        let wifi = |ip: std::net::IpAddr| (ip == std::net::Ipv4Addr::new(192, 168, 1, 50)).then_some((71, 144_000_000, 72_000_000));
        let here = Some("192.168.1.50:8446".parse().unwrap());
        for road in [Road::Network, Road::Away] {
            assert_eq!(super::network_of(road, here, wifi), ("wifi", Some(144)), "{road:?}");
            assert_eq!(super::network_of(road, Some("[::ffff:192.168.1.50]:8446".parse().unwrap()), wifi), ("wifi", Some(144)));
            assert_eq!(super::network_of(road, Some("[2001:db8::5]:8446".parse().unwrap()), |_| Some((6, u64::MAX, 1_000_000_000))), ("cable", Some(1000)));
            assert_eq!(super::network_of(road, None, wifi), ("other", None));
        }
        assert_eq!(super::network_of(Road::ThisPc, here, wifi), ("other", None));
        assert_eq!(super::network_of(Road::Cable, here, wifi), ("usb", None));
    }

    /// Build 83 (repair 2.3): four failures of the same copy within 60 s produce one incident (the first);
    /// another copy at the same time gets its own; the same copy 61 s later gets a second.
    #[test]
    fn b83_r23_one_incident_per_copy_within_60s_then_second_after_61s() {
        let dir = std::env::temp_dir().join(format!("nx-b83-r23-{}", crate::crypto::generate_hex_id().unwrap()));
        std::fs::create_dir_all(&dir).unwrap();
        let inc_file = dir.join("incidents.jsonl");
        let op_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
        let op_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
        let t0 = 1_760_000_000_000u64;

        // Four pieces of copy A fail at once -> only the first writes an incident.
        assert!(super::record_incident_at_ms(&inc_file, op_a, "body_ended", Some("wifi"), Some(300), t0));
        assert!(!super::record_incident_at_ms(&inc_file, op_a, "timed_out", Some("wifi"), Some(300), t0 + 10));
        assert!(!super::record_incident_at_ms(&inc_file, op_a, "body_ended", Some("wifi"), Some(300), t0 + 20));
        assert!(!super::record_incident_at_ms(&inc_file, op_a, "cancelled", Some("wifi"), Some(300), t0 + 500));

        // Copy B at the same time gets its own incident.
        assert!(super::record_incident_at_ms(&inc_file, op_b, "timed_out", Some("cable"), Some(1000), t0 + 100));

        // Copy A 61 seconds later gets a second incident.
        assert!(super::record_incident_at_ms(&inc_file, op_a, "stall_10s", Some("wifi"), Some(300), t0 + 61_000));

        let rows: Vec<serde_json::Value> = std::fs::read_to_string(&inc_file)
            .unwrap()
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();
        assert_eq!(rows.len(), 3, "expected 3 total incidents: 1st A, 1st B, 2nd A after 61 s");
        assert_eq!(rows[0]["operation"], op_a);
        assert_eq!(rows[0]["data"]["reason"], "body_ended");
        assert_eq!(rows[0]["data"]["kind"], "wifi");
        assert_eq!(rows[0]["data"]["link_mbps"], 300);
        assert_eq!(rows[1]["operation"], op_b);
        assert_eq!(rows[1]["data"]["reason"], "timed_out");
        assert_eq!(rows[2]["operation"], op_a);
        assert_eq!(rows[2]["data"]["reason"], "stall_10s");

        let _ = std::fs::remove_dir_all(&dir);
    }

}
