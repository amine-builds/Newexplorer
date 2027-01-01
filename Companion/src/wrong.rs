//! Build 85: the first part of the report, "What went wrong". For each problem it says what was being done, why it failed, what
//! had been done before, and the place in the code, the newest first. The same problems stand together with how often.
//!
//! It is made from numbers and fixed words only, which this file turns into sentences. No name, path, address or network, and
//! never the text of an error.

use serde_json::Value;

use crate::report::{date_time, field, is_phone, num, op_id_of, stage, text, utc, Input};

/// The most problems that are told in full.
const SHOWN: usize = 25;
/// What was done before a problem: this many steps, not older than this.
const STEPS: usize = 6;
const STEPS_MS: u64 = 10 * 60 * 1000;
/// Both clocks are rarely more than this apart.
const NEAR_MS: u64 = 5000;

/// The stages that the PC writes for something that failed, with a reason word.
const PC_FAILURES: &[&str] = &["filesystem_error", "pc_copy_failed"];

// MARK: - Words

/// "Opening a folder", from the word in the log.
pub fn doing_words(word: &str) -> String {
    let known = match word {
        "open_folder" => "Opening a folder",
        "refresh" => "Refreshing a folder",
        "restore" => "Opening the folders of the last time",
        "open_file" => "Opening a file",
        "rename" => "Renaming",
        "batch_rename" => "Renaming several items",
        "delete" => "Deleting",
        "new_folder" => "Making a new folder",
        "new_file" => "Making a new file",
        "save" => "Saving a file in the editor",
        "save_copy" => "Saving a copy of a file",
        "copy" => "Copying",
        "move" => "Moving",
        "transfer" => "A transfer",
        "paste" => "Pasting",
        "cut" => "Cutting",
        "zip" => "Making a ZIP",
        "unpack" => "Unpacking an archive",
        "share" => "Sharing",
        "info" => "Reading the details",
        "checksum" => "Making a checksum",
        "search" => "Searching",
        "connect" => "Connecting",
        "switch_way" => "Changing the way of the connection",
        "disconnect" => "Disconnecting",
        "pair" => "Pairing with a PC",
        "trust" => "Changing who is trusted",
        "add_folder" => "Adding a folder",
        "list_shares" => "Listing the shared folders of a server",
        "photos" => "Reading the photos",
        "viewer" => "Showing a file",
        "scad" => "Working on an OpenSCAD file",
        "gcode" => "Showing a G-code file",
        "thumbnail" => "Making a small picture",
        "compare" => "Comparing folders",
        "duplicates" => "Looking for duplicates",
        "settings" => "Changing a setting",
        "send_report" => "Sending the report",
        "export_log" => "Exporting the records",
        "update_pc" => "Updating the Companion",
        "clean_up" => "Removing leftovers",
        "status" => "Asking for the state",
        "open_page" => "Opening the project's page",
        "serve" => "Answering the PC",
        "cable" => "Starting the cable",
        "wifi_link" => "Holding the Wi-Fi link",
        "device" => "Reading a device's details",
        "clipboard" => "Sending text",
        "away" => "Changing something about Away",
        "tab" => "Changing the tab",
        "view" => "Changing the view",
        "select" => "Selecting",
        "sheet" => "Opening a page",
        "front" => "Coming to the front",
        "behind" => "Going behind another app",
        "script" => "The window's own page",
        "iphone" => "Asking the iPhone",
        "window" => "Working in the PC's window",
        _ => "",
    };
    if !known.is_empty() {
        return known.into();
    }
    if word.is_empty() { "Something".into() } else { capital(&word.replace('_', " ")) }
}

fn capital(t: &str) -> String {
    let mut c = t.chars();
    c.next().map(|f| f.to_uppercase().collect::<String>() + c.as_str()).unwrap_or_default()
}

fn small(t: &str) -> String {
    let mut c = t.chars();
    c.next().map(|f| f.to_lowercase().collect::<String>() + c.as_str()).unwrap_or_default()
}

pub fn place_words(word: &str) -> &'static str {
    match word {
        "iphone" => "on the iPhone",
        "icloud" => "in iCloud Drive",
        "pc" => "on the PC",
        "smb" => "on a network drive (SMB)",
        "sftp" => "on an SFTP server",
        "webdav" => "on a WebDAV server",
        "server" => "on a server",
        "photos" => "in Photos",
        "archive" => "in an archive",
        "window" => "in the PC's window",
        "mixed" => "between two places",
        _ => "",
    }
}

pub fn way_words(word: &str) -> &'static str {
    match word {
        "usb" | "cable" => "over the cable",
        "wifi" => "over Wi-Fi",
        "away" => "from outside",
        "smb" => "over SMB",
        "sftp" => "over SFTP",
        "webdav" => "over WebDAV",
        "local" => "on the iPhone itself",
        _ => "",
    }
}

fn reason_words(word: &str) -> &'static str {
    match word {
        "conflict" | "name_taken" => "something with that name is already there",
        "not_found" => "it isn't there any more",
        "refused_by_system" => "the system didn't allow it there",
        "refused" => "it was refused",
        "in_use" => "a program on the PC has it open",
        "old_open" => "a program on the PC has the old file open",
        "old_write_protected" => "the old file is write-protected on the PC",
        "outside_root" => "it is outside of the shared folder",
        "root_itself" => "it is the shared folder itself",
        "link" => "it is a link, and links aren't followed",
        "name" => "the name isn't allowed there",
        "disk_full" | "pc_full" => "there isn't enough space on the PC",
        "phone_full" => "there isn't enough space on the iPhone",
        "server_full" => "there isn't enough space on the server",
        "revision_changed" | "destination_changed" | "changed" => "it had changed in the meantime",
        "source_changed" => "the original changed during the copy",
        "root_changed" | "other_folder" => "the PC shares another folder now, or the Companion was started again",
        "place-closed" => "this device doesn't open this folder of the PC any more",
        "place-gone" => "this folder isn't on the PC now",
        "level" | "rule_changed" => "this device may not do that in this folder of the PC",
        "access_withdrawn" | "not_trusted" => "this iPhone's access to the PC has ended",
        "checksum_mismatch" => "the copy wasn't the same as the original",
        "unverified" => "the copy couldn't be compared with the original",
        "body_ended" | "connection_lost" => "the connection ended in the middle",
        "timed_out" | "no_answer" => "there was no answer in time",
        "cant_connect" => "nothing answered at that address",
        "offline" => "the iPhone has no network",
        "cable_out" => "the cable was pulled out or went to sleep",
        "certificate" => "the PC showed another certificate than the paired one",
        "other_key" => "the server showed another key than the saved one",
        "wrong_password" => "the password or the user name was wrong",
        "damaged" => "the file is damaged or incomplete",
        "no_photo_access" => "the iPhone doesn't allow NewExplorer to see the photos",
        "no_access" => "iOS doesn't give access to it any more",
        "unsupported" => "that isn't supported there",
        "read_only" => "it can only be read there",
        "too_large" => "it is too large for this",
        "shutting_down" => "the Companion was closing",
        "bad_request" => "the PC couldn't use the request",
        "disk" | "io" => "the disk reported an error",
        "stopped" | "cancelled" => "it was stopped",
        "background_stopped" => "iOS stopped it in the background",
        _ => "",
    }
}

/// The numbers of iOS that come often, in words.
fn system_words(error: &str, code: i64, place: &str, doing: &str) -> &'static str {
    // On a server the numbers of the system come from there.
    if error == "posix" && matches!(place, "smb" | "sftp" | "webdav" | "server") {
        match code {
            1 | 13 if matches!(doing, "connect" | "list_shares" | "restore") => return reason_words("wrong_password"),
            1 | 13 => return reason_words("refused"),
            28 | 69 => return "there isn't enough space",
            _ => {}
        }
    }
    match (error, code) {
        ("url", -1001) => "there was no answer in time",
        ("url", -1003 | -1006) => "the address wasn't found",
        ("url", -1004) => "nothing answered at that address",
        ("url", -1005) => "the connection was lost",
        ("url", -1009) => "the iPhone has no network",
        ("url", -1022) => "iOS doesn't allow a connection without encryption there",
        ("url", -1206..=-1200) => "the secure connection couldn't be made",
        ("cocoa", 4 | 260) | ("posix", 2) => "it isn't there any more",
        ("cocoa", 257 | 513) | ("posix", 1 | 13) => "iOS doesn't allow it there",
        ("cocoa", 516) | ("posix", 17) => "something with that name is already there",
        ("cocoa", 640) | ("posix", 28 | 69) => "there isn't enough space on the iPhone",
        ("cocoa", 642) => "the volume can only be read",
        ("posix", 32 | 54 | 57) => "the connection was closed by the other side",
        ("posix", 60) => "there was no answer in time",
        ("posix", 61) => "nothing answered at that address",
        ("posix", 64 | 65 | 50 | 51) => "the other side can't be reached",
        _ => "",
    }
}

fn status_words(status: i64) -> &'static str {
    match status {
        0 => "the Companion engine didn't answer",
        400 => "the request couldn't be used",
        401 => "the access wasn't accepted",
        403 => "it was refused",
        404 => "it isn't there any more",
        408 | 504 => "there was no answer in time",
        409 => "something with that name is already there, or it was busy",
        412 => "it had changed in the meantime",
        413 => "it is too large",
        423 => "it is locked",
        507 => "there isn't enough space",
        500..=599 => "the other side reported an error of its own",
        _ => "",
    }
}

/// Why, in words, and the numbers behind it. The PC's own row, when there is one, knows more than the iPhone's.
fn why(r: &Value, pc: Option<&Value>) -> (String, String) {
    let whole = |r: &Value, k: &str| num(r, k).map(|n| n as i64);
    let status = whole(r, "status");
    let error = text(r, "error").unwrap_or("");
    let code = whole(r, "code").filter(|c| *c != 0);
    let from_reason = |r: &Value| text(r, "reason").map(reason_words).unwrap_or("");
    let words = [
        if matches!(error, "type_error" | "range_error" | "reference_error" | "syntax_error") { "the page of the PC's window has a mistake in its own code" } else { "" },
        from_reason(r),
        pc.map(from_reason).unwrap_or(""),
        if status == Some(507) && text(r, "place") == Some("pc") { reason_words("pc_full") } else { "" },
        code.map(|c| system_words(error, c, text(r, "place").unwrap_or(""), text(r, "doing").unwrap_or(""))).unwrap_or(""),
        status.map(status_words).unwrap_or(""),
    ]
    .into_iter()
    .find(|w| !w.is_empty())
    .unwrap_or("");
    let mut numbers = Vec::new();
    if !error.is_empty() { numbers.push(match code { Some(c) => format!("{error} {c}"), None => error.to_string() }); }
    if let Some(s) = status { numbers.push(if s == 0 { "no answer".into() } else { format!("HTTP {s}") }); }
    if let Some(w) = text(r, "reason") { numbers.push(w.to_string()); }
    for row in std::iter::once(r).chain(pc) {
        if let Some(os) = whole(row, "os") { numbers.push(format!("{} {os}", if is_phone(row) { "iOS" } else { "Windows" })); }
    }
    if let Some(w) = pc.and_then(|p| text(p, "reason")).filter(|w| Some(*w) != text(r, "reason")) { numbers.push(format!("PC: {w}")); }
    numbers.dedup();
    let words = if words.is_empty() { "the reason isn't known".to_string() } else { words.to_string() };
    (words, numbers.join(", "))
}

/// `Locations.swift line 120`.
fn code_place(r: &Value, file: &str, line: &str) -> Option<String> {
    let name = text(r, file)?;
    let line = num(r, line).map(|n| n as i64)?;
    let full = if name == "app_js" { "app.js".to_string() } else { format!("{name}{}", if is_phone(r) { ".swift" } else { ".rs" }) };
    Some(format!("`{full}` line {line}"))
}

fn places(r: &Value, pc: Option<&Value>) -> String {
    let error = code_place(r, "src_file", "src_line");
    let shown = code_place(r, "msg_file", "msg_line");
    let mut parts = Vec::new();
    match (error, shown) {
        (Some(e), Some(s)) if e != s => parts.push(format!("{e}, shown by {s}")),
        (Some(e), _) => parts.push(e),
        (None, Some(s)) => parts.push(format!("shown by {s}")),
        (None, None) => {}
    }
    if let Some(p) = pc.and_then(|p| code_place(p, "src_file", "src_line")) { parts.push(format!("on the PC {p}")); }
    if parts.is_empty() { "not recorded".into() } else { parts.join("; ") }
}

fn seconds(ms: f64) -> String {
    if ms >= 100.0 { format!("{:.1} s", ms / 1000.0) } else { format!("{} ms", ms.round() as i64) }
}

/// "opening a folder on the PC (48 items, 0.3 s)".
fn step_words(r: &Value) -> String {
    let mut t = small(&doing_words(text(r, "doing").unwrap_or("")));
    for more in [text(r, "place").map(place_words), text(r, "transport").filter(|w| *w != "local").map(way_words)].into_iter().flatten() {
        if !more.is_empty() { t.push(' '); t.push_str(more); }
    }
    let mut facts = Vec::new();
    if let Some(k) = text(r, "kind") { facts.push(k.replace('_', " ")); }
    if let Some(n) = num(r, "count") { facts.push(if n == 1.0 { "1 item".into() } else { format!("{n} items") }); }
    if let Some(ms) = num(r, "elapsed_ms").filter(|ms| *ms > 0.0) { facts.push(seconds(ms)); }
    if !facts.is_empty() { t.push_str(&format!(" ({})", facts.join(", "))); }
    t
}

fn is_step(r: &Value) -> bool {
    is_phone(r) && stage(r) == "step"
}

fn slow(r: &Value) -> bool {
    field(r, "slow").and_then(Value::as_bool) == Some(true)
}

// MARK: - The problems

struct Problem<'a> {
    row: &'a Value,
    pc: Option<&'a Value>,
    title: String,
    lines: Vec<(&'static str, String)>,
    key: String,
    count: usize,
    first: u64,
}

fn build(r: &Value) -> &str {
    r.get("build").and_then(Value::as_str).unwrap_or("")
}

/// The builds that run now, one of each side: those of the newest record.
fn current(all: &[&Value]) -> (String, String) {
    let newest = |phone: bool| all.iter().rev().find(|r| is_phone(r) == phone && !build(r).is_empty()).map(|r| build(r).to_string()).unwrap_or_default();
    (newest(true), newest(false))
}

/// A crash belongs to the version that crashed, not to the one that wrote it down.
fn crash_build(r: &Value) -> Option<u64> {
    (stage(r) == "crash").then(|| num(r, "app_build").map(|n| n as u64)).flatten()
}

/// `85` of `2.0.85.abc1234`.
fn number_of(build: &str) -> Option<u64> {
    build.split('.').nth(2).and_then(|n| n.parse().ok())
}

fn is_problem(r: &Value) -> bool {
    match stage(r) {
        "problem" | "panic" | "crash" | "stuck" => true,
        "step" => is_phone(r) && slow(r),
        "launch" => is_phone(r) && text(r, "state") == Some("front"),
        "transfer_timing" => text(r, "outcome") == Some("failed"),
        st => PC_FAILURES.contains(&st) && text(r, "reason") != Some("not_found"),
    }
}

/// The PC's own row about the same thing: the one of the same operation, or the one right before the message.
fn pc_side<'a>(r: &Value, all: &[&'a Value]) -> Option<&'a Value> {
    if !is_phone(r) && text(r, "kind") != Some("window") { return None; }
    let fits = |p: &&&Value| !is_phone(p) && PC_FAILURES.contains(&stage(p));
    let id = op_id_of(r);
    let t = utc(r);
    if let Some(id) = id {
        if let Some(p) = all.iter().rev().filter(fits).find(|p| op_id_of(p) == Some(id)) { return Some(p); }
    }
    if text(r, "place") != Some("pc") { return None; }
    let window = |x: &Value| text(x, "kind") == Some("window");
    all.iter().rev().filter(fits)
        .filter(|p| op_id_of(p).is_none() || id.is_none())
        // The window's own work, and the same answer when both know it.
        .filter(|p| window(p) == window(r) && (num(p, "status").is_none() || num(r, "status").is_none() || num(p, "status") == num(r, "status")))
        .find(|p| utc(p) <= t + NEAR_MS && utc(p) + NEAR_MS >= t)
        .copied()
}

fn before(r: &Value, all: &[&Value]) -> String {
    let t = utc(r);
    let mut steps: Vec<String> = all.iter().rev()
        .filter(|s| is_step(s) && utc(s) <= t && utc(s) + STEPS_MS >= t && !std::ptr::eq(**s, r))
        .take(STEPS).map(|s| step_words(s)).collect();
    steps.reverse();
    if steps.is_empty() { "not recorded".into() } else { steps.join(" → ") }
}

fn tell<'a>(r: &'a Value, all: &[&'a Value]) -> Problem<'a> {
    let pc = pc_side(r, all);
    let key_of = |fields: &[&str]| fields.iter().fold(format!("{}|{}", is_phone(r), stage(r)), |k, f| format!("{k}|{}", field(r, f).map(|v| v.to_string()).unwrap_or_default()));
    let doing = doing_words(text(r, "doing").unwrap_or(""));
    let mut whereat = String::new();
    for more in [text(r, "place").map(place_words), text(r, "transport").filter(|w| *w != "local").map(way_words)].into_iter().flatten() {
        if !more.is_empty() { whereat.push(' '); whereat.push_str(more); }
    }
    let mut lines: Vec<(&'static str, String)> = Vec::new();
    let mut key;
    let title = match stage(r) {
        "panic" => {
            key = key_of(&["src_file", "src_line", "source_line"]);
            lines.push(("Why", format!("a part of the Companion stopped by itself (panic){}. The rest of it went on", text(r, "thread").map(|t| format!(", thread {t}")).unwrap_or_default())));
            lines.push(("Place in the code", code_place(r, "src_file", "src_line").unwrap_or_else(|| num(r, "source_line").map(|n| format!("line {n}")).unwrap_or_else(|| "not recorded".into()))));
            "A part of the Companion on the PC stopped".to_string()
        }
        "crash" => {
            key = key_of(&["kind", "signal", "exception", "app_build", "frames"]);
            let kind = match text(r, "kind") { Some("freeze") => "froze", Some("processor") => "used the processor for too long", Some("disk") => "wrote too much to the disk", _ => "crashed" };
            let mut facts = Vec::new();
            if let Some(s) = num(r, "signal") { facts.push(format!("signal {s}{}", match s as i64 { 4 => " (SIGILL)", 5 => " (SIGTRAP)", 6 => " (SIGABRT)", 9 => " (SIGKILL)", 10 => " (SIGBUS)", 11 => " (SIGSEGV)", _ => "" })); }
            for (k, name) in [("exception", "exception"), ("exception_code", "code"), ("reason_code", "end code")] {
                if let Some(n) = num(r, k) { facts.push(format!("{name} {n}")); }
            }
            if let Some(ms) = num(r, "duration_ms").filter(|n| *n > 0.0) { facts.push(format!("for {}", seconds(ms))); }
            lines.push(("Why", format!("iOS says: {}", if facts.is_empty() { "no number".into() } else { facts.join(", ") })));
            if let Some(d) = num(r, "day").map(|d| d as u64).filter(|d| *d > 20_000_000) {
                lines.push(("Day", format!("{:04}-{:02}-{:02}, iOS doesn't say the time", d / 10_000, d / 100 % 100, d % 100)));
            }
            let frames: Vec<String> = field(r, "frames").and_then(Value::as_array).map(|a| a.iter().filter_map(Value::as_str).map(|f| format!("`{f}`")).collect()).unwrap_or_default();
            lines.push(("Place in the code", if frames.is_empty() { "not recorded".into() } else { format!("{} (program and offset, the last one first)", frames.join(" ← ")) }));
            format!("NewExplorer {kind}{}", num(r, "app_build").map(|b| format!(" (build {b})")).unwrap_or_default())
        }
        "stuck" => {
            key = key_of(&["doing"]);
            lines.push(("Why", "the part of the app that draws the screen was busy with something else".into()));
            lines.push(("Before", before(r, all)));
            format!("The screen didn't answer for {}", seconds(num(r, "elapsed_ms").unwrap_or(0.0)))
        }
        "step" => {
            key = key_of(&["doing", "place", "transport"]);
            let total = num(r, "elapsed_ms").unwrap_or(0.0);
            // The parts of the time that were measured, the longest first.
            let mut parts: Vec<(f64, &str)> = [("icloud_ms", "the iCloud state of each file"), ("wait_ms", "waiting for the answer"), ("sort_ms", "sorting"),
                ("list_ms", "reading the list"), ("facts_ms", "reading size and date of each file"), ("load_ms", "loading the file")].iter()
                .filter_map(|(k, name)| num(r, k).filter(|ms| *ms >= 1.0).map(|ms| (ms, *name))).collect();
            parts.sort_by(|a, b| b.0.total_cmp(&a.0));
            let said: Vec<String> = parts.iter().take(3).map(|(ms, name)| format!("{name} {}", seconds(*ms))).collect();
            lines.push(("Why", if said.is_empty() { "where the time went isn't recorded".into() } else { said.join(", ") }));
            lines.push(("Before", before(r, all)));
            lines.push(("Place in the code", places(r, None)));
            format!("Slow: {}{whereat} took {}{}", small(&doing), seconds(total), num(r, "count").map(|n| format!(" for {n} items")).unwrap_or_default())
        }
        "launch" => {
            key = key_of(&[]);
            lines.push(("Why", "a crash, or iOS stopped it. iOS gives the reason up to a day later".into()));
            let start = utc(r);
            let steps: Vec<&Value> = all.iter().copied().filter(|s| utc(s) < start).collect();
            let end = steps.iter().rev().find(|s| is_step(s)).copied();
            lines.push(("Before", end.map(|s| format!("{} → {}", before(s, &steps), step_words(s)).replace("not recorded → ", "")).unwrap_or_else(|| "not recorded".into())));
            "NewExplorer had ended while it was open on the screen".to_string()
        }
        "transfer_timing" => {
            key = key_of(&["kind", "transport", "error_code"]);
            lines.push(("Why", num(r, "error_code").map(|c| format!("error {c}")).unwrap_or_else(|| "the copy's own part below says more".into())));
            let way = match text(r, "kind") { Some("to_pc") => "from the iPhone to the PC", Some("to_iphone") => "from the PC to the iPhone", Some("on_pc") => "on the PC", _ => "on the iPhone" };
            format!("A copy {way}{} failed", text(r, "transport").map(way_words).filter(|w| !w.is_empty()).map(|w| format!(" {w}")).unwrap_or_default())
        }
        st if PC_FAILURES.contains(&st) => {
            key = key_of(&["reason", "status", "os", "src_file", "src_line"]);
            let (words, numbers) = why(r, None);
            lines.push(("Why", format!("{words}{}", if numbers.is_empty() { String::new() } else { format!(" ({numbers})") })));
            lines.push(("Before", before(r, all)));
            lines.push(("Place in the code", places(r, None)));
            "The PC refused or failed something, and no message about it is recorded".to_string()
        }
        _ => {
            key = key_of(&["doing", "place", "error", "code", "status", "reason", "src_file", "src_line"]);
            let (words, numbers) = why(r, pc);
            lines.push(("Why", format!("{words}{}", if numbers.is_empty() { String::new() } else { format!(" ({numbers})") })));
            if let Some(ms) = num(r, "elapsed_ms").filter(|ms| *ms >= 100.0) { lines.push(("After", seconds(ms))); }
            lines.push(("Before", before(r, all)));
            lines.push(("Place in the code", places(r, pc)));
            // The number of the operation joins it to the copies below.
            if let Some(id) = op_id_of(r) { lines.push(("Operation", id[..8.min(id.len())].to_string())); }
            let window = if text(r, "kind") == Some("window") && text(r, "place") != Some("window") { ", in the PC's window" } else { "" };
            format!("{doing}{whereat} didn't work{window}")
        }
    };
    if let Some(p) = pc { key = format!("{key}|{}", field(p, "reason").map(|v| v.to_string()).unwrap_or_default()); }
    Problem { row: r, pc, title, lines, key, count: 1, first: utc(r) }
}

/// The word of the question before a report was sent.
fn sent_words(word: &str) -> &'static str {
    match word {
        "error" => "an error came",
        "slow" => "something was slow",
        "stuck" => "something was stuck",
        "looks_wrong" => "something looked wrong",
        _ => "",
    }
}

fn route_words(word: &str) -> &str {
    match word { "usb" => "the cable", "companion_wifi" => "Wi-Fi to the PC", "smb" => "SMB", "sftp" => "SFTP", "away" => "Away", w => w }
}

fn icon_words(word: &str) -> String {
    match word {
        "usb" => "the cable's sign".into(),
        "wifi" | "companion_wifi" => "the Wi-Fi sign".into(),
        "away" => "the sign of Away".into(),
        "off" | "disconnected" => "the sign for no connection".into(),
        "none" | "" => "no sign".into(),
        w => format!("the sign {}", w.replace('_', " ")),
    }
}

/// What the screen showed at the tap. Since Build 86 every report has it. The report can have been sent much later.
fn panes(input: &Input) -> Option<String> {
    let s = &input.phone?.summary;
    let t = |k: &str| s.get(k).and_then(Value::as_str);
    let mut out = String::new();
    let mut ways = Vec::new();
    for (name, p) in [("Upper pane", "a"), ("Lower pane", "b")] {
        let Some(place) = t(&format!("pane_{p}_place")) else { continue };
        let way = t(&format!("pane_{p}_way")).unwrap_or("");
        let icon = t(&format!("pane_{p}_icon")).unwrap_or("");
        ways.push(way.to_string());
        let shown = [place_words(place), way_words(way)].into_iter().filter(|w| !w.is_empty()).collect::<Vec<_>>().join(", ");
        out.push_str(&format!("- **{name}:** {}, with {}.\n", if shown.is_empty() { place } else { &shown }, icon_words(icon)));
    }
    if out.is_empty() {
        return (s.get("screen_missing").and_then(Value::as_bool) == Some(true)).then(|| "What the screen showed at the tap isn't known. The rest of this report is from later.\n".into());
    }
    if let Some(at) = s.get("screen_utc_ms").and_then(Value::as_u64) {
        out.insert_str(0, &format!("The screen at the tap, {}:\n\n", date_time(at, input.offset_min)));
    }
    if s.get("same_pc").and_then(Value::as_bool) == Some(true) {
        out.push_str(if ways.len() == 2 && ways[0] != ways[1] { "- **Both panes show the same PC, on two different ways.**\n" } else { "- Both panes show the same PC, on the same way.\n" });
    }
    if let Some(routes) = s.get("screen_routes").and_then(Value::as_array) {
        let words = routes.iter().filter_map(Value::as_str).map(route_words).collect::<Vec<_>>().join(", ");
        out.push_str(&format!("- **Connected then:** {}.\n", if words.is_empty() { "nothing" } else { &words }));
    }
    if let Some(n) = s.get("running_copies").and_then(Value::as_i64) { out.push_str(&format!("- **Copies running:** {n}.\n")); }
    Some(out)
}

/// The report's first section. `all`: both sides' records, by time.
pub fn section(input: &Input, all: &[&Value]) -> String {
    let off = input.offset_min;
    let (phone_now, pc_now) = current(all);
    let mine = |r: &Value| match crash_build(r) {
        Some(b) => number_of(&phone_now).is_none_or(|now| now == b),
        None => build(r) == if is_phone(r) { phone_now.as_str() } else { pc_now.as_str() },
    };
    let mut told: Vec<Problem> = Vec::new();
    let now: Vec<&Value> = all.iter().copied().filter(|r| mine(r)).collect();
    // A copy that failed and has its message: the message says more.
    let with_message: std::collections::HashSet<&str> = now.iter().filter(|r| stage(r) == "problem").filter_map(|r| op_id_of(r)).collect();
    let mut answered: Vec<*const Value> = Vec::new();
    for r in now.iter().rev().copied().filter(|r| is_problem(r)) {
        if stage(r) == "transfer_timing" && op_id_of(r).is_some_and(|id| with_message.contains(id)) { continue; }
        if PC_FAILURES.contains(&stage(r)) && (answered.contains(&(r as *const Value)) || op_id_of(r).is_some_and(|id| with_message.contains(id))) { continue; }
        let p = tell(r, all);
        if let Some(pc) = p.pc { answered.push(pc as *const Value); }
        match told.iter_mut().find(|t| t.key == p.key) {
            Some(t) => { t.count += 1; t.first = p.first; }
            None => told.push(p),
        }
    }
    // A message can come a moment after the PC's row, so a row may have been told before its message was read.
    told.retain(|p| !(PC_FAILURES.contains(&stage(p.row)) && p.count == 1 && answered.contains(&(p.row as *const Value))));

    let mut out = String::from("\n## What went wrong\n\n");
    let summary = input.phone.map(|p| &p.summary);
    let sent = summary.and_then(|s| s.get("sent_for")).and_then(Value::as_str).unwrap_or("");
    if !sent_words(sent).is_empty() { out.push_str(&format!("Sent because {}.\n\n", sent_words(sent))); }
    if let Some(p) = panes(input) { out.push_str(&p); out.push('\n'); }
    let total: usize = told.iter().map(|p| p.count).sum();
    if told.is_empty() {
        out.push_str("Nothing is recorded that failed, was slow or got stuck in these versions.\n");
    } else {
        out.push_str(&format!("{total} problem{} of {} kind{}, the newest first{}.\n", if total == 1 { "" } else { "s" }, told.len(), if told.len() == 1 { "" } else { "s" },
            if told.len() > SHOWN { format!(", {SHOWN} kinds shown") } else { String::new() }));
    }
    for (i, p) in told.iter().take(SHOWN).enumerate() {
        out.push_str(&format!("\n### {}. {}\n\n- **When:** {}{}\n", i + 1, p.title, date_time(utc(p.row), off),
            if p.count > 1 { format!(", {} times since {}", p.count, date_time(p.first, off)) } else { String::new() }));
        for (name, words) in &p.lines { out.push_str(&format!("- **{name}:** {words}\n")); }
    }
    let older = older(all, off, &mine);
    if !older.is_empty() { out.push_str(&format!("\n**Older versions:** {older}\n")); }
    out
}

const CHANGES: [&str; 8] = ["delete", "rename", "batch_rename", "move", "new_folder", "new_file", "save", "save_copy"];
const CHANGES_SHOWN: usize = 20;

/// What was deleted, renamed, moved or made, the newest first. It helps when something is missing later. Never a name.
pub fn changes(input: &Input, all: &[&Value]) -> String {
    let found: Vec<&Value> = all.iter().rev().copied().filter(|r| stage(r) == "step" && text(r, "doing").is_some_and(|d| CHANGES.contains(&d))).collect();
    if found.is_empty() { return String::new(); }
    let mut out = format!("\n## Deleted, renamed and moved\n\n{} recorded{}.\n\n| When | What | Where |\n| --- | --- | --- |\n", found.len(),
        if found.len() > CHANGES_SHOWN { format!(", the newest {CHANGES_SHOWN} shown") } else { String::new() });
    for r in found.iter().take(CHANGES_SHOWN) {
        let count = num(r, "count").unwrap_or(1.0);
        let place = [text(r, "place").map(place_words), text(r, "transport").filter(|w| *w != "local").map(way_words)].into_iter().flatten().filter(|w| !w.is_empty()).collect::<Vec<_>>().join(" ");
        let place = if is_phone(r) { place } else { format!("{place}, in the PC's window") };
        out.push_str(&format!("| {} | {}{} | {} |\n", date_time(utc(r), input.offset_min), doing_words(text(r, "doing").unwrap_or("")),
            if count > 1.0 { format!(", {count} items") } else { String::new() }, place));
    }
    out
}

/// One line for each version before this one, the newest first: how many problems, and the last day.
fn older(all: &[&Value], off: i32, mine: &dyn Fn(&Value) -> bool) -> String {
    // Name, how many, the last day, how many of them crashes.
    let mut versions: Vec<(String, usize, String, usize)> = Vec::new();
    for r in all.iter().rev().copied().filter(|r| !mine(r)) {
        let crash = crash_build(r);
        let failed = is_problem(r) || matches!(stage(r), "transfer_error" | "crash");
        if !failed { continue; }
        let name = match crash { Some(b) => format!("iPhone build {b}"), None => format!("{} {}", if is_phone(r) { "iPhone" } else { "PC" }, if build(r).is_empty() { "without a version" } else { build(r) }) };
        let same = crash.is_some() as usize;
        let day = match num(r, "day").map(|d| d as u64).filter(|_| same == 1) {
            Some(d) => format!("{:04}-{:02}-{:02}", d / 10_000, d / 100 % 100, d % 100),
            None => date_time(utc(r), off).get(..10).unwrap_or("").to_string(),
        };
        match versions.iter_mut().find(|v| v.0 == name) {
            Some(v) => { v.1 += 1; v.3 += same; if day > v.2 { v.2 = day; } }
            None => versions.push((name, 1, day, same)),
        }
    }
    versions.iter().take(12).map(|(name, n, last, crashes)| {
        let what = if n == crashes { "crash" } else { "problem" };
        format!("{name}: {n} {what}{}, the last on {}", if *n == 1 { "" } else if what == "crash" { "es" } else { "s" }, last)
    }).collect::<Vec<_>>().join("; ")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::report::{compose, parse_phone_body, Asker, PcFacts, PhonePart};
    use serde_json::json;

    const ID: &str = "a1b2c3d4a1b2c3d4a1b2c3d4a1b2c3d4";
    const BASE: u64 = 1_798_600_000_000;

    fn phone_row(build: &str, ms: u64, stage: &str, op: &str, extra: Value) -> Value {
        let mut v = json!({ "schema": 72, "component": "iphone", "build": build, "utc_ms": BASE + ms, "uptime_ms": 9, "pid": 3, "seq": ms, "dropped": 0, "operation": op, "stage": stage });
        for (k, x) in extra.as_object().unwrap() { v[k] = x.clone(); }
        v
    }

    fn pc_row(build: &str, ms: u64, stage: &str, op: &str, data: Value) -> Value {
        json!({ "schema": 72, "component": "engine", "build": build, "utc_ms": BASE + ms, "uptime_ms": 5, "pid": 7, "seq": ms, "dropped": 0, "operation": op, "stage": stage, "data": data })
    }

    fn summary(extra: Value) -> Value {
        let mut v = json!({ "kind": "nx_report_summary", "schema": 80, "created_utc_ms": 1, "app_version": "2.0.85", "app_build": "85", "system": "iOS 27.2.1", "model": "iPhone18,2" });
        for (k, x) in extra.as_object().unwrap() { v[k] = x.clone(); }
        v
    }

    /// The rows go the way of a real report: the iPhone's through its cleaning, the PC's as they are.
    fn report(head: Value, phone: &[Value], pc_rows: &[Value]) -> (String, PhonePart) {
        let body = std::iter::once(summary(head)).chain(phone.iter().cloned()).map(|v| v.to_string()).collect::<Vec<_>>().join("\n");
        let part = parse_phone_body(body.as_bytes()).unwrap();
        let pc = PcFacts { version: "2.0.85".into(), ..PcFacts::default() };
        let (md, _) = compose(&Input { now_ms: BASE + 100_000, offset_min: 60, asker: Asker::Iphone, pc: &pc, pc_rows, phone: Some(&part), phone_missing: None, records_file: None });
        (md.split("## The last copy").next().unwrap().to_string(), part)
    }

    #[test]
    fn a_rename_to_a_taken_name_is_told_with_both_places() {
        let steps = [
            phone_row("2.0.85", 1000, "step", "", json!({ "doing": "open_folder", "place": "pc", "transport": "usb", "count": 48, "elapsed_ms": 310 })),
            phone_row("2.0.85", 2000, "step", "", json!({ "doing": "select", "count": 1 })),
        ];
        let problem = |ms, op| phone_row("2.0.85", ms, "problem", op, json!({ "doing": "rename", "place": "pc", "transport": "usb", "error": "webdav", "status": 409,
            "src_file": "WebDAVBackend", "src_line": 1810, "msg_file": "Browser", "msg_line": 1894, "elapsed_ms": 42 }));
        let refused = |ms, op| pc_row("2.0.85", ms, "filesystem_error", op, json!({ "status": 409, "reason": "conflict", "src_file": "fs_ops", "src_line": 742 }));
        let other = "b".repeat(32);
        let phone = [steps[0].clone(), steps[1].clone(), problem(3000, ID), problem(9000, &other)];
        let (md, _) = report(json!({ "sent_for": "error" }), &phone, &[refused(2990, ID), refused(8990, &other)]);
        assert!(md.contains("## What went wrong\n\nSent because an error came.\n\n2 problems of 1 kind, the newest first."), "{md}");
        assert!(md.contains("### 1. Renaming on the PC over the cable didn't work"), "{md}");
        assert!(md.contains(", 2 times since "), "{md}");
        assert!(md.contains("- **Why:** something with that name is already there (webdav, HTTP 409, PC: conflict)"), "{md}");
        assert!(md.contains("- **Before:** opening a folder on the PC over the cable (48 items, 0.3 s) → selecting (1 item)"), "{md}");
        assert!(md.contains("- **Place in the code:** `WebDAVBackend.swift` line 1810, shown by `Browser.swift` line 1894; on the PC `fs_ops.rs` line 742"), "{md}");
        assert!(!md.contains("no message about it is recorded"), "the PC's row belongs to the message: {md}");
        // It begins the report.
        assert!(md.find("## What went wrong").unwrap() < 200);
    }

    #[test]
    fn the_pcs_own_failures_and_an_older_app_are_told_too() {
        // Build 84 writes no `problem`: the PC's row stands for itself. What isn't there is no problem.
        let (md, _) = report(json!({}), &[phone_row("2.0.84", 10, "transfer_error", ID, json!({ "code": 1 }))], &[
            pc_row("2.0.85", 20, "filesystem_error", ID, json!({ "status": 409, "reason": "in_use", "os": 32, "src_file": "fs_ops", "src_line": 743 })),
            pc_row("2.0.85", 25, "filesystem_error", "", json!({ "status": 404, "reason": "not_found", "src_file": "fs_ops", "src_line": 99 })),
            pc_row("2.0.85", 30, "panic", "", json!({ "src_file": "server_copy", "src_line": 612, "thread": "nx_copy" })),
            pc_row("2.0.85", 40, "problem", "", json!({ "kind": "window", "doing": "rename", "place": "pc", "error": "answer", "status": 409, "src_file": "app_js", "src_line": 1460, "msg_file": "app_js", "msg_line": 1461 })),
        ]);
        assert!(md.contains("- **Why:** a program on the PC has it open (HTTP 409, in_use, Windows 32)"), "{md}");
        assert!(md.contains("A part of the Companion on the PC stopped") && md.contains("thread nx_copy") && md.contains("`server_copy.rs` line 612"), "{md}");
        assert!(md.contains("Renaming on the PC didn't work") && md.contains("`app.js` line 1460, shown by `app.js` line 1461"), "{md}");
        assert!(!md.contains("line 99"));
        assert!(!md.contains("reason isn't known"));
    }

    #[test]
    fn deletes_and_renames_stand_in_the_report() {
        let phone = [
            phone_row("2.0.85", 1000, "step", ID, json!({ "doing": "delete", "place": "pc", "transport": "usb", "count": 3, "elapsed_ms": 210 })),
            phone_row("2.0.85", 2000, "step", "", json!({ "doing": "open_folder", "place": "pc", "count": 40 })),
            phone_row("2.0.85", 3000, "step", "", json!({ "doing": "rename", "place": "iphone", "count": 1 })),
        ];
        let window = [pc_row("2.0.85", 4000, "step", "", json!({ "kind": "window", "doing": "delete", "place": "pc", "count": 1 }))];
        let body = std::iter::once(summary(json!({}))).chain(phone).map(|v| v.to_string()).collect::<Vec<_>>().join("\n");
        let part = parse_phone_body(body.as_bytes()).unwrap();
        let pc = PcFacts { version: "2.0.85".into(), ..PcFacts::default() };
        let (md, _) = compose(&Input { now_ms: BASE + 100_000, offset_min: 60, asker: Asker::Iphone, pc: &pc, pc_rows: &window, phone: Some(&part), phone_missing: None, records_file: None });
        let part = md.split("## Deleted, renamed and moved").nth(1).unwrap().split("\n## ").next().unwrap();
        assert!(part.starts_with("\n\n3 recorded.\n"), "{part}");
        let rows: Vec<&str> = part.lines().filter(|l| l.starts_with("| 20")).collect();
        assert_eq!(rows.len(), 3, "{part}");
        assert!(rows[0].ends_with("| Deleting | on the PC, in the PC's window |"), "{part}");
        assert!(rows[1].ends_with("| Renaming | on the iPhone |"), "{part}");
        assert!(rows[2].ends_with("| Deleting, 3 items | on the PC over the cable |"), "{part}");
    }

    #[test]
    fn slow_stuck_and_crashes_are_told() {
        let (md, _) = report(json!({ "sent_for": "slow" }), &[
            phone_row("2.0.85", 1000, "step", "", json!({ "doing": "open_folder", "place": "icloud", "count": 412, "elapsed_ms": 3020, "icloud_ms": 2610, "list_ms": 120, "slow": true, "src_file": "Browser", "src_line": 900 })),
            phone_row("2.0.85", 4000, "stuck", "", json!({ "elapsed_ms": 2010 })),
            phone_row("2.0.85", 5000, "launch", "", json!({ "state": "front" })),
            phone_row("2.0.85", 6000, "crash", "", json!({ "kind": "crash", "signal": 5, "exception": 6, "exception_code": 1, "app_build": 85, "day": 20261224, "frames": ["Newexplorer+123456", "libswiftCore.dylib+77", "bad name/x+1"] })),
            phone_row("2.0.85", 6001, "crash", "", json!({ "kind": "crash", "signal": 5, "exception": 6, "app_build": 85, "day": 20261224, "frames": ["Newexplorer+123456", "libswiftCore.dylib+77"] })),
        ], &[]);
        assert!(md.contains("Slow: opening a folder in iCloud Drive took 3.0 s for 412 items"), "{md}");
        assert!(md.contains("- **Why:** the iCloud state of each file 2.6 s, reading the list 0.1 s"), "{md}");
        assert!(md.contains("The screen didn't answer for 2.0 s"), "{md}");
        assert!(md.contains("NewExplorer had ended while it was open on the screen"), "{md}");
        assert!(md.contains("NewExplorer crashed (build 85)") && md.contains("signal 5 (SIGTRAP), exception 6") && md.contains("2026-12-24, iOS doesn't say the time"), "{md}");
        assert!(md.contains("`Newexplorer+123456` ← `libswiftCore.dylib+77` (program and offset"), "{md}");
        assert!(!md.contains("bad name"), "a list with one bad place is left out: {md}");
    }

    #[test]
    fn older_versions_are_one_line_and_the_same_crash_is_counted() {
        let mut phone: Vec<Value> = (0..10).map(|i| phone_row("2.0.85", 100 + i, "crash", "", json!({ "kind": "crash", "signal": 5, "app_build": 80, "day": 20261224, "frames": ["Newexplorer+36"] }))).collect();
        phone.insert(0, phone_row("2.0.84", 1, "transfer_error", "", json!({ "code": 1 })));
        phone.push(phone_row("2.0.85", 500, "step", "", json!({ "doing": "front" })));
        let (md, _) = report(json!({}), &phone, &[pc_row("2.0.83", 2, "panic", "", json!({ "source_line": 4 })), pc_row("2.0.85", 3, "phone_send", "", json!({}))]);
        assert!(md.contains("Nothing is recorded that failed, was slow or got stuck in these versions."), "{md}");
        assert!(md.contains("**Older versions:** iPhone build 80: 10 crashes, the last on 2026-12-24; PC 2.0.83: 1 problem, the last on "), "{md}");
        assert!(md.contains("iPhone 2.0.84: 1 problem, the last on "), "{md}");
    }

    #[test]
    fn looks_wrong_says_what_both_panes_showed() {
        let (md, part) = report(json!({ "sent_for": "looks_wrong", "pane_a_place": "pc", "pane_a_way": "usb", "pane_a_icon": "usb", "pane_b_place": "pc", "pane_b_way": "wifi",
            "pane_b_icon": "wifi", "same_pc": true, "running_copies": 0, "pane_a_name": "Holiday" }), &[], &[]);
        assert!(md.contains("Sent because something looked wrong."), "{md}");
        assert!(md.contains("- **Upper pane:** on the PC, over the cable, with the cable's sign."), "{md}");
        assert!(md.contains("- **Lower pane:** on the PC, over Wi-Fi, with the Wi-Fi sign."), "{md}");
        assert!(md.contains("**Both panes show the same PC, on two different ways.**") && md.contains("- **Copies running:** 0."), "{md}");
        assert!(!part.summary.contains_key("pane_a_name"));
        assert!(!md.contains("at the tap"), "an app that doesn't say when: {md}");
    }

    /// The report went an hour after the tap: it says when the screen was like that, and doesn't take a later one for it.
    #[test]
    fn b85_looks_wrong_says_when_the_screen_was_like_that() {
        let (md, part) = report(json!({ "sent_for": "looks_wrong", "screen_utc_ms": BASE, "screen_routes": ["usb", "companion_wifi"], "routes": [],
            "pane_a_place": "pc", "pane_a_way": "usb", "pane_a_icon": "usb", "running_copies": 2 }), &[], &[]);
        assert!(md.contains(&format!("The screen at the tap, {}:\n\n- **Upper pane:**", date_time(BASE, 60))), "{md}");
        assert!(md.contains("- **Connected then:** the cable, Wi-Fi to the PC.\n- **Copies running:** 2."), "{md}");
        assert_eq!(part.summary["screen_utc_ms"], json!(BASE));
        let (md, part) = report(json!({ "sent_for": "looks_wrong", "screen_missing": true, "screen_routes": ["192.168.1.20"], "screen_utc_ms": "Holiday" }), &[], &[]);
        assert!(md.contains("What the screen showed at the tap isn't known."), "{md}");
        assert!(!part.summary.contains_key("screen_routes") && !part.summary.contains_key("screen_utc_ms"));
    }

    /// Every report of Build 86 has the screen, without a question before it.
    #[test]
    fn b86_the_screen_stands_in_every_report_also_from_outside() {
        let (md, _) = report(json!({ "screen_utc_ms": BASE, "screen_routes": ["away"], "pane_a_place": "pc", "pane_a_way": "away", "pane_a_icon": "away", "running_copies": 1 }), &[], &[]);
        assert!(!md.contains("Sent because"), "{md}");
        assert!(md.contains(&format!("The screen at the tap, {}:\n\n- **Upper pane:** on the PC, from outside, with the sign of Away.", date_time(BASE, 60))), "{md}");
        assert!(md.contains("- **Connected then:** Away.\n- **Copies running:** 1."), "{md}");
    }

    /// The 20 errors on purpose, with the rows that both apps write for them (`Tests/errors85.json`). The app's tests make the same
    /// rows with real errors, and the next test here does it for the PC's. For each one the report names what was done, why it failed
    /// and where, without anybody looking into the code first.
    fn on_purpose() -> Vec<Value> {
        serde_json::from_str(include_str!("../../Tests/errors85.json")).unwrap()
    }

    fn rows_of(error: &Value, side: &str, from: u64) -> Vec<Value> {
        error[side].as_array().unwrap().iter().map(|r| {
            let mut fields = r.clone();
            let map = fields.as_object_mut().unwrap();
            let (stage, op, ms) = (map.remove("stage").unwrap(), map.remove("operation").unwrap(), map.remove("ms").unwrap());
            let (stage, op, ms) = (stage.as_str().unwrap(), op.as_str().unwrap(), from + ms.as_u64().unwrap());
            if side == "phone" { phone_row("2.0.85", ms, stage, op, fields) } else { pc_row("2.0.85", ms, stage, op, fields["data"].clone()) }
        }).collect()
    }

    #[test]
    fn each_of_the_twenty_errors_on_purpose_is_named_with_its_place() {
        let all = on_purpose();
        assert_eq!(all.iter().map(|e| e["n"].as_u64().unwrap()).collect::<Vec<_>>(), (1..=20).collect::<Vec<_>>());
        for e in &all {
            let (md, _) = report(e["summary"].clone(), &rows_of(e, "phone", 0), &rows_of(e, "pc", 0));
            for words in e["say"].as_array().unwrap() {
                assert!(md.contains(words.as_str().unwrap()), "{} {}: {words} is missing in\n{md}", e["n"], e["name"]);
            }
            for words in e["never"].as_array().unwrap() { assert!(!md.contains(words.as_str().unwrap()), "{}: {words} in\n{md}", e["n"]); }
            if e["place"] == true {
                let place = md.split("- **Place in the code:** ").nth(1).and_then(|t| t.lines().next()).unwrap_or("");
                assert!(place.contains('`') && !place.contains("not recorded"), "{}: no place in\n{md}", e["n"]);
            }
        }
        // All of them in one report: each stays a problem of its own, except the password, which was none, and what only a person sees.
        let phone: Vec<Value> = all.iter().enumerate().flat_map(|(i, e)| rows_of(e, "phone", i as u64 * 1_000_000)).collect();
        let pc: Vec<Value> = all.iter().enumerate().flat_map(|(i, e)| rows_of(e, "pc", i as u64 * 1_000_000)).collect();
        let (md, _) = report(json!({}), &phone, &pc);
        assert!(md.contains("18 problems of 18 kinds"), "{md}");
    }

    /// The PC's rows of the list are the ones that its own code writes. Only numbers of lines and, on another system, of errors differ.
    #[test]
    fn the_pcs_rows_of_the_errors_on_purpose_are_real() {
        let all = on_purpose();
        let row = |n: usize| all[n - 1]["pc"][0]["data"].clone();
        let root = std::env::temp_dir().join(format!("nx85-purpose-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let root = root.canonicalize().unwrap();
        for name in ["a.txt", "b.txt"] { std::fs::write(root.join(name), b"x").unwrap(); }
        let same = |n: usize, error: crate::fs_ops::FsError| {
            assert_eq!(row(n)["reason"], json!(error.reason()), "{n}");
            let file = crate::nxlog::source_name(error.place().file());
            assert_eq!(row(n)["src_file"], json!(file), "{n}");
            assert!(error.place().line() > 0);
        };
        same(1, crate::fs_ops::move_item(&root, "/a.txt", "/b.txt", false).unwrap_err());
        same(3, crate::fs_ops::list_directory(&root, "/gone").unwrap_err());
        std::fs::remove_dir_all(&root).unwrap();
        // What the window's page sends is only taken from fixed lists.
        let mut sent = row(15);
        sent["name"] = json!("Holiday.jpg");
        assert_eq!(crate::nxlog::window_fields(&sent), row(15));
        let panic: Value = serde_json::from_slice(&crate::nxlog::panic_row("src/thumbs.rs", 118, Some("thumbnails"))).unwrap();
        assert_eq!(panic["data"], row(16));
    }

    /// The words of a Swift enum: `case openFolder = "open_folder", refresh`.
    fn swift_words(source: &str, head: &str) -> Vec<String> {
        let body = source.split(head).nth(1).unwrap_or_else(|| panic!("{head}")).split("\n}").next().unwrap();
        body.split('}').next().unwrap().lines().chain(std::iter::once("")).filter_map(|l| l.split("case ").nth(1))
            .flat_map(|l| l.split(',').map(|c| c.trim().to_string()).collect::<Vec<_>>())
            .map(|c| match c.split_once(" = ") { Some((_, w)) => w.trim_matches('"').to_string(), None => c })
            .collect()
    }

    /// Every word that the app or the window can write has a sentence here.
    #[test]
    fn the_words_of_both_apps_are_known() {
        let app = include_str!("../../App/Problem.swift");
        let doing = swift_words(app, "enum NXDoing: String, CaseIterable {");
        assert!(doing.len() > 45, "{doing:?}");
        for w in &doing { assert_ne!(doing_words(w), capital(&w.replace('_', " ")), "{w} has no sentence"); }
        let why = swift_words(app, "enum NXWhy: String, CaseIterable {");
        assert!(why.len() > 25, "{why:?}");
        for w in &why { assert!(!reason_words(w).is_empty(), "{w} has no sentence"); }
        for w in swift_words(app, "enum Kind: String, CaseIterable, Sendable {") { assert!(!place_words(&w).is_empty(), "{w}"); }
        for w in swift_words(app, "enum Way: String, CaseIterable, Sendable {") { assert!(!way_words(&w).is_empty(), "{w}"); }
        let window = include_str!("nxlog.rs").split("const WINDOW_DOING: &[&str] = &[").nth(1).unwrap().split("];").next().unwrap();
        for w in window.split('"').skip(1).step_by(2) { assert_ne!(doing_words(w), capital(&w.replace('_', " ")), "{w} has no sentence"); }
        for w in ["conflict", "not_found", "refused_by_system", "in_use", "revision_changed", "destination_changed", "bad_request", "body_ended", "timed_out",
            "disk", "io", "outside_root", "link", "name", "access_withdrawn", "level", "rule_changed", "old_open", "old_write_protected", "root_itself", "source_changed", "disk_full",
            "root_changed", "checksum_mismatch", "shutting_down"] { assert!(!reason_words(w).is_empty(), "{w}"); }
    }

    #[test]
    fn unknown_words_and_numbers_stay_readable() {
        assert_eq!(doing_words("some_new_thing"), "Some new thing");
        assert_eq!(doing_words(""), "Something");
        let (md, _) = report(json!({}), &[phone_row("2.0.85", 1, "problem", "", json!({ "doing": "some_new_thing", "place": "moon", "error": "other", "code": 77, "src_file": "A", "src_line": 1, "msg_file": "A", "msg_line": 1 }))], &[]);
        assert!(md.contains("### 1. Some new thing didn't work") && md.contains("the reason isn't known (other 77)") && md.contains("`A.swift` line 1\n"), "{md}");
    }
}
