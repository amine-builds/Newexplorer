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

/// Where the log goes: beside config.json.
pub fn path() -> PathBuf {
    crate::config::AppConfig::default_config_path().with_file_name("companion.log")
}

use std::sync::{OnceLock, atomic::{AtomicU64, Ordering}, mpsc};
use std::time::{Duration, Instant};
use serde_json::{json,Value};

static LOST: AtomicU64 = AtomicU64::new(0);
static SEQ: AtomicU64 = AtomicU64::new(0);
static BOOT: OnceLock<Instant> = OnceLock::new();
enum Line { Row(Vec<u8>), Flush(mpsc::Sender<()>) }
fn writer() -> &'static mpsc::SyncSender<Line> {
    static TX: OnceLock<mpsc::SyncSender<Line>> = OnceLock::new();
    TX.get_or_init(|| {
        let (tx,rx) = mpsc::sync_channel(256);
        let _ = std::thread::Builder::new().name("diagnostics".into()).spawn(move || {
            for line in rx {
                match line {
                    Line::Row(row) => save(&row),
                    Line::Flush(done) => { let _ = done.send(()); }
                }
            }
        });
        tx
    })
}

fn save(row: &[u8]) {
    let _guard = LOCK.lock().unwrap_or_else(|p| p.into_inner());
    if append(&path(), row).is_err() { LOST.fetch_add(1, Ordering::Relaxed); }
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
    if writer().try_send(Line::Row(entry(stage,id,fields))).is_err() { LOST.fetch_add(1,Ordering::Relaxed); }
}

pub fn panic_at(line: u32) { save(&entry("panic","",json!({"source_line":line}))); }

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
    if line.len() > 2048 { return None; }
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
                _ => false,
            },
        };
        if keep { out.insert(key.clone(), value.clone()); }
    }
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
}
