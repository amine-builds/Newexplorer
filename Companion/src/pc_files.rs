//! This PC in the Companion window: drives, folders and files on this computer, and the file actions
//! (list, search, new folder, rename, Recycle Bin, info, checksums, thumbnails, copy, move, ZIP,
//! extract). The window only asks; every change happens here, in the engine, and a job's sound plays
//! once the engine reports that it finished.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{self, BufReader, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::config::strip_verbatim_prefix;
use crate::crypto::{Crc32, Sha256};
use crate::jobs::{Choice, Conflict, Job, SharedJobs};
use crate::protocol::{stream_request_body, HttpRequestHead};
use crate::window_delete::Bin;

#[derive(Debug)]
pub struct Reply {
    pub code: u16,
    pub content_type: &'static str,
    pub body: Vec<u8>,
}

impl Reply {
    pub(crate) fn json(v: Value) -> Self {
        Reply { code: 200, content_type: "application/json; charset=utf-8", body: v.to_string().into_bytes() }
    }
    pub(crate) fn err(code: u16, msg: impl Into<String>) -> Self {
        Reply { code, content_type: "text/plain; charset=utf-8", body: msg.into().into_bytes() }
    }
    pub fn reason(&self) -> &'static str {
        match self.code {
            200 => "OK",
            206 => "Partial Content",
            400 => "Bad Request",
            401 => "Unauthorized",
            403 => "Forbidden",
            404 => "Not Found",
            409 => "Conflict",
            415 => "Unsupported Media Type",
            416 => "Range Not Satisfiable",
            _ => "Internal Server Error",
        }
    }
}

/// The project's page, opened from Settings > About (build 60). The page can only open this one address.
pub const REPO_URL: &str = "https://github.com/amine-builds/Newexplorer";

pub fn open_repo_page() -> Reply { open_page(REPO_URL) }

/// Build 86: also for the router's own page and Dynu. The caller makes the address, never the page in the window.
pub fn open_page(url: &str) -> Reply {
    #[cfg(windows)]
    {
        if !win::open(Path::new(url)) {
            return Reply::err(500, "Windows couldn't open your web browser.");
        }
    }
    Reply::json(json!({ "ok": true, "url": url }))
}

/// Build 85: with the line that met the error, and Windows' number.
#[track_caller]
pub(crate) fn io_reply(e: io::Error, what: &str) -> Reply {
    let msg = match e.kind() {
        io::ErrorKind::NotFound => format!("{what}: it isn't there any more."),
        io::ErrorKind::PermissionDenied => format!("{what}: Windows doesn't allow it here."),
        io::ErrorKind::AlreadyExists => format!("{what}: something with that name is already here."),
        _ => format!("{what}: {e}"),
    };
    let code = match e.kind() {
        io::ErrorKind::NotFound => 404,
        io::ErrorKind::PermissionDenied => 403,
        io::ErrorKind::AlreadyExists => 409,
        _ => 500,
    };
    let reason = match code { 404 => "not_found", 403 => "refused_by_system", 409 => "conflict", _ => "io" };
    crate::nxlog::failed_at("filesystem_error", "", std::panic::Location::caller(),
        json!({ "status": code, "os": e.raw_os_error(), "reason": reason, "kind": "window" }));
    Reply::err(code, msg)
}

pub fn epoch(t: io::Result<SystemTime>) -> f64 {
    t.ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| (d.as_millis() as f64) / 1000.0)
        .unwrap_or(0.0)
}

pub(crate) fn shown(p: &Path) -> String {
    strip_verbatim_prefix(p)
}

/// A name that is safe to create in a Windows folder.
pub fn clean_name(name: &str) -> Option<String> {
    let n = name.trim().trim_end_matches(['.', ' ']).to_string();
    if n.is_empty() || n == "." || n == ".." || n.len() > 255 {
        return None;
    }
    if n.chars().any(|c| matches!(c, '/' | '\\' | ':' | '*' | '?' | '"' | '<' | '>' | '|') || (c as u32) < 32) {
        return None;
    }
    let stem = n.split('.').next().unwrap_or("").to_ascii_uppercase();
    let reserved = ["CON", "PRN", "AUX", "NUL", "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
        "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"];
    if reserved.contains(&stem.as_str()) {
        return None;
    }
    Some(n)
}

#[cfg(windows)]
fn is_hidden(meta: &fs::Metadata, _name: &str) -> bool {
    use std::os::windows::fs::MetadataExt;
    meta.file_attributes() & (0x2 | 0x4) != 0 // hidden or system
}
#[cfg(not(windows))]
fn is_hidden(_meta: &fs::Metadata, name: &str) -> bool {
    name.starts_with('.')
}

/// Where a link folder points (a symbolic link or a Windows junction), as a full path.
fn link_folder_target(path: &Path, meta: &fs::Metadata) -> Option<PathBuf> {
    if !meta.is_dir() || !fs::symlink_metadata(path).ok()?.file_type().is_symlink() {
        return None;
    }
    fs::canonicalize(path).ok()
}

/// The user's own Music, Pictures and Videos folders.
fn media_folders() -> Vec<PathBuf> {
    let Ok(home) = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")) else { return Vec::new() };
    ["Music", "Pictures", "Videos"]
        .iter()
        .filter_map(|f| fs::canonicalize(PathBuf::from(&home).join(f)).ok())
        .collect()
}

/// Whether an entry is hidden, judged by the entry itself and not by where a link points. Windows
/// keeps old link folders in Documents and the user folder, marked hidden and system, and refuses
/// to open them by those names on purpose; Explorer hides them. "My Music", "My Pictures" and
/// "My Videos" still show, and open the real folder they point to (build 56).
pub(crate) fn entry_hidden(path: &Path, meta: &fs::Metadata, name: &str) -> bool {
    let own_hidden = fs::symlink_metadata(path).map(|own| is_hidden(&own, name)).unwrap_or(false);
    if own_hidden {
        if let Some(target) = link_folder_target(path, meta) {
            if media_folders().contains(&target) && !is_hidden(meta, name) {
                return false;
            }
        }
        return true;
    }
    is_hidden(meta, name)
}

/// Our own half-copied files: never listed.
pub(crate) fn is_temp(name: &str) -> bool {
    name.starts_with(".NX-")
}

fn entry_json(path: &Path, meta: &fs::Metadata) -> Value {
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| shown(path));
    let dir = meta.is_dir();
    let mut v = json!({
        "name": name,
        "path": shown(path),
        "dir": dir,
        "size": if dir { 0 } else { meta.len() },
        "mtime": epoch(meta.modified()),
        "hidden": entry_hidden(path, meta, &name),
    });
    // A link folder opens the folder it points to: Windows won't open old ones by their own name.
    // Rename and delete still act on the link itself.
    if let Some(target) = link_folder_target(path, meta) {
        v["open"] = json!(shown(&target));
    }
    v
}

pub(crate) fn arg<'a>(head: &'a HttpRequestHead, k: &str) -> &'a str {
    head.query.get(k).map(|s| s.as_str()).unwrap_or("")
}

pub(crate) fn body_json(body: &[u8]) -> Option<Value> {
    serde_json::from_slice(body).ok()
}

pub(crate) fn str_list(v: &Value, k: &str) -> Vec<String> {
    v.get(k)
        .and_then(|a| a.as_array())
        .map(|a| a.iter().filter_map(|s| s.as_str().map(str::to_string)).collect())
        .unwrap_or_default()
}

// MARK: - Places and drives

#[cfg(windows)]
mod win {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::path::Path;
    use std::ptr;

    pub fn wide(s: &OsStr) -> Vec<u16> {
        s.encode_wide().chain(std::iter::once(0)).collect()
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GetLogicalDrives() -> u32;
        fn GetDriveTypeW(root: *const u16) -> u32;
        fn GetDiskFreeSpaceExW(root: *const u16, avail: *mut u64, total: *mut u64, free: *mut u64) -> i32;
        fn GetVolumeInformationW(root: *const u16, name: *mut u16, name_len: u32, serial: *mut u32, max_comp: *mut u32, flags: *mut u32, fs: *mut u16, fs_len: u32) -> i32;
        fn SetErrorMode(mode: u32) -> u32;
    }

    #[repr(C)]
    struct ShFileOpStructW {
        hwnd: isize,
        w_func: u32,
        p_from: *const u16,
        p_to: *const u16,
        f_flags: u16,
        f_any_operations_aborted: i32,
        h_name_mappings: *mut std::ffi::c_void,
        lpsz_progress_title: *const u16,
    }

    #[link(name = "shell32")]
    extern "system" {
        fn SHFileOperationW(op: *mut ShFileOpStructW) -> i32;
        fn ShellExecuteW(hwnd: isize, op: *const u16, file: *const u16, params: *const u16, dir: *const u16, show: i32) -> isize;
    }

    pub struct Drive {
        pub root: String,
        pub label: String,
        pub kind: &'static str,
        pub total: u64,
        pub free: u64,
    }

    pub fn drives() -> Vec<Drive> {
        let mut out = Vec::new();
        unsafe { SetErrorMode(0x0001 | 0x8000) }; // no "insert a disk" dialogs
        let mask = unsafe { GetLogicalDrives() };
        for i in 0..26u32 {
            if mask & (1 << i) == 0 {
                continue;
            }
            let root = format!("{}:\\", (b'A' + i as u8) as char);
            let w = wide(OsStr::new(&root));
            let kind = match unsafe { GetDriveTypeW(w.as_ptr()) } {
                2 => "removable",
                3 => "fixed",
                4 => "network",
                5 => "cdrom",
                6 => "ram",
                _ => continue,
            };
            let (mut avail, mut total, mut free) = (0u64, 0u64, 0u64);
            let ok = unsafe { GetDiskFreeSpaceExW(w.as_ptr(), &mut avail, &mut total, &mut free) } != 0;
            if !ok && kind == "cdrom" {
                continue; // empty disc drive
            }
            let mut name = [0u16; 261];
            let mut label = String::new();
            if unsafe { GetVolumeInformationW(w.as_ptr(), name.as_mut_ptr(), 261, ptr::null_mut(), ptr::null_mut(), ptr::null_mut(), ptr::null_mut(), 0) } != 0 {
                let len = name.iter().position(|&c| c == 0).unwrap_or(0);
                label = String::from_utf16_lossy(&name[..len]);
            }
            out.push(Drive { root, label, kind, total, free: if ok { free } else { 0 } });
        }
        out
    }

    /// Deletes a file or a folder for good. The error is Windows' number, or 0 when Windows stopped by itself.
    pub fn delete_for_good(path: &Path) -> Result<(), u32> {
        // The list of paths ends with a second zero.
        let mut from = wide(path.as_os_str());
        from.push(0);
        const FO_DELETE: u32 = 3;
        const FOF_SILENT: u16 = 0x0004;
        const FOF_NOCONFIRMATION: u16 = 0x0010;
        const FOF_NOERRORUI: u16 = 0x0400;
        let mut op = ShFileOpStructW {
            hwnd: 0,
            w_func: FO_DELETE,
            p_from: from.as_ptr(),
            p_to: ptr::null(),
            f_flags: FOF_SILENT | FOF_NOCONFIRMATION | FOF_NOERRORUI,
            f_any_operations_aborted: 0,
            h_name_mappings: ptr::null_mut(),
            lpsz_progress_title: ptr::null(),
        };
        let rc = unsafe { SHFileOperationW(&mut op) };
        if rc != 0 || op.f_any_operations_aborted != 0 {
            return Err(rc as u32);
        }
        Ok(())
    }

    pub fn open(path: &Path) -> bool {
        let verb = wide(OsStr::new("open"));
        let file = wide(path.as_os_str());
        let rc = unsafe { ShellExecuteW(0, verb.as_ptr(), file.as_ptr(), ptr::null(), ptr::null(), 1) };
        rc > 32
    }
}

#[cfg(windows)]
pub(crate) use win::{delete_for_good, wide};

fn places() -> Vec<Value> {
    let mut out = Vec::new();
    if let Ok(home) = std::env::var("USERPROFILE").or_else(|_| std::env::var("HOME")) {
        let hp = PathBuf::from(home);
        for (label, icon) in [("Desktop", "desktop"), ("Documents", "documents"), ("Downloads", "downloads"),
            ("Pictures", "pictures"), ("Music", "music"), ("Videos", "videos")] {
            let p = hp.join(label);
            if p.is_dir() {
                out.push(json!({ "name": label, "path": shown(&p), "icon": icon }));
            }
        }
        out.push(json!({ "name": "Home", "path": shown(&hp), "icon": "home" }));
    }
    out
}

/// Build 85: the root, the free space and the size of each drive, for `device.rs`. A drive that a network holds isn't
/// part of this PC.
#[cfg(windows)]
pub fn drive_space() -> Vec<(String, u64, u64)> {
    win::drives().into_iter().filter(|d| matches!(d.kind, "fixed" | "removable")).map(|d| (d.root, d.free, d.total)).collect()
}

/// For a test on a real PC: the letter and the name of each drive.
#[cfg(all(test, windows))]
pub fn drive_labels() -> Vec<(char, String)> {
    win::drives().into_iter().filter_map(|d| Some((d.root.chars().next()?, d.label))).collect()
}

fn roots_json() -> Value {
    #[cfg(windows)]
    let drives: Vec<Value> = win::drives()
        .into_iter()
        .map(|d| {
            let letter = &d.root[..2];
            let name = if d.label.is_empty() {
                match d.kind {
                    "removable" => format!("USB drive ({letter})"),
                    "network" => format!("Network drive ({letter})"),
                    "cdrom" => format!("DVD drive ({letter})"),
                    _ => format!("Local Disk ({letter})"),
                }
            } else {
                format!("{} ({letter})", d.label)
            };
            json!({ "name": name, "path": d.root, "kind": d.kind, "total": d.total, "free": d.free })
        })
        .collect();
    #[cfg(not(windows))]
    let drives = vec![json!({ "name": "Computer (/)", "path": "/", "kind": "fixed", "total": 0, "free": 0 })];
    json!({ "drives": drives, "places": places() })
}

/// Build 87: which of these folders are there now, for the pinned folders on Home. A drive that is asleep or a network
/// that is gone can hold an answer up, so each folder is looked at on its own, and one without an answer in time counts
/// as not there. While that look goes on, no second one starts for the same folder.
fn there_json(paths: &[PathBuf], within: Duration, is_there: fn(&Path) -> bool) -> Value {
    static LOOKING: std::sync::Mutex<Vec<PathBuf>> = std::sync::Mutex::new(Vec::new());
    let looking = || LOOKING.lock().unwrap_or_else(|e| e.into_inner());
    let (tell, told) = std::sync::mpsc::channel();
    let mut open = 0;
    for (i, path) in paths.iter().enumerate() {
        {
            let mut now = looking();
            if now.contains(path) {
                continue;
            }
            now.push(path.clone());
        }
        let (tell, mine) = (tell.clone(), path.clone());
        let started = thread::Builder::new().name("nx-there".into()).spawn(move || {
            let there = is_there(&mine);
            LOOKING.lock().unwrap_or_else(|e| e.into_inner()).retain(|p| *p != mine);
            let _ = tell.send((i, there));
        });
        if started.is_ok() {
            open += 1;
        } else {
            looking().retain(|p| p != path);
        }
    }
    let (mut there, end) = (vec![false; paths.len()], Instant::now() + within);
    while open > 0 {
        let Ok((i, yes)) = told.recv_timeout(end.saturating_duration_since(Instant::now())) else { break };
        there[i] = yes;
        open -= 1;
    }
    json!({ "there": there })
}

// MARK: - Listing and search

fn list_json(dir: &Path, hidden: bool) -> io::Result<Value> {
    let meta = fs::metadata(dir)?;
    if !meta.is_dir() {
        return Err(io::Error::new(io::ErrorKind::NotFound, "not a folder"));
    }
    let mut items = Vec::new();
    for entry in fs::read_dir(dir)? {
        let Ok(entry) = entry else { continue };
        let name = entry.file_name().to_string_lossy().into_owned();
        if is_temp(&name) {
            continue;
        }
        let path = entry.path();
        let Ok(meta) = fs::metadata(&path) else { continue };
        if !hidden && entry_hidden(&path, &meta, &name) {
            continue;
        }
        items.push(entry_json(&path, &meta));
    }
    let parent = dir.parent().map(shown);
    Ok(json!({ "path": shown(dir), "parent": parent, "items": items }))
}

// Build 61: with `ocr`, pictures whose names don't match are also read for text (see ocr.rs).
fn search_json(dir: &Path, q: &str, sub: bool, hidden: bool, mut ocr: Option<&mut crate::ocr::Pass>) -> Value {
    let needle = q.to_lowercase();
    let mut results = Vec::new();
    let mut queue = std::collections::VecDeque::from([dir.to_path_buf()]);
    let started = Instant::now();
    let mut truncated = false;
    while let Some(d) = queue.pop_front() {
        let Ok(rd) = fs::read_dir(&d) else { continue };
        for entry in rd.flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            if is_temp(&name) {
                continue;
            }
            let path = entry.path();
            let Ok(ft) = entry.file_type() else { continue };
            let Ok(meta) = fs::metadata(&path) else { continue };
            if !hidden && entry_hidden(&path, &meta, &name) {
                continue;
            }
            let by_name = name.to_lowercase().contains(&needle);
            let by_text = !by_name
                && ft.is_file()
                && crate::ocr::is_picture(&name)
                && ocr.as_mut().is_some_and(|pass| pass.matches(&path, &meta, &needle));
            if by_name || by_text {
                let mut v = entry_json(&path, &meta);
                v["note"] = json!(shown(&d));
                if by_text {
                    v["ocr"] = json!(true);
                }
                results.push(v);
                if results.len() >= 500 {
                    truncated = true;
                    break;
                }
            }
            if sub && ft.is_dir() && !ft.is_symlink() {
                queue.push_back(path);
            }
        }
        let limit = Duration::from_secs(if ocr.is_some() { 60 } else { 20 });
        if truncated || started.elapsed() > limit {
            truncated = truncated || !queue.is_empty();
            break;
        }
    }
    let mut out = json!({ "items": results, "truncated": truncated });
    if let Some(pass) = ocr {
        pass.finish();
        out["unread"] = json!(pass.unread);
        if let Some(why) = &pass.unavailable {
            out["ocr_error"] = json!(why);
        }
    }
    out
}

// MARK: - Info and checksums

struct Totals {
    size: u64,
    files: u64,
    folders: u64,
    complete: bool,
}

fn measure(path: &Path) -> Totals {
    let mut t = Totals { size: 0, files: 0, folders: 0, complete: true };
    let started = Instant::now();
    let mut stack = vec![path.to_path_buf()];
    while let Some(d) = stack.pop() {
        let Ok(rd) = fs::read_dir(&d) else { continue };
        for entry in rd.flatten() {
            let Ok(ft) = entry.file_type() else { continue };
            if ft.is_dir() {
                t.folders += 1;
                if !ft.is_symlink() {
                    stack.push(entry.path());
                }
            } else {
                t.files += 1;
                t.size += entry.metadata().map(|m| m.len()).unwrap_or(0);
            }
        }
        if started.elapsed() > Duration::from_secs(15) {
            t.complete = false;
            break;
        }
    }
    t
}

fn info_json(path: &Path) -> io::Result<Value> {
    let meta = fs::metadata(path)?;
    let mut v = entry_json(path, &meta);
    v["created"] = json!(epoch(meta.created()));
    v["accessed"] = json!(epoch(meta.accessed()));
    v["readonly"] = json!(meta.permissions().readonly());
    v["location"] = json!(path.parent().map(shown).unwrap_or_default());
    if meta.is_dir() {
        let t = measure(path);
        v["size"] = json!(t.size);
        v["files"] = json!(t.files);
        v["folders"] = json!(t.folders);
        v["complete"] = json!(t.complete);
    }
    Ok(v)
}

/// MD5 (RFC 1321), only to show next to SHA-256 in Info so a file can be checked against a published sum.
pub struct Md5 {
    state: [u32; 4],
    buf: [u8; 64],
    len: usize,
    total: u64,
}

impl Md5 {
    pub fn new() -> Self {
        Md5 { state: [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476], buf: [0; 64], len: 0, total: 0 }
    }
    fn block(&mut self, b: &[u8]) {
        const S: [u32; 64] = [7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
            4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21];
        let mut m = [0u32; 16];
        for (i, w) in m.iter_mut().enumerate() {
            *w = u32::from_le_bytes([b[i * 4], b[i * 4 + 1], b[i * 4 + 2], b[i * 4 + 3]]);
        }
        let [mut a, mut bb, mut c, mut d] = self.state;
        for i in 0..64 {
            let (f, g) = match i / 16 {
                0 => ((bb & c) | (!bb & d), i),
                1 => ((d & bb) | (!d & c), (5 * i + 1) % 16),
                2 => (bb ^ c ^ d, (3 * i + 5) % 16),
                _ => (c ^ (bb | !d), (7 * i) % 16),
            };
            let k = ((i as f64 + 1.0).sin().abs() * 4294967296.0) as u32;
            let tmp = d;
            d = c;
            c = bb;
            bb = bb.wrapping_add(a.wrapping_add(f).wrapping_add(k).wrapping_add(m[g]).rotate_left(S[i]));
            a = tmp;
        }
        self.state[0] = self.state[0].wrapping_add(a);
        self.state[1] = self.state[1].wrapping_add(bb);
        self.state[2] = self.state[2].wrapping_add(c);
        self.state[3] = self.state[3].wrapping_add(d);
    }
    pub fn update(&mut self, mut data: &[u8]) {
        self.total += data.len() as u64;
        if self.len > 0 {
            let take = (64 - self.len).min(data.len());
            self.buf[self.len..self.len + take].copy_from_slice(&data[..take]);
            self.len += take;
            data = &data[take..];
            if self.len == 64 {
                let b = self.buf;
                self.block(&b);
                self.len = 0;
            }
        }
        while data.len() >= 64 {
            self.block(&data[..64]);
            data = &data[64..];
        }
        self.buf[..data.len()].copy_from_slice(data);
        self.len = data.len();
    }
    pub fn finalize_hex(mut self) -> String {
        let bits = self.total.wrapping_mul(8);
        let mut pad = vec![0x80u8];
        while (self.len + pad.len()) % 64 != 56 {
            pad.push(0);
        }
        pad.extend_from_slice(&bits.to_le_bytes());
        let total = self.total;
        self.update(&pad);
        self.total = total;
        self.state.iter().flat_map(|w| w.to_le_bytes()).map(|b| format!("{b:02x}")).collect()
    }
}

fn hash_json(path: &Path) -> io::Result<Value> {
    let mut f = File::open(path)?;
    let mut sha = Sha256::new();
    let mut md5 = Md5::new();
    let mut buf = vec![0u8; 1 << 20];
    let mut size = 0u64;
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        sha.update(&buf[..n]);
        md5.update(&buf[..n]);
        size += n as u64;
    }
    Ok(json!({ "sha256": sha.finalize_hex(), "md5": md5.finalize_hex(), "size": size }))
}

// MARK: - Simple changes

pub fn unique_in(dir: &Path, name: &str, folder: bool) -> PathBuf {
    let first = dir.join(name);
    if fs::symlink_metadata(&first).is_err() {
        return first;
    }
    let (stem, ext) = match name.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() && !folder => (s.to_string(), format!(".{e}")),
        _ => (name.to_string(), String::new()),
    };
    for n in 2..10_000 {
        let p = dir.join(format!("{stem} ({n}){ext}"));
        if fs::symlink_metadata(&p).is_err() {
            return p;
        }
    }
    dir.join(format!("{stem} ({}){ext}", std::process::id()))
}

fn mkdir(dir: &Path, name: &str) -> Result<Value, Reply> {
    let Some(name) = clean_name(name) else {
        return Err(Reply::err(400, "That name can't be used for a folder on Windows."));
    };
    let target = dir.join(&name);
    fs::create_dir(&target).map_err(|e| io_reply(e, "Couldn't create the folder"))?;
    let meta = fs::metadata(&target).map_err(|e| io_reply(e, "Couldn't create the folder"))?;
    Ok(entry_json(&target, &meta))
}

fn rename(path: &Path, name: &str) -> Result<Value, Reply> {
    let Some(name) = clean_name(name) else {
        return Err(Reply::err(400, "That name can't be used on Windows."));
    };
    let Some(parent) = path.parent() else {
        return Err(Reply::err(400, "A drive can't be renamed here."));
    };
    let target = parent.join(&name);
    let same_item = target.to_string_lossy().to_lowercase() == path.to_string_lossy().to_lowercase();
    if !same_item && fs::symlink_metadata(&target).is_ok() {
        return Err(Reply::err(409, format!("There's already an item called “{name}” here.")));
    }
    fs::rename(path, &target).map_err(|e| io_reply(e, "Couldn't rename"))?;
    let meta = fs::metadata(&target).map_err(|e| io_reply(e, "Couldn't rename"))?;
    Ok(entry_json(&target, &meta))
}

/// Build 84: every thing gets an answer of its own (`window_delete.rs`).
fn delete(paths: &[String], permanent: bool, twins: Option<&Value>, bin: &dyn Bin) -> Result<Value, Reply> {
    for p in paths.iter().map(Path::new) {
        if p.parent().is_none() {
            return Err(Reply::err(400, "A whole drive can't be deleted."));
        }
        fs::symlink_metadata(p).map_err(|e| io_reply(e, "Couldn't delete"))?;
    }
    Ok(crate::window_delete::delete(paths, permanent, twins, bin, &crate::window_delete::DELETIONS))
}

fn open_item(path: &Path, reveal: bool) -> Result<Value, Reply> {
    fs::symlink_metadata(path).map_err(|e| io_reply(e, "Couldn't open"))?;
    #[cfg(windows)]
    {
        if reveal {
            use std::os::windows::process::CommandExt;
            let arg = format!("/select,\"{}\"", path.display());
            crate::launch::detached(std::process::Command::new("explorer.exe").raw_arg(arg))
                .map_err(|e| io_reply(e, "Couldn't open File Explorer"))?;
        } else if !win::open(path) {
            return Err(Reply::err(500, "Windows has no app to open this file."));
        }
    }
    #[cfg(not(windows))]
    {
        let _ = reveal;
    }
    Ok(json!({ "ok": true }))
}

/// Build 80 (NX080-08): "Export diagnostics" says what happened. Saving and showing the file in File Explorer are
/// two steps: once the file is saved the answer is a success, with `shown` false when File Explorer couldn't
/// select it. Only a file that wasn't saved is an error.
fn export_answer(saved: io::Result<(PathBuf, usize)>, show: impl FnOnce(&Path) -> bool) -> Reply {
    match saved {
        Ok((file, records)) => {
            let shown = show(&file);
            Reply::json(json!({ "ok": true, "records": records, "shown": shown, "path": file.display().to_string() }))
        }
        Err(e) => io_reply(e, "Cannot export diagnostics"),
    }
}

/// A file dropped into a pane from File Explorer, streamed into the folder under a free name.
pub fn receive_upload<R: Read>(head: &HttpRequestHead, reader: &mut BufReader<R>) -> Reply {
    let dir = PathBuf::from(arg(head, "dir"));
    let Some(name) = clean_name(arg(head, "name")) else {
        let _ = stream_request_body(reader, head, None, |_| Ok(()));
        return Reply::err(400, "That file name can't be used on Windows.");
    };
    if !dir.is_dir() {
        let _ = stream_request_body(reader, head, None, |_| Ok(()));
        return Reply::err(404, "That folder isn't there any more.");
    }
    let stage = match crate::crypto::generate_hex_id() { Ok(id) => dir.join(format!(".NX-drop-{id}")), Err(e) => return io_reply(e, "Could not stage upload") };
    let mut created = false;
    let result = (|| -> io::Result<PathBuf> {
        let mut f = File::create_new(&stage)?;
        created = true;
        stream_request_body(reader, head, None, |chunk| f.write_all(chunk))?;
        f.sync_all()?;
        drop(f);
        let target = unique_in(&dir, &name, false);
        publish_new(&stage, &target)?;
        Ok(target)
    })();
    match result {
        Ok(target) => match fs::metadata(&target) {
            Ok(meta) => Reply::json(entry_json(&target, &meta)),
            Err(e) => io_reply(e, "Couldn't save the file"),
        },
        Err(e) => {
            if created { let _ = fs::remove_file(&stage); }
            io_reply(e, "Couldn't save the file")
        }
    }
}

// MARK: - Copy and move

struct Plan {
    files: usize,
    bytes: u64,
}

fn plan(sources: &[PathBuf]) -> Plan {
    let mut p = Plan { files: 0, bytes: 0 };
    for s in sources {
        match fs::metadata(s) {
            Ok(m) if m.is_dir() => {
                let t = measure(s);
                p.files += t.files as usize;
                p.bytes += t.size;
            }
            Ok(m) => {
                p.files += 1;
                p.bytes += m.len();
            }
            Err(_) => {}
        }
    }
    p
}

struct Copier<'a> {
    job: &'a Job,
    moving: bool,
    sources: &'a [PathBuf],
    dest: &'a Path,
    /// Build 87: what this job has put there, and what it was given that lies there already. Of a folder everything in it. "Replace" for all
    /// never replaces one of these with another one of the same job.
    ours: HashSet<PathBuf>,
    /// Build 87: the files that were there when "Replace" was said for all, as they were.
    seen: HashMap<PathBuf, fs::Metadata>,
    done_files: usize,
    skipped: usize,
    buf: Vec<u8>,
}

/// A path as Windows compares it. Two names that Windows takes for two can become one here: then it is asked or kept beside once more than needed.
fn key(path: &Path) -> PathBuf {
    if cfg!(windows) { PathBuf::from(path.to_string_lossy().to_uppercase().to_lowercase()) } else { path.to_path_buf() }
}

/// What becomes of a file when its name is taken.
enum Clash {
    Skip,
    /// Beside it, with a number.
    Beside,
    /// In its place. It is the one that was asked about.
    Replace(fs::Metadata),
}

fn same_path(a: &Path, b: &Path) -> bool {
    let ca = fs::canonicalize(a).unwrap_or_else(|_| a.to_path_buf());
    let cb = fs::canonicalize(b).unwrap_or_else(|_| b.to_path_buf());
    ca.to_string_lossy().to_lowercase() == cb.to_string_lossy().to_lowercase()
}

fn inside(child: &Path, parent: &Path) -> bool {
    let c = fs::canonicalize(child).unwrap_or_else(|_| child.to_path_buf());
    let p = fs::canonicalize(parent).unwrap_or_else(|_| parent.to_path_buf());
    let c = c.to_string_lossy().to_lowercase();
    let p = p.to_string_lossy().to_lowercase();
    c == p || c.starts_with(&(p.trim_end_matches(['\\', '/']).to_string() + std::path::MAIN_SEPARATOR_STR))
}

// A normal rename replaces an item that appeared after the conflict prompt.
// Publish a new name in one non-clobbering filesystem operation.
#[cfg(windows)]
pub(crate) fn publish_new(from: &Path, to: &Path) -> io::Result<()> {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    extern "system" { fn MoveFileExW(src: *const u16, dst: *const u16, flags: u32) -> i32; }
    let wide = |p: &Path| p.as_os_str().encode_wide().chain([0]).collect::<Vec<u16>>();
    let (a, b) = (wide(from), wide(to));
    if a[..a.len()-1].contains(&0) || b[..b.len()-1].contains(&0) { return Err(io::ErrorKind::InvalidInput.into()); }
    // No REPLACE_EXISTING or COPY_ALLOWED. A cross-volume move uses the staged copier.
    if unsafe { MoveFileExW(a.as_ptr(), b.as_ptr(), 0) } == 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
}

#[cfg(unix)]
pub(crate) fn publish_new(from: &Path, to: &Path) -> io::Result<()> {
    use std::os::unix::ffi::OsStrExt;
    let a = std::ffi::CString::new(from.as_os_str().as_bytes())?;
    let b = std::ffi::CString::new(to.as_os_str().as_bytes())?;
    #[cfg(target_os = "linux")]
    let rc = unsafe {
        extern "C" { fn renameat2(a: i32, src: *const i8, b: i32, dst: *const i8, flags: u32) -> i32; }
        renameat2(-100, a.as_ptr().cast(), -100, b.as_ptr().cast(), 1)
    };
    #[cfg(target_os = "macos")]
    let rc = unsafe {
        extern "C" { fn renamex_np(src: *const i8, dst: *const i8, flags: u32) -> i32; }
        renamex_np(a.as_ptr(), b.as_ptr(), 4)
    };
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    let rc = { let _ = (a,b); fs::hard_link(from, to)?; fs::remove_file(from)?; 0 };
    if rc != 0 { Err(io::Error::last_os_error()) } else { Ok(()) }
}

pub(crate) fn unchanged(old: &fs::Metadata, new: &fs::Metadata) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if (old.dev(),old.ino()) != (new.dev(),new.ino()) { return false; }
    }
    old.is_file() && new.is_file() && old.len() == new.len()
        && old.created().ok() == new.created().ok() && old.modified().is_ok()
        && old.modified().ok() == new.modified().ok()
}

/// Build 79 (NX079-06): what a copy or move says when another program changed the copy before it was finished.
pub(crate) const COPY_TOUCHED: &str = "The copy was changed by another program before it was finished. The original was kept.";

/// Build 79 (NX079-06): the half-made copy at `stage` is exactly the first `len` bytes of `src`. Read only when
/// its time isn't as it was left: a virus scanner may touch that, and Windows may set it late.
/// Build 83 (third review): the yes is for the file that lies at `stage` afterwards, so it must be the one that was
/// read and untouched since its first byte. If something touched it meanwhile, it's compared again, three times at most.
pub(crate) fn begins_like(src: &Path, stage: &Path, len: u64) -> bool {
    let (mut x, mut y) = (vec![0u8; 1 << 20], vec![0u8; 1 << 20]);
    for _ in 0..3 {
        let (Ok(a), Ok(b)) = (File::open(src), File::open(stage)) else { return false };
        let Ok(seen) = crate::file_id::Finished::read(stage, &b) else { return false };
        if !b.metadata().is_ok_and(|m| m.len() == len) { return false; }
        let (mut a, mut b) = (a.take(len), b.take(len));
        let mut left = len;
        while left > 0 {
            let n = left.min(x.len() as u64) as usize;
            if a.read_exact(&mut x[..n]).is_err() || b.read_exact(&mut y[..n]).is_err() || x[..n] != y[..n] { return false; }
            left -= n as u64;
            #[cfg(test)]
            WHILE_COMPARING.with(|hook| if let Some(hook) = hook.borrow_mut().as_mut() { hook(stage, len - left) });
        }
        if seen.intact() { return true; }
    }
    false
}

/// Called by a test on its own thread after each piece `begins_like` has compared.
#[cfg(test)]
type WhileComparing = Box<dyn FnMut(&Path, u64)>;
#[cfg(test)]
thread_local! { static WHILE_COMPARING: std::cell::RefCell<Option<WhileComparing>> = const { std::cell::RefCell::new(None) }; }

impl<'a> Copier<'a> {
    fn new(job: &'a Job, moving: bool, sources: &'a [PathBuf], dest: &'a Path) -> Copier<'a> {
        let real = fs::canonicalize(dest).ok();
        let there = |s: &PathBuf| Some(key(&dest.join(fs::canonicalize(s).ok()?.strip_prefix(real.as_ref()?).ok()?)));
        Copier { job, moving, sources, dest, ours: sources.iter().filter_map(there).collect(), seen: HashMap::new(), done_files: 0, skipped: 0, buf: vec![0u8; 1 << 20] }
    }

    fn is_ours(&self, path: &Path) -> bool {
        key(path).ancestors().any(|p| self.ours.contains(p))
    }

    /// Writes down the files that the rest of this job would meet now.
    fn look(&mut self) {
        fn walk(job: &Job, src: &Path, target: &Path, seen: &mut HashMap<PathBuf, fs::Metadata>) {
            if job.cancelled() { return; }
            let (Ok(mine), Ok(there)) = (fs::symlink_metadata(src), fs::symlink_metadata(target)) else { return };
            if there.is_file() {
                seen.insert(key(target), there);
            } else if mine.is_dir() && there.is_dir() {
                for child in fs::read_dir(src).into_iter().flatten().flatten() { walk(job, &child.path(), &target.join(child.file_name()), seen); }
            }
        }
        self.seen.clear();
        for src in self.sources {
            if let Some(name) = src.file_name() { walk(self.job, src, &self.dest.join(name), &mut self.seen); }
        }
    }

    /// `existing` has the name of `target`. Asks what to do, when it isn't said yet.
    fn clash(&mut self, target: &Path, meta: &fs::Metadata, existing: fs::Metadata) -> Result<Clash, String> {
        let (is_dir, ours) = (meta.is_dir(), self.is_ours(target));
        if ours && self.job.for_all() == Some(Choice::Replace) { return Ok(Clash::Beside); }
        let c = Conflict {
            name: target.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
            dest_dir: shown(target.parent().unwrap_or(self.dest)),
            is_dir,
            dst_is_dir: existing.is_dir(),
            src_size: meta.len(),
            dst_size: existing.len(),
            src_mtime: epoch(meta.modified()),
            dst_mtime: epoch(existing.modified()),
            no_replace: Conflict::no_replace(is_dir, existing.is_dir(), existing.is_file()),
        };
        let known = self.seen.get(&key(target)).is_some_and(|old| unchanged(old, &existing));
        let (choice, for_all) = self.job.ask(c, known).map_err(|_| "Cancelled".to_string())?;
        if for_all && choice == Choice::Replace {
            self.look();
            // This one as the question has shown it.
            self.seen.insert(key(target), existing.clone());
            if ours { return Ok(Clash::Beside); }
        }
        match choice {
            Choice::Skip => Ok(Clash::Skip),
            Choice::KeepBoth => Ok(Clash::Beside),
            Choice::Replace if !is_dir && existing.is_file() => Ok(Clash::Replace(existing)),
            Choice::Replace => Err("A file and folder cannot replace one another.".into()),
        }
    }

    fn err(e: io::Error, what: &Path) -> String {
        crate::nxlog::event("copy_io_error","",json!({"kind":format!("{:?}",e.kind()),"os":e.raw_os_error()}));
        let name = what.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        match e.kind() {
            io::ErrorKind::PermissionDenied => format!("Windows didn't allow access to “{name}”."),
            io::ErrorKind::NotFound => format!("“{name}” isn't there any more."),
            _ if e.raw_os_error() == Some(112) || e.to_string().contains("space") => "There isn't enough space on the drive.".into(),
            _ => format!("“{name}”: {e}"),
        }
    }

    /// Copies or moves `src` into folder `dest_dir`.
    fn item(&mut self, src: &Path, dest_dir: &Path) -> Result<(), String> {
        let meta = fs::symlink_metadata(src).map_err(|e| Self::err(e, src))?;
        let name = src.file_name().map(|n| n.to_string_lossy().into_owned()).ok_or("A whole drive can't be copied.")?;
        let is_dir = meta.is_dir();
        if is_dir && inside(dest_dir, src) {
            return Err(format!("“{name}” can't go inside itself."));
        }
        if meta.file_type().is_symlink() || (!is_dir && !meta.is_file()) { return Err("Cannot safely copy a link or special file.".into()); }
        let mut approved = None;
        let mut target = dest_dir.join(&name);
        if let Ok(existing) = fs::symlink_metadata(&target) {
            if same_path(&target, src) {
                if self.moving {
                    self.done_files += 1;
                    return Ok(()); // already here
                }
                target = unique_in(dest_dir, &name, is_dir);
            } else if is_dir && existing.is_dir() {
                // Folders merge, like File Explorer; clashes inside are asked one by one.
                return self.dir_into(src, &target);
            } else {
                match self.clash(&target, &meta, existing)? {
                    Clash::Skip => {
                        self.skipped += 1;
                        if !is_dir {
                            self.job.add_bytes(meta.len());
                        }
                        return Ok(());
                    }
                    Clash::Beside => target = unique_in(dest_dir, &name, is_dir),
                    Clash::Replace(old) => approved = Some(old),
                }
            }
        }
        if self.moving {
            // Same drive: a rename is instant.
            if approved.is_none() && publish_new(src, &target).is_ok() {
                let t = if is_dir { measure(&target) } else { Totals { size: meta.len(), files: 1, folders: 0, complete: true } };
                self.done_files += t.files as usize;
                self.job.add_bytes(t.size);
                self.ours.insert(key(&target));
                return Ok(());
            }
        }
        if is_dir {
            match fs::create_dir(&target) {
                Ok(()) => { self.ours.insert(key(&target)); }
                // Another program has made it just now, so they merge.
                Err(_) if target.is_dir() => {}
                Err(e) => return Err(Self::err(e, &target)),
            }
            self.dir_into(src, &target)
        } else {
            self.file(src, &target, &meta, approved.as_ref())
        }
    }

    fn dir_into(&mut self, src: &Path, target: &Path) -> Result<(), String> {
        let entries: Vec<PathBuf> = fs::read_dir(src)
            .map_err(|e| Self::err(e, src))?
            .map(|e| e.map(|v| v.path()))
            .collect::<io::Result<_>>().map_err(|e| Self::err(e,src))?;
        for child in entries {
            self.job.checkpoint().map_err(|_| "Cancelled".to_string())?;
            self.item(&child, target)?;
        }
        if self.moving {
            let _ = fs::remove_dir(src); // only when it is empty: skipped clashes stay behind
        }
        Ok(())
    }

    fn file(&mut self, src: &Path, target: &Path, meta: &fs::Metadata, approved: Option<&fs::Metadata>) -> Result<(), String> {
        let dir = target.parent().unwrap_or(Path::new("."));
        let stage = dir.join(format!(".NX-{}.part", crate::crypto::generate_hex_id().map_err(|e| Self::err(e, target))?));
        let index = self.done_files + self.skipped + 1;
        self.job.set_item(&src.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(), index);
        let res = (|| -> Result<Option<PathBuf>, String> {
            let mut input = File::open(src).map_err(|e| Self::err(e, src))?;
            let mut out = File::create_new(&stage).map_err(|e| Self::err(e, target))?;
            let mut written = 0u64;
            loop {
                // Build 79 (NX079-06): while the job is paused the half-made copy lies in a folder other programs
                // can write to. If it isn't as it was left, it is thrown away and the original stays.
                let (mut left, mut touched) = (None, false);
                self.job.checkpoint_aside(&mut |aside| {
                    if aside {
                        let _ = out.sync_all();
                        left = crate::file_id::file_identity(&out);
                    } else if left != crate::file_id::file_identity(&out) {
                        touched = true;
                    }
                }).map_err(|_| "Cancelled".to_string())?;
                if touched && !begins_like(src, &stage, written) {
                    return Err(COPY_TOUCHED.into());
                }
                let n = input.read(&mut self.buf).map_err(|e| Self::err(e, src))?;
                if n == 0 {
                    break;
                }
                out.write_all(&self.buf[..n]).map_err(|e| Self::err(e, target))?;
                written += n as u64;
                crate::awake::bytes_moved();
                self.job.add_bytes(n as u64);
            }
            if written != meta.len() || !unchanged(meta, &input.metadata().map_err(|e| Self::err(e,src))?) {
                return Err("The source changed during the copy.".into());
            }
            if let Ok(m) = meta.modified() {
                let _ = out.set_modified(m);
            }
            let done = crate::file_id::Finished::close(&stage, out).map_err(|e| Self::err(e, target))?;
            // Build 87: the name can be taken by something else while the copy is made, and while the question about it waits. So it is
            // looked at again each time, and the copy waits beside it.
            let (mut target, mut approved, mut tries) = (target.to_path_buf(), approved.cloned(), 0);
            loop {
                self.job.checkpoint().map_err(|_| "Cancelled".to_string())?;
                // The same after the last byte: a changed copy is never kept, and a move never deletes the
                // original for it.
                if !done.intact() && !begins_like(src, &stage, written) {
                    return Err(COPY_TOUCHED.into());
                }
                let there = match fs::symlink_metadata(&target) {
                    Ok(there) => there,
                    Err(e) if e.kind() == io::ErrorKind::NotFound => match publish_new(&stage, &target) {
                        Ok(()) => break,
                        Err(e) if tries < 100 && fs::symlink_metadata(&target).is_ok() => { let _ = e; tries += 1; continue; }
                        Err(e) => return Err(Self::err(e, &target)),
                    },
                    Err(e) => return Err(Self::err(e, &target)),
                };
                if approved.as_ref().is_some_and(|old| unchanged(old, &there)) {
                    // A same-directory file rename replaces atomically or leaves the old file intact.
                    fs::rename(&stage, &target).map_err(|e| Self::err(e, &target))?;
                    break;
                }
                // The number of a copy beside it needs no question: it takes the next one.
                let clash = if target.file_name() != src.file_name() { Clash::Beside } else { self.clash(&target, meta, there)? };
                approved = None;
                match clash {
                    Clash::Skip => return Ok(None),
                    Clash::Beside => target = unique_in(dir, &src.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(), false),
                    Clash::Replace(old) => approved = Some(old),
                }
            }
            #[cfg(windows)]
            if meta.permissions().readonly() {
                let mut p = fs::metadata(&target).map(|m| m.permissions()).map_err(|e| Self::err(e, &target))?;
                p.set_readonly(true);
                let _ = fs::set_permissions(&target, p);
            }
            Ok(Some(target))
        })();
        if !matches!(res, Ok(Some(_))) {
            let _ = fs::remove_file(&stage);
        }
        let Some(target) = res? else {
            self.skipped += 1;
            return Ok(());
        };
        self.ours.insert(key(&target));
        if self.moving {
            if !unchanged(meta, &fs::symlink_metadata(src).map_err(|e| Self::err(e,src))?) {
                return Err("Source changed. The copy was saved and the source was kept.".into());
            }
            fs::remove_file(src).map_err(|e| Self::err(e, src))?;
        }
        self.done_files += 1;
        Ok(())
    }
}

fn verb(op: &str, n: usize, first: &str, dest: &Path) -> String {
    let what = if n == 1 { format!("“{first}”") } else { format!("{n} items") };
    let to = dest.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| shown(dest));
    format!("{} {what} to {to}", if op == "move" { "Moving" } else { "Copying" })
}

fn first_name(sources: &[PathBuf]) -> String {
    sources.first().and_then(|p| p.file_name()).map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()
}

fn start_transfer(jobs: &SharedJobs, op: &str, sources: Vec<PathBuf>, dest: PathBuf) -> Result<Value, Reply> {
    if sources.is_empty() {
        return Err(Reply::err(400, "Nothing was selected."));
    }
    if !dest.is_dir() {
        return Err(Reply::err(404, "That folder isn't there any more."));
    }
    let moving = op == "move";
    let job = jobs.start(if moving { "move" } else { "copy" }, &verb(op, sources.len(), &first_name(&sources), &dest));
    let id = job.id.clone();
    thread::spawn(move || {
        let p = plan(&sources);
        job.set_totals(p.files, p.bytes);
        let mut c = Copier::new(&job, moving, &sources, &dest);
        let mut result = Ok(());
        for s in &sources {
            if job.checkpoint().is_err() {
                result = Err("Cancelled".to_string());
                break;
            }
            if let Err(e) = c.item(s, &dest) {
                result = Err(e);
                break;
            }
        }
        match result {
            Ok(()) => job.finish_ok(json!({ "files": c.done_files, "skipped": c.skipped, "dest": shown(&dest) }).to_string()),
            Err(_) if job.cancelled() => job.finish_cancelled(),
            Err(e) => job.finish_err(&e),
        }
    });
    Ok(json!({ "id": id }))
}

// MARK: - ZIP

fn dos_time(t: io::Result<SystemTime>) -> (u16, u16) {
    let secs = t.ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_secs() as i64).unwrap_or(315_532_800);
    let days = secs.div_euclid(86_400);
    let rem = secs.rem_euclid(86_400);
    // civil from days (Howard Hinnant)
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let mut y = yoe + era * 400;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    if m <= 2 {
        y += 1;
    }
    let y = y.clamp(1980, 2107);
    let time = ((rem / 3600) << 11 | ((rem % 3600) / 60) << 5 | (rem % 60) / 2) as u16;
    let date = (((y - 1980) << 9) | (m << 5) | d) as u16;
    (time, date)
}

struct ZipEntry {
    name: Vec<u8>,
    crc: u32,
    csize: u64,
    usize_: u64,
    offset: u64,
    method: u16,
    time: u16,
    date: u16,
    dir: bool,
}

/// Writes a ZIP with Deflate, one entry at a time, without holding files in memory.
pub struct ZipWriter<W: Write> {
    out: W,
    written: u64,
    entries: Vec<ZipEntry>,
}

struct Counting<'a, W: Write> {
    inner: &'a mut W,
    n: u64,
}
impl<W: Write> Write for Counting<'_, W> {
    fn write(&mut self, b: &[u8]) -> io::Result<usize> {
        let k = self.inner.write(b)?;
        self.n += k as u64;
        Ok(k)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

impl<W: Write> ZipWriter<W> {
    pub fn new(out: W) -> Self {
        ZipWriter { out, written: 0, entries: Vec::new() }
    }

    fn put(&mut self, b: &[u8]) -> io::Result<()> {
        self.out.write_all(b)?;
        self.written += b.len() as u64;
        Ok(())
    }

    fn header(&mut self, name: &[u8], method: u16, time: u16, date: u16) -> io::Result<()> {
        let mut h = Vec::with_capacity(30 + name.len());
        h.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        h.extend_from_slice(&20u16.to_le_bytes());
        h.extend_from_slice(&0x0808u16.to_le_bytes()); // data descriptor + UTF-8 names
        h.extend_from_slice(&method.to_le_bytes());
        h.extend_from_slice(&time.to_le_bytes());
        h.extend_from_slice(&date.to_le_bytes());
        h.extend_from_slice(&[0u8; 12]);
        h.extend_from_slice(&(name.len() as u16).to_le_bytes());
        h.extend_from_slice(&0u16.to_le_bytes());
        h.extend_from_slice(name);
        self.put(&h)
    }

    pub fn add_dir(&mut self, name: &str, mtime: io::Result<SystemTime>) -> io::Result<()> {
        let name = format!("{}/", name.trim_end_matches('/')).into_bytes();
        let (time, date) = dos_time(mtime);
        let offset = self.written;
        self.header(&name, 0, time, date)?;
        self.descriptor(0, 0, 0)?;
        self.entries.push(ZipEntry { name, crc: 0, csize: 0, usize_: 0, offset, method: 0, time, date, dir: true });
        Ok(())
    }

    fn descriptor(&mut self, crc: u32, csize: u64, usize_: u64) -> io::Result<()> {
        let mut d = Vec::with_capacity(16);
        d.extend_from_slice(&0x0807_4b50u32.to_le_bytes());
        d.extend_from_slice(&crc.to_le_bytes());
        d.extend_from_slice(&(csize as u32).to_le_bytes());
        d.extend_from_slice(&(usize_ as u32).to_le_bytes());
        self.put(&d)
    }

    /// Adds one file, read from `src` until it ends. `step` sees each block read and can stop the ZIP.
    pub fn add_file<R: Read>(
        &mut self,
        name: &str,
        mtime: io::Result<SystemTime>,
        mut src: R,
        deflate: bool,
        mut step: impl FnMut(usize) -> io::Result<()>,
    ) -> io::Result<()> {
        let name = name.as_bytes().to_vec();
        let (time, date) = dos_time(mtime);
        let offset = self.written;
        let method = if deflate { 8 } else { 0 };
        self.header(&name, method, time, date)?;
        let mut crc = Crc32::new();
        let mut buf = vec![0u8; 256 * 1024];
        let mut usize_ = 0u64;
        let csize;
        {
            let mut counting = Counting { inner: &mut self.out, n: 0 };
            if deflate {
                let mut enc = flate2::write::DeflateEncoder::new(&mut counting, flate2::Compression::default());
                loop {
                    let n = src.read(&mut buf)?;
                    if n == 0 {
                        break;
                    }
                    crc.update(&buf[..n]);
                    enc.write_all(&buf[..n])?;
                    usize_ += n as u64;
                    step(n)?;
                }
                enc.finish()?;
            } else {
                loop {
                    let n = src.read(&mut buf)?;
                    if n == 0 {
                        break;
                    }
                    crc.update(&buf[..n]);
                    counting.write_all(&buf[..n])?;
                    usize_ += n as u64;
                    step(n)?;
                }
            }
            csize = counting.n;
        }
        self.written += csize;
        if usize_ > u32::MAX as u64 || csize > u32::MAX as u64 || self.written > u32::MAX as u64 {
            return Err(io::Error::other("ZIP files over 4 GB aren't supported yet."));
        }
        let crc = crc.finalize();
        self.descriptor(crc, csize, usize_)?;
        self.entries.push(ZipEntry { name, crc, csize, usize_, offset, method, time, date, dir: false });
        Ok(())
    }

    pub fn finish(mut self) -> io::Result<W> {
        let start = self.written;
        let entries = std::mem::take(&mut self.entries);
        for e in &entries {
            let mut c = Vec::with_capacity(46 + e.name.len());
            c.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
            c.extend_from_slice(&20u16.to_le_bytes());
            c.extend_from_slice(&20u16.to_le_bytes());
            c.extend_from_slice(&0x0808u16.to_le_bytes());
            c.extend_from_slice(&e.method.to_le_bytes());
            c.extend_from_slice(&e.time.to_le_bytes());
            c.extend_from_slice(&e.date.to_le_bytes());
            c.extend_from_slice(&e.crc.to_le_bytes());
            c.extend_from_slice(&(e.csize as u32).to_le_bytes());
            c.extend_from_slice(&(e.usize_ as u32).to_le_bytes());
            c.extend_from_slice(&(e.name.len() as u16).to_le_bytes());
            c.extend_from_slice(&[0u8; 8]);
            c.extend_from_slice(&(if e.dir { 0x10u32 } else { 0x20u32 }).to_le_bytes());
            c.extend_from_slice(&(e.offset as u32).to_le_bytes());
            c.extend_from_slice(&e.name);
            self.put(&c)?;
        }
        let size = self.written - start;
        if entries.len() > 0xFFFF || self.written > u32::MAX as u64 {
            return Err(io::Error::other("ZIP files over 4 GB or 65,535 items aren't supported yet."));
        }
        let mut e = Vec::with_capacity(22);
        e.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
        e.extend_from_slice(&[0u8; 4]);
        e.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        e.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        e.extend_from_slice(&(size as u32).to_le_bytes());
        e.extend_from_slice(&(start as u32).to_le_bytes());
        e.extend_from_slice(&0u16.to_le_bytes());
        self.put(&e)?;
        self.out.flush()?;
        Ok(self.out)
    }
}

/// Formats that are already compressed are stored as they are.
pub fn worth_deflating(name: &str) -> bool {
    let ext = name.rsplit('.').next().unwrap_or("").to_ascii_lowercase();
    !matches!(ext.as_str(), "zip" | "7z" | "rar" | "gz" | "jpg" | "jpeg" | "heic" | "png" | "gif" | "webp" | "mp4" | "mov" | "m4v" | "mp3" | "m4a" | "aac" | "mkv" | "avi" | "docx" | "xlsx" | "pptx")
}

pub(crate) fn stop_err() -> io::Error {
    io::Error::new(io::ErrorKind::Interrupted, "Cancelled")
}

fn zip_tree<W: Write>(zip: &mut ZipWriter<W>, job: &Job, path: &Path, prefix: &str, index: &mut usize) -> io::Result<()> {
    let meta = fs::metadata(path)?;
    let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| "Drive".into());
    let entry = if prefix.is_empty() { name.clone() } else { format!("{prefix}/{name}") };
    if meta.is_dir() {
        zip.add_dir(&entry, meta.modified())?;
        let mut children: Vec<PathBuf> = fs::read_dir(path)?.flatten().map(|e| e.path()).collect();
        children.sort();
        for c in children {
            if c.file_name().map(|n| is_temp(&n.to_string_lossy())).unwrap_or(false) {
                continue;
            }
            zip_tree(zip, job, &c, &entry, index)?;
        }
        Ok(())
    } else {
        *index += 1;
        job.set_item(&name, *index);
        let f = File::open(path)?;
        zip.add_file(&entry, meta.modified(), f, worth_deflating(&name), |n| {
            job.checkpoint().map_err(|_| stop_err())?;
            job.add_bytes(n as u64);
            Ok(())
        })
    }
}

fn start_zip(jobs: &SharedJobs, sources: Vec<PathBuf>, dest: PathBuf) -> Result<Value, Reply> {
    if sources.is_empty() {
        return Err(Reply::err(400, "Nothing was selected."));
    }
    let Some(dir) = dest.parent().filter(|d| d.is_dir()).map(Path::to_path_buf) else {
        return Err(Reply::err(404, "That folder isn't there any more."));
    };
    let fname = dest.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let Some(fname) = clean_name(&fname) else {
        return Err(Reply::err(400, "That ZIP name can't be used on Windows."));
    };
    let dest = unique_in(&dir, &fname, false);
    let label = format!("Compressing {} to {}", if sources.len() == 1 { format!("“{}”", first_name(&sources)) } else { format!("{} items", sources.len()) },
        dest.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
    let job = jobs.start("zip", &label);
    let id = job.id.clone();
    let shown_dest = shown(&dest);
    thread::spawn(move || {
        let p = plan(&sources);
        job.set_totals(p.files, p.bytes);
        let stage = dir.join(format!(".NX-{}.part", crate::crypto::generate_hex_id().unwrap_or_default()));
        let res = (|| -> io::Result<()> {
            let file = io::BufWriter::with_capacity(1 << 20, File::create(&stage)?);
            let mut zip = ZipWriter::new(file);
            let mut index = 0;
            for s in &sources {
                zip_tree(&mut zip, &job, s, "", &mut index)?;
            }
            let file = zip.finish()?;
            file.into_inner().map_err(|e| e.into_error())?.sync_all()?;
            publish_new(&stage, &dest)
        })();
        match res {
            Ok(()) => {
                let size = fs::metadata(&dest).map(|m| m.len()).unwrap_or(0);
                job.finish_ok(json!({ "path": shown(&dest), "size": size }).to_string());
            }
            Err(e) => {
                let _ = fs::remove_file(&stage);
                if job.cancelled() { job.finish_cancelled() } else { job.finish_err(&format!("Couldn't make the ZIP: {e}")) }
            }
        }
    });
    Ok(json!({ "id": id, "path": shown_dest }))
}

// MARK: - Extract

struct CdItem {
    crc: u32,
    name: String,
    method: u16,
    csize: u64,
    usize_: u64,
    offset: u64,
    flags: u16,
    time: u16,
    date: u16,
}

fn read_central_directory(f: &mut File) -> io::Result<Vec<CdItem>> {
    let len = f.seek(SeekFrom::End(0))?;
    let tail = len.min(66_000);
    f.seek(SeekFrom::Start(len - tail))?;
    let mut buf = vec![0u8; tail as usize];
    f.read_exact(&mut buf)?;
    let pos = (0..buf.len().saturating_sub(21))
        .rev()
        .find(|&i| buf[i..i + 4] == [0x50, 0x4b, 0x05, 0x06])
        .ok_or_else(|| io::Error::other("This isn't a ZIP file, or it's damaged."))?;
    let e = &buf[pos..];
    let count = u16::from_le_bytes([e[10], e[11]]) as usize;
    let size = u32::from_le_bytes([e[12], e[13], e[14], e[15]]) as u64;
    let start = u32::from_le_bytes([e[16], e[17], e[18], e[19]]) as u64;
    if start == 0xFFFF_FFFF || count == 0xFFFF {
        return Err(io::Error::other("ZIP files over 4 GB can't be extracted here yet."));
    }
    if start + size > len || size > 64 << 20 { return Err(io::Error::other("Invalid or oversized ZIP directory.")); }
    f.seek(SeekFrom::Start(start))?;
    let mut cd = vec![0u8; size as usize];
    f.read_exact(&mut cd)?;
    let mut items = Vec::new();
    let mut i = 0usize;
    while i + 46 <= cd.len() && items.len() < count {
        if cd[i..i + 4] != [0x50, 0x4b, 0x01, 0x02] {
            break;
        }
        let u16at = |k: usize| u16::from_le_bytes([cd[i + k], cd[i + k + 1]]);
        let u32at = |k: usize| u32::from_le_bytes([cd[i + k], cd[i + k + 1], cd[i + k + 2], cd[i + k + 3]]) as u64;
        let flags = u16at(8);
        let method = u16at(10);
        let time = u16at(12);
        let date = u16at(14);
        let csize = u32at(20);
        let usize_ = u32at(24);
        let nlen = u16at(28) as usize;
        let xlen = u16at(30) as usize;
        let clen = u16at(32) as usize;
        let offset = u32at(42);
        let raw = &cd[i + 46..(i + 46 + nlen).min(cd.len())];
        let name = if flags & 0x0800 != 0 { String::from_utf8_lossy(raw).into_owned() } else { raw.iter().map(|&b| cp437(b)).collect() };
        if i + 46 + nlen + xlen + clen > cd.len() { return Err(io::Error::other("Incomplete ZIP directory.")); }
        items.push(CdItem { crc: u32at(16) as u32, name, method, csize, usize_, offset, flags, time, date });
        i += 46 + nlen + xlen + clen;
    }
    if items.len() != count { return Err(io::Error::other("Incomplete ZIP directory.")); }
    Ok(items)
}

fn cp437(b: u8) -> char {
    if b < 0x80 {
        return b as char;
    }
    const HI: &str = "ÇüéâäàåçêëèïîìÄÅÉæÆôöòûùÿÖÜ¢£¥₧ƒáíóúñÑªº¿⌐¬½¼¡«»░▒▓│┤╡╢╖╕╣║╗╝╜╛┐└┴┬├─┼╞╟╚╔╩╦╠═╬╧╨╤╥╙╘╒╓╫╪┘┌█▄▌▐▀αßΓπΣσµτΦΘΩδ∞φε∩≡±≥≤⌠⌡÷≈°∙·√ⁿ²■\u{a0}";
    HI.chars().nth((b - 0x80) as usize).unwrap_or('_')
}

/// A path inside the ZIP made safe: no drive letters, no "..", no reserved names.
pub(crate) fn safe_parts(name: &str) -> Option<Vec<String>> {
    let mut out = Vec::new();
    for part in name.replace('\\', "/").split('/') {
        if part.is_empty() || part == "." {
            continue;
        }
        if part == ".." || part.contains(':') {
            return None;
        }
        out.push(clean_name(part).unwrap_or_else(|| part.chars().map(|c| if "<>:\"|?*".contains(c) || (c as u32) < 32 { '_' } else { c }).collect()));
    }
    (!out.is_empty()).then_some(out)
}

pub(crate) fn dos_to_system(time: u16, date: u16) -> Option<SystemTime> {
    let y = 1980 + (date >> 9) as i64;
    let m = ((date >> 5) & 0xF) as i64;
    let d = (date & 0x1F) as i64;
    if !(1..=12).contains(&m) || d == 0 {
        return None;
    }
    let (yy, mm) = if m <= 2 { (y - 1, m + 9) } else { (y, m - 3) };
    let era = yy.div_euclid(400);
    let yoe = yy - era * 400;
    let doy = (153 * mm + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    let secs = days * 86_400 + ((time >> 11) as i64) * 3600 + (((time >> 5) & 0x3F) as i64) * 60 + ((time & 0x1F) as i64) * 2;
    (secs >= 0).then(|| UNIX_EPOCH + Duration::from_secs(secs as u64))
}

fn start_extract(jobs: &SharedJobs, zip_path: PathBuf, dest: Option<PathBuf>) -> Result<Value, Reply> {
    let mut f = File::open(&zip_path).map_err(|e| io_reply(e, "Couldn't open the ZIP"))?;
    let items = read_central_directory(&mut f).map_err(|e| Reply::err(415, e.to_string()))?;
    let parent = dest.unwrap_or_else(|| zip_path.parent().map(Path::to_path_buf).unwrap_or_default());
    if !parent.is_dir() {
        return Err(Reply::err(404, "That folder isn't there any more."));
    }
    let stem = zip_path.file_stem().map(|s| s.to_string_lossy().into_owned()).unwrap_or_else(|| "Extracted".into());
    let target = unique_in(&parent, &clean_name(&stem).unwrap_or_else(|| "Extracted".into()), true);
    let job = jobs.start("extract", &format!("Extracting “{}”", zip_path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default()));
    let id = job.id.clone();
    let shown_target = shown(&target);
    let files = items.iter().filter(|i| !i.name.ends_with('/')).count();
    job.set_totals(files, items.iter().map(|i| i.usize_).sum());
    thread::spawn(move || {
        let res = (|| -> io::Result<usize> {
            fs::create_dir(&target)?;
            let mut done = 0usize;
            let mut buf = vec![0u8; 256 * 1024];
            for it in &items {
                job.checkpoint().map_err(|_| stop_err())?;
                let Some(parts) = safe_parts(&it.name) else { continue };
                let mut out_path = target.clone();
                for p in &parts {
                    out_path.push(p);
                }
                if it.name.ends_with('/') {
                    fs::create_dir_all(&out_path)?;
                    continue;
                }
                if it.flags & 1 != 0 {
                    return Err(io::Error::other("This ZIP is protected with a password, so it can't be extracted here."));
                }
                if let Some(dir) = out_path.parent() {
                    fs::create_dir_all(dir)?;
                }
                done += 1;
                job.set_item(parts.last().map(String::as_str).unwrap_or(""), done);
                f.seek(SeekFrom::Start(it.offset))?;
                let mut lh = [0u8; 30];
                f.read_exact(&mut lh)?;
                if lh[..4] != [0x50, 0x4b, 0x03, 0x04] {
                    return Err(io::Error::other("This ZIP is damaged."));
                }
                let skip = u16::from_le_bytes([lh[26], lh[27]]) as i64 + u16::from_le_bytes([lh[28], lh[29]]) as i64;
                f.seek(SeekFrom::Current(skip))?;
                let raw = (&mut f).take(it.csize);
                let mut reader: Box<dyn Read> = match it.method {
                    0 => Box::new(raw),
                    8 => Box::new(flate2::read::DeflateDecoder::new(raw)),
                    _ => return Err(io::Error::other(format!("“{}” uses a ZIP method this app can't read.", it.name))),
                };
                let out_path = unique_in(out_path.parent().unwrap_or(&target), &parts[parts.len() - 1], false);
                let stage = out_path.with_file_name(format!(".NX-{}.part", crate::crypto::generate_hex_id()?));
                let mut out = File::create_new(&stage)?;
                let result = (|| -> io::Result<()> {
                let mut decoded = 0u64;
                let mut crc = Crc32::new();
                loop {
                    job.checkpoint().map_err(|_| stop_err())?;
                    let n = reader.read(&mut buf)?;
                    if n == 0 {
                        break;
                    }
                    decoded += n as u64;
                    if decoded > it.usize_ { return Err(io::Error::other("ZIP entry too long.")); }
                    crc.update(&buf[..n]);
                    out.write_all(&buf[..n])?;
                    job.add_bytes(n as u64);
                }
                if let Some(t) = dos_to_system(it.time, it.date) {
                    let _ = out.set_modified(t);
                }
                if decoded != it.usize_ || crc.finalize() != it.crc {
                    return Err(io::Error::other("ZIP entry size or checksum mismatch."));
                }
                out.sync_all()?;
                drop(out);
                publish_new(&stage, &out_path)
                })();
                if result.is_err() { let _ = fs::remove_file(&stage); }
                result?;
            }
            Ok(done)
        })();
        match res {
            Ok(n) => job.finish_ok(json!({ "path": shown(&target), "files": n }).to_string()),
            Err(e) => {
                if job.cancelled() {
                    let _ = fs::remove_dir_all(&target);
                    job.finish_cancelled()
                } else {
                    job.finish_err(&format!("Couldn't extract: {e}"))
                }
            }
        }
    });
    Ok(json!({ "id": id, "path": shown_target }))
}

// MARK: - Routes

/// Handles `/_nx_ui/pc/*`. `body` is the small JSON body of POST requests.
pub fn route(head: &HttpRequestHead, body: &[u8], jobs: &SharedJobs) -> Reply {
    route_with(head, body, jobs, &crate::window_delete::System)
}

/// `bin` is Windows' Recycle Bin, or the one of a test.
fn route_with(head: &HttpRequestHead, body: &[u8], jobs: &SharedJobs, bin: &dyn Bin) -> Reply {
    let sub = head.path.strip_prefix("/_nx_ui/pc/").unwrap_or("");
    let path = || PathBuf::from(arg(head, "path"));
    let b = || body_json(body).unwrap_or(Value::Null);
    let bpath = |v: &Value, k: &str| PathBuf::from(v.get(k).and_then(|s| s.as_str()).unwrap_or(""));
    let ok = |r: Result<Value, Reply>| match r {
        Ok(v) => Reply::json(v),
        Err(e) => e,
    };
    if sub.starts_with("archive/") || sub.starts_with("iso/") {
        return crate::archive::route(head.method.as_str(), sub, head, body, jobs);
    }
    // Build 66: OpenSCAD presets, saving the Customizer's values, and export.
    if sub.starts_with("scad/") {
        return crate::model3d::scad_route(head.method.as_str(), sub, body);
    }
    match (head.method.as_str(), sub) {
        ("GET", "roots") => Reply::json(roots_json()),
        ("POST", "there") => {
            let v = b();
            let paths: Vec<PathBuf> = str_list(&v, "paths").into_iter().take(100).map(PathBuf::from).collect();
            Reply::json(there_json(&paths, Duration::from_secs(3), |p| p.is_dir()))
        }
        ("GET", "compare") => ok(crate::tools::compare(Path::new(arg(head, "a")), Path::new(arg(head, "b")), Duration::from_secs(30))),
        ("POST", "duplicates") => {
            let v = b();
            ok(crate::tools::start_duplicates(jobs, bpath(&v, "path")))
        }
        ("GET", "list") => match list_json(&path(), arg(head, "hidden") == "1") {
            Ok(v) => Reply::json(v),
            Err(e) => io_reply(e, "Couldn't open the folder"),
        },
        ("GET", "search") => {
            let q = arg(head, "q").trim();
            if q.is_empty() {
                return Reply::err(400, "Type something to search for.");
            }
            let (sub, hidden) = (arg(head, "sub") != "0", arg(head, "hidden") == "1");
            if arg(head, "ocr") == "1" {
                let read = crate::ocr::read_text;
                let mut pass = crate::ocr::Pass::new(&read, crate::ocr::shared_cache(), crate::ocr::BUDGET);
                return Reply::json(search_json(&path(), q, sub, hidden, Some(&mut pass)));
            }
            Reply::json(search_json(&path(), q, sub, hidden, None))
        }
        ("GET", "info") => match info_json(&path()) {
            Ok(v) => Reply::json(v),
            Err(e) => io_reply(e, "Couldn't read the details"),
        },
        ("GET", "hash") => match hash_json(&path()) {
            Ok(v) => Reply::json(v),
            Err(e) => io_reply(e, "Couldn't read the file"),
        },
        ("GET", "thumb") => {
            let px = crate::thumbs::clamp_px(arg(head, "px").parse().ok());
            match crate::filethumbs::thumbnail(&path(), px) {
                Ok(jpeg) => Reply { code: 200, content_type: "image/jpeg", body: jpeg },
                Err(e) => Reply::err(404, e.to_string()),
            }
        }
        ("POST", "mkdir") => {
            let v = b();
            ok(mkdir(&bpath(&v, "path"), v.get("name").and_then(|s| s.as_str()).unwrap_or("")).inspect(|_| crate::nxlog::window_step("new_folder", 1)))
        }
        ("POST", "rename") => {
            let v = b();
            ok(rename(&bpath(&v, "path"), v.get("name").and_then(|s| s.as_str()).unwrap_or("")).inspect(|_| crate::nxlog::window_step("rename", 1)))
        }
        ("POST", "delete") => {
            let v = b();
            let paths = str_list(&v, "paths");
            if paths.is_empty() {
                return Reply::err(400, "Nothing was selected.");
            }
            ok(delete(&paths, v.get("permanent").and_then(|x| x.as_bool()).unwrap_or(false), v.get("twins"), bin)
                .inspect(|_| crate::nxlog::window_step("delete", paths.len())))
        }
        // Build 67: Settings > About shows where companion.log is and opens its folder.
        ("GET", "log-path") => Reply::json(json!({ "path": crate::nxlog::path().display().to_string() })),
        // Build 75 (NX075-11): the answer says how many records were saved, so the window can tell an empty export apart.
        ("POST", "export-logs") => export_answer(crate::nxlog::export(), |file| open_item(file, true).is_ok()),
        ("POST", "open-logs") => {
            let file = crate::nxlog::path();
            if fs::metadata(&file).is_err() {
                crate::nxlog::log("Log folder opened from Settings");
            }
            ok(open_item(&file, true))
        }
        ("POST", "open") => {
            let v = b();
            ok(open_item(&bpath(&v, "path"), v.get("reveal").and_then(|x| x.as_bool()).unwrap_or(false)))
        }
        ("POST", "transfer") => {
            let v = b();
            let op = v.get("op").and_then(|s| s.as_str()).unwrap_or("copy");
            let sources = str_list(&v, "sources").into_iter().map(PathBuf::from).collect();
            ok(start_transfer(jobs, if op == "move" { "move" } else { "copy" }, sources, bpath(&v, "dest")))
        }
        ("POST", "zip") => {
            let v = b();
            ok(start_zip(jobs, str_list(&v, "sources").into_iter().map(PathBuf::from).collect(), bpath(&v, "dest")))
        }
        ("POST", "extract") => {
            let v = b();
            let dest = v.get("dest").and_then(|s| s.as_str()).filter(|s| !s.is_empty()).map(PathBuf::from);
            ok(start_extract(jobs, bpath(&v, "path"), dest))
        }
        _ => Reply::err(404, "Not Found"),
    }
}

/// Handles `/_nx_ui/jobs*`.
pub fn jobs_route(head: &HttpRequestHead, body: &[u8], jobs: &SharedJobs) -> Reply {
    let id = arg(head, "id");
    match (head.method.as_str(), head.path.as_str()) {
        ("GET", "/_nx_ui/jobs") => Reply { code: 200, content_type: "application/json; charset=utf-8", body: jobs.json().into_bytes() },
        ("POST", "/_nx_ui/jobs/control") => {
            if jobs.control(id, arg(head, "action")) {
                Reply::json(json!({ "ok": true }))
            } else {
                Reply::err(409, "That job can't do that now.")
            }
        }
        ("POST", "/_nx_ui/jobs/answer") => {
            let v = body_json(body).unwrap_or(Value::Null);
            let choice = match v.get("choice").and_then(|s| s.as_str()) {
                Some("replace") => Choice::Replace,
                Some("keep") => Choice::KeepBoth,
                Some("skip") => Choice::Skip,
                _ => return Reply::err(400, "Choose Keep both, Skip or Replace."),
            };
            if jobs.answer(id, choice, v.get("all").and_then(|x| x.as_bool()).unwrap_or(false)) {
                Reply::json(json!({ "ok": true }))
            } else {
                Reply::err(409, "That question was already answered.")
            }
        }
        _ => Reply::err(404, "Not Found"),
    }
}

/// Window settings (sounds, appearance, This PC choices), kept by the engine as one JSON document.
pub fn ui_settings_route(head: &HttpRequestHead, body: &[u8], file: Option<&Path>) -> Reply {
    match head.method.as_str() {
        "GET" => {
            let text = file.and_then(|p| fs::read_to_string(p).ok()).unwrap_or_else(|| "{}".into());
            let v: Value = serde_json::from_str(&text).ok().filter(Value::is_object).unwrap_or_else(|| json!({}));
            Reply::json(v)
        }
        "POST" | "PUT" => {
            let Some(v) = body_json(body).filter(Value::is_object) else {
                return Reply::err(400, "Settings must be a JSON object.");
            };
            if body.len() > 256 * 1024 {
                return Reply::err(400, "Settings are too large.");
            }
            let Some(p) = file else { return Reply::json(json!({ "ok": true, "saved": false })) };
            let tmp = p.with_extension("json.tmp");
            let res = (|| -> io::Result<()> {
                if let Some(d) = p.parent() {
                    fs::create_dir_all(d)?;
                }
                fs::write(&tmp, serde_json::to_vec_pretty(&v)?)?;
                fs::rename(&tmp, p)
            })();
            match res {
                Ok(()) => Reply::json(json!({ "ok": true, "saved": true })),
                Err(e) => io_reply(e, "Couldn't save the settings"),
            }
        }
        _ => Reply::err(404, "Not Found"),
    }
}

/// Lets other modules start jobs with the same registry.
pub fn new_jobs() -> SharedJobs {
    Arc::new(crate::jobs::Jobs::default())
}

/// A request head for tests.
#[cfg(test)]
pub fn tests_head(method: &str, path: &str, q: &[(&str, &str)]) -> HttpRequestHead {
    HttpRequestHead {
        method: method.into(),
        path: path.into(),
        query: q.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect(),
        version: "HTTP/1.1".into(),
        headers: std::collections::HashMap::new(),
    }
}

/// Waits for a job to end (tests only).
#[cfg(test)]
pub fn tests_wait(jobs: &SharedJobs, id: &str) -> Value {
    for _ in 0..1000 {
        let v: Value = serde_json::from_str(&jobs.json()).unwrap();
        let j = v["jobs"].as_array().unwrap().iter().find(|j| j["id"] == id).cloned().unwrap();
        if matches!(j["state"].as_str(), Some("done" | "failed" | "cancelled" | "conflict")) {
            return j;
        }
        thread::sleep(Duration::from_millis(10));
    }
    panic!("job didn't finish");
}

#[cfg(test)]
mod name_table;

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    /// Build 80 (NX080-08): a saved file is a success whether or not File Explorer could show it; only a
    /// file that wasn't saved is an error.
    #[test]
    fn b80_export_is_a_success_once_the_file_is_saved() {
        let file = PathBuf::from("logs").join("NewExplorer-Diagnostics.jsonl");
        let shown = export_answer(Ok((file.clone(), 3)), |_| true);
        let v: Value = serde_json::from_slice(&shown.body).unwrap();
        assert_eq!((shown.code, v["ok"].as_bool(), v["records"].as_u64(), v["shown"].as_bool()), (200, Some(true), Some(3), Some(true)));
        assert_eq!(v["path"].as_str(), Some(file.display().to_string().as_str()));
        let hidden = export_answer(Ok((file.clone(), 0)), |_| false);
        let v: Value = serde_json::from_slice(&hidden.body).unwrap();
        assert_eq!((hidden.code, v["ok"].as_bool(), v["records"].as_u64(), v["shown"].as_bool()), (200, Some(true), Some(0), Some(false)));
        let mut asked = false;
        let failed = export_answer(Err(io::Error::new(io::ErrorKind::PermissionDenied, "no")), |_| { asked = true; true });
        assert!(failed.code >= 400 && !asked, "nothing saved: an error, and nothing to show");
    }

    /// A link folder opens the folder it points to.
    #[cfg(unix)]
    #[test]
    fn link_folders_open_their_target() {
        let base = std::env::temp_dir().join(format!("nx-link-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(base.join("Music")).unwrap();
        std::os::unix::fs::symlink(base.join("Music"), base.join("My Music")).unwrap();
        let listed = list_json(&base, false).unwrap();
        let items = listed["items"].as_array().unwrap();
        assert_eq!(items.len(), 2);
        let link = items.iter().find(|i| i["name"] == "My Music").unwrap();
        assert_eq!(link["open"].as_str().unwrap(), shown(&fs::canonicalize(base.join("Music")).unwrap()));
        assert_eq!(link["path"].as_str().unwrap(), shown(&base.join("My Music")));
        assert_eq!(link["dir"], true);
        let _ = fs::remove_dir_all(&base);
    }

    /// A hidden, system link folder (like "My Music" in Documents) pointing to a plain folder is
    /// left out, as Explorer does; the folder it points to still shows.
    #[cfg(windows)]
    #[test]
    fn hidden_link_folders_stay_hidden() {
        use std::process::Command;
        let base = std::env::temp_dir().join(format!("nx-junction-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(base.join("Music")).unwrap();
        let link = base.join("My Music");
        let ok = Command::new("cmd").args(["/C", "mklink", "/J"]).arg(&link).arg(base.join("Music")).status().unwrap();
        assert!(ok.success());
        let ok = Command::new("attrib").args(["+H", "+S", "/L"]).arg(&link).status().unwrap();
        assert!(ok.success());
        let listed = list_json(&base, false).unwrap();
        let names: Vec<String> = listed["items"].as_array().unwrap().iter()
            .map(|i| i["name"].as_str().unwrap().to_string()).collect();
        assert_eq!(names, vec!["Music".to_string()]);
        let all = list_json(&base, true).unwrap();
        assert_eq!(all["items"].as_array().unwrap().len(), 2);
        let opened = all["items"].as_array().unwrap().iter().find(|i| i["name"] == "My Music").unwrap();
        assert_eq!(opened["open"].as_str().unwrap(), shown(&fs::canonicalize(base.join("Music")).unwrap()));
        let _ = Command::new("cmd").args(["/C", "rmdir"]).arg(&link).status();
        let _ = fs::remove_dir_all(&base);
    }

    pub(super) fn head(method: &str, path: &str, q: &[(&str, &str)]) -> HttpRequestHead {
        HttpRequestHead {
            method: method.into(),
            path: path.into(),
            query: q.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect(),
            version: "HTTP/1.1".into(),
            headers: HashMap::new(),
        }
    }

    pub(super) fn tmpdir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("nx-pc-{tag}-{}", crate::crypto::generate_hex_id().unwrap()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    pub(super) fn wait(jobs: &SharedJobs, id: &str) -> Value {
        for _ in 0..500 {
            let v: Value = serde_json::from_str(&jobs.json()).unwrap();
            let j = v["jobs"].as_array().unwrap().iter().find(|j| j["id"] == id).cloned().unwrap();
            if matches!(j["state"].as_str(), Some("done" | "failed" | "cancelled" | "conflict")) {
                return j;
            }
            thread::sleep(Duration::from_millis(10));
        }
        panic!("job did not finish");
    }

    #[test]
    fn late_conflict_and_invalid_overwrite_keep_originals() {
        let dir = tmpdir("late");
        let old = dir.join("old");
        let new = dir.join("new");
        fs::write(&old, b"original").unwrap();
        fs::write(&new, b"replacement").unwrap();
        assert!(publish_new(&new,&old).is_err());
        assert_eq!(fs::read(&old).unwrap(), b"original");
        assert_eq!(fs::read(&new).unwrap(), b"replacement");
        let folder = dir.join("folder");
        fs::create_dir(&folder).unwrap();
        fs::write(folder.join("child"), b"sentinel").unwrap();
        assert!(crate::fs_ops::publish_file(&new,&folder,true).is_err());
        assert_eq!(fs::read(folder.join("child")).unwrap(),b"sentinel");
        let before = fs::metadata(&new).unwrap();
        fs::write(&new,b"x").unwrap();
        assert!(!unchanged(&before,&fs::metadata(&new).unwrap()));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn bad_crc_does_not_publish_entry() {
        let dir=tmpdir("crc");
        let path=dir.join("bad.zip");
        let mut z=ZipWriter::new(File::create(&path).unwrap());
        z.add_file("café.txt",Ok(SystemTime::now()),&b"test"[..],false,|_|Ok(())).unwrap();
        drop(z.finish().unwrap());
        let mut bytes=fs::read(&path).unwrap();
        let pos=bytes.windows(4).position(|w| w==b"PK\x01\x02").unwrap();
        bytes[pos+16] ^= 1;
        fs::write(&path,bytes).unwrap();
        let jobs=new_jobs();
        let r=start_extract(&jobs,path,None).unwrap();
        assert_eq!(wait(&jobs,r["id"].as_str().unwrap())["state"],"failed");
        assert!(!dir.join("bad/café.txt").exists());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn md5_matches_known_values() {
        let h = |s: &[u8]| { let mut m = Md5::new(); m.update(s); m.finalize_hex() };
        assert_eq!(h(b""), "d41d8cd98f00b204e9800998ecf8427e");
        assert_eq!(h(b"The quick brown fox jumps over the lazy dog"), "9e107d9d372bb6826bd81d3542a419d6");
        let long = vec![b'a'; 1000];
        assert_eq!(h(&long), "cabe45dcc9ae5b66ba86600cca6b8ba8");
    }

    #[test]
    fn list_mkdir_rename_delete_and_settings() {
        let jobs = new_jobs();
        let d = tmpdir("basic");
        fs::write(d.join("a.txt"), b"hello").unwrap();
        fs::write(d.join(".NX-x.part"), b"half").unwrap();
        let r = route(&head("GET", "/_nx_ui/pc/list", &[("path", d.to_str().unwrap())]), b"", &jobs);
        let v: Value = serde_json::from_slice(&r.body).unwrap();
        assert_eq!(v["items"].as_array().unwrap().len(), 1, "temp files stay hidden");
        let body = json!({ "path": d.to_str().unwrap(), "name": "New folder" }).to_string();
        assert_eq!(route(&head("POST", "/_nx_ui/pc/mkdir", &[]), body.as_bytes(), &jobs).code, 200);
        assert_eq!(route(&head("POST", "/_nx_ui/pc/mkdir", &[]), body.as_bytes(), &jobs).code, 409);
        let bad = json!({ "path": d.to_str().unwrap(), "name": "a:b" }).to_string();
        assert_eq!(route(&head("POST", "/_nx_ui/pc/mkdir", &[]), bad.as_bytes(), &jobs).code, 400);
        let ren = json!({ "path": d.join("a.txt").to_str().unwrap(), "name": "b.txt" }).to_string();
        assert_eq!(route(&head("POST", "/_nx_ui/pc/rename", &[]), ren.as_bytes(), &jobs).code, 200);
        assert!(d.join("b.txt").is_file());
        let h = route(&head("GET", "/_nx_ui/pc/hash", &[("path", d.join("b.txt").to_str().unwrap())]), b"", &jobs);
        let hv: Value = serde_json::from_slice(&h.body).unwrap();
        assert_eq!(hv["md5"], "5d41402abc4b2a76b9719d911017c592");
        assert_eq!(hv["sha256"], "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824");
        let s = route(&head("GET", "/_nx_ui/pc/search", &[("path", d.to_str().unwrap()), ("q", "B.T")]), b"", &jobs);
        let sv: Value = serde_json::from_slice(&s.body).unwrap();
        assert_eq!(sv["items"].as_array().unwrap().len(), 1);
        let del = json!({ "paths": [d.join("b.txt").to_str().unwrap()], "permanent": true }).to_string();
        // Build 84: never the real Recycle Bin.
        let bin = crate::window_delete::tests::TestBin::new(d.join("bin"));
        let done = route_with(&head("POST", "/_nx_ui/pc/delete", &[]), del.as_bytes(), &jobs, &bin);
        assert_eq!(done.code, 200);
        let done: Value = serde_json::from_slice(&done.body).unwrap();
        assert_eq!(done, json!({ "ok": true, "deleted": 1, "items": [{ "path": d.join("b.txt").to_str().unwrap(), "result": "deleted" }] }));
        assert!(!d.join("b.txt").exists());
        assert_eq!(route_with(&head("POST", "/_nx_ui/pc/delete", &[]), del.as_bytes(), &jobs, &bin).code, 404, "it's gone already");
        assert_eq!(route_with(&head("POST", "/_nx_ui/pc/delete", &[]), b"{\"paths\":[]}", &jobs, &bin).code, 400);
        assert_eq!(*bin.asked.lock().unwrap(), [("b.txt".to_string(), true)]);

        let sfile = d.join("ui-settings.json");
        let w = ui_settings_route(&head("POST", "/_nx_ui/ui-settings", &[]), br#"{"sound":{"master":false}}"#, Some(&sfile));
        assert_eq!(w.code, 200);
        let r = ui_settings_route(&head("GET", "/_nx_ui/ui-settings", &[]), b"", Some(&sfile));
        assert!(String::from_utf8_lossy(&r.body).contains("\"master\":false"));
        assert_eq!(ui_settings_route(&head("POST", "/_nx_ui/ui-settings", &[]), b"[1]", Some(&sfile)).code, 400);
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn search_finds_text_in_pictures_when_asked() {
        // Build 61: "Text in pictures" finds a picture by the words in it, marks it, and reads it only once.
        let d = tmpdir("ocr");
        fs::create_dir_all(d.join("scans")).unwrap();
        fs::write(d.join("scans").join("IMG_001.png"), b"pic").unwrap();
        fs::write(d.join("notes.txt"), b"invoice in a text file is not a picture").unwrap();
        let calls = std::cell::Cell::new(0);
        let read = |p: &Path| -> Result<String, crate::ocr::OcrError> {
            calls.set(calls.get() + 1);
            assert!(p.ends_with("IMG_001.png"));
            Ok("Invoice 2026".into())
        };
        let cache = std::sync::Mutex::new(crate::ocr::Cache::in_memory());
        let none = search_json(&d, "invoice", true, false, None);
        assert_eq!(none["items"].as_array().unwrap().len(), 0, "without the switch only names count");
        let mut pass = crate::ocr::Pass::new(&read, &cache, crate::ocr::BUDGET);
        let v = search_json(&d, "invoice", true, false, Some(&mut pass));
        let items = v["items"].as_array().unwrap();
        assert_eq!(items.len(), 1);
        assert_eq!(items[0]["name"], "IMG_001.png");
        assert_eq!(items[0]["ocr"], true);
        assert_eq!(v["unread"], 0);
        let mut again = crate::ocr::Pass::new(&read, &cache, crate::ocr::BUDGET);
        let v2 = search_json(&d, "2026", true, false, Some(&mut again));
        assert_eq!(v2["items"].as_array().unwrap().len(), 1);
        assert_eq!(calls.get(), 1, "the second search uses the cache");
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn b85_a_copy_in_the_window_keeps_the_pc_awake_while_its_bytes_move() {
        let dir = tmpdir("awake");
        let (from, to) = (dir.join("from"), dir.join("to"));
        fs::create_dir_all(&from).unwrap();
        fs::create_dir_all(&to).unwrap();
        fs::write(from.join("a.bin"), vec![7u8; (2 << 20) + 5]).unwrap();
        fs::write(from.join("empty.bin"), b"").unwrap();
        let jobs = new_jobs();
        let run = |name: &str, moving: bool| {
            let job = jobs.start("copy", "Copying");
            let calls = crate::awake::calls_during(|| {
                Copier::new(&job, moving, &[], &to).item(&from.join(name), &to).unwrap();
            });
            job.finish_ok("{}".into());
            calls
        };
        assert_eq!(run("a.bin", false), 3, "2 MB and a rest, read in parts of 1 MB");
        assert_eq!(run("empty.bin", false), 0);
        fs::remove_file(to.join("a.bin")).unwrap();
        assert_eq!(run("a.bin", true), 0, "a move on the same drive only renames");
        assert_eq!(fs::read(to.join("a.bin")).unwrap().len(), (2 << 20) + 5);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn b77_paste_uses_the_explicit_source_and_destination() {
        let d = tmpdir("tabs");
        let jobs = new_jobs();
        for (folder, bytes) in [("A", b"original".as_slice()), ("B", b"other")] {
            fs::create_dir(d.join(folder)).unwrap();
            fs::write(d.join(folder).join("same.png"), bytes).unwrap();
        }
        let dest = d.join("out");
        fs::create_dir(&dest).unwrap();
        let body = json!({"op":"copy","sources":[d.join("B/same.png")],"dest":dest}).to_string();
        let reply = route(&head("POST", "/_nx_ui/pc/transfer", &[]), body.as_bytes(), &jobs);
        let result = serde_json::from_slice::<Value>(&reply.body).unwrap();
        assert_eq!(wait(&jobs, result["id"].as_str().unwrap())["state"], "done");
        assert_eq!(fs::read(d.join("A/same.png")).unwrap(), b"original");
        assert_eq!(fs::read(d.join("B/same.png")).unwrap(), b"other");
        assert_eq!(fs::read(dest.join("same.png")).unwrap(), b"other");
        fs::remove_dir_all(d).unwrap();
    }

    #[test]
    fn copy_asks_about_clashes_and_move_empties_the_source() {
        let jobs = new_jobs();
        let d = tmpdir("copy");
        let src = d.join("src");
        let dst = d.join("dst");
        fs::create_dir_all(src.join("inner")).unwrap();
        fs::create_dir_all(&dst).unwrap();
        fs::write(src.join("one.txt"), b"1111").unwrap();
        fs::write(src.join("inner/two.txt"), b"22").unwrap();
        fs::write(dst.join("one.txt"), b"old").unwrap();
        let body = json!({ "op": "copy", "sources": [src.join("one.txt").to_str().unwrap(), src.join("inner").to_str().unwrap()], "dest": dst.to_str().unwrap() }).to_string();
        let r = route(&head("POST", "/_nx_ui/pc/transfer", &[]), body.as_bytes(), &jobs);
        let id = serde_json::from_slice::<Value>(&r.body).unwrap()["id"].as_str().unwrap().to_string();
        let j = wait(&jobs, &id);
        assert_eq!(j["state"], "conflict");
        assert_eq!(j["conflict"]["name"], "one.txt");
        let a = route_answer(&jobs, &id, "keep");
        assert_eq!(a, 200);
        let j = wait(&jobs, &id);
        assert_eq!(j["state"], "done", "{j}");
        assert_eq!(fs::read(dst.join("one.txt")).unwrap(), b"old");
        assert_eq!(fs::read(dst.join("one (2).txt")).unwrap(), b"1111");
        assert_eq!(fs::read(dst.join("inner/two.txt")).unwrap(), b"22");
        assert_eq!(j["bytes"], 6);

        // Copy into the same folder makes a second copy instead of asking.
        let body = json!({ "op": "copy", "sources": [dst.join("one.txt").to_str().unwrap()], "dest": dst.to_str().unwrap() }).to_string();
        let r = route(&head("POST", "/_nx_ui/pc/transfer", &[]), body.as_bytes(), &jobs);
        let id = serde_json::from_slice::<Value>(&r.body).unwrap()["id"].as_str().unwrap().to_string();
        assert_eq!(wait(&jobs, &id)["state"], "done");
        assert!(dst.join("one (3).txt").is_file());

        // A folder can't go inside itself.
        let body = json!({ "op": "copy", "sources": [src.to_str().unwrap()], "dest": src.join("inner").to_str().unwrap() }).to_string();
        let r = route(&head("POST", "/_nx_ui/pc/transfer", &[]), body.as_bytes(), &jobs);
        let id = serde_json::from_slice::<Value>(&r.body).unwrap()["id"].as_str().unwrap().to_string();
        assert_eq!(wait(&jobs, &id)["state"], "failed");

        let moved = d.join("moved");
        fs::create_dir_all(&moved).unwrap();
        let body = json!({ "op": "move", "sources": [src.to_str().unwrap()], "dest": moved.to_str().unwrap() }).to_string();
        let r = route(&head("POST", "/_nx_ui/pc/transfer", &[]), body.as_bytes(), &jobs);
        let id = serde_json::from_slice::<Value>(&r.body).unwrap()["id"].as_str().unwrap().to_string();
        assert_eq!(wait(&jobs, &id)["state"], "done");
        assert!(!src.exists());
        assert_eq!(fs::read(moved.join("src/inner/two.txt")).unwrap(), b"22");
        fs::remove_dir_all(&d).unwrap();
    }

    /// Build 87: "Do this for all" with Replace. A file where a folder is can't be replaced, so that one is asked and says why, and the
    /// answer before doesn't count for it. The files after it are replaced without a question.
    #[test]
    fn b87_replace_for_all_asks_where_replace_is_not_possible() {
        let (jobs, d) = (new_jobs(), tmpdir("forall"));
        let (src, dst) = (d.join("src"), d.join("dst"));
        for dir in [&src, &dst, &dst.join("b.txt")] { fs::create_dir(dir).unwrap(); }
        for name in ["a.txt", "b.txt", "c.txt"] { fs::write(src.join(name), format!("new {name}")).unwrap(); }
        for name in ["a.txt", "c.txt"] { fs::write(dst.join(name), "old").unwrap(); }
        fs::write(dst.join("b.txt/inside"), "stays").unwrap();
        let sources: Vec<PathBuf> = ["a.txt", "b.txt", "c.txt"].iter().map(|n| src.join(n)).collect();
        let body = json!({ "op": "copy", "sources": sources, "dest": dst }).to_string();
        let r = route(&head("POST", "/_nx_ui/pc/transfer", &[]), body.as_bytes(), &jobs);
        let id = serde_json::from_slice::<Value>(&r.body).unwrap()["id"].as_str().unwrap().to_string();
        let answer = |choice: &str, all: bool| jobs_route(&head("POST", "/_nx_ui/jobs/answer", &[("id", &id)]), json!({ "choice": choice, "all": all }).to_string().as_bytes(), &jobs).code;
        let j = wait(&jobs, &id);
        assert_eq!((j["conflict"]["name"].as_str(), &j["conflict"]["no_replace"], j["count"].as_u64()), (Some("a.txt"), &Value::Null, Some(3)));
        assert!(j["conflict"]["src_mtime"].as_f64().unwrap() > 0.0 && j["conflict"]["dst_mtime"].as_f64().unwrap() > 0.0);
        assert_eq!(answer("replace", true), 200);
        let j = wait(&jobs, &id);
        assert_eq!(j["conflict"]["name"], "b.txt", "{j}");
        assert!(j["conflict"]["no_replace"].as_str().unwrap().contains("a file can't replace it"));
        assert_eq!(answer("replace", false), 409, "the window doesn't offer it, and the engine doesn't take it");
        assert_eq!(answer("skip", false), 200);
        let j = wait(&jobs, &id);
        assert_eq!(j["state"], "done", "{j}");
        for (name, now) in [("a.txt", "new a.txt"), ("b.txt/inside", "stays"), ("c.txt", "new c.txt")] { assert_eq!(fs::read_to_string(dst.join(name)).unwrap(), now, "{name}"); }
        fs::remove_dir_all(&d).unwrap();
    }

    /// Build 87: each file is looked at again at its turn, also with "Do this for all". One that another program changes while its
    /// copy is on the way stays as the other program left it.
    #[test]
    fn b87_replace_for_all_asks_again_for_a_file_that_changes_in_between() {
        let (jobs, d) = (new_jobs(), tmpdir("between"));
        let (src, dst) = (d.join("src"), d.join("dst"));
        for dir in [&src, &dst] { fs::create_dir(dir).unwrap(); }
        for name in ["a.txt", "b.txt"] {
            fs::write(src.join(name), format!("new {name}")).unwrap();
            fs::write(dst.join(name), "old").unwrap();
        }
        let job = jobs.start("copy", "Copying");
        let control = |action: &str| jobs_route(&head("POST", "/_nx_ui/jobs/control", &[("id", &job.id), ("action", action)]), b"", &jobs).code;
        let until = |state: &str| {
            let state = format!("\"state\":\"{state}\"");
            for _ in 0..1000 { if jobs.json().contains(&state) { return; } thread::sleep(Duration::from_millis(5)); }
            panic!("never {state}: {}", jobs.json());
        };
        let ((first_done, first), (go, second)) = (std::sync::mpsc::channel(), std::sync::mpsc::channel::<()>());
        let worker = {
            let (job, src, dst) = (job.clone(), src.clone(), dst.clone());
            thread::spawn(move || {
                let sources = [src.join("a.txt"), src.join("b.txt")];
                let mut copier = Copier::new(&job, false, &sources, &dst);
                first_done.send(copier.item(&src.join("a.txt"), &dst)).unwrap();
                second.recv().unwrap();
                copier.item(&src.join("b.txt"), &dst)
            })
        };
        until("conflict");
        assert!(jobs.answer(&job.id, Choice::Replace, true));
        first.recv().unwrap().unwrap();
        assert_eq!(fs::read_to_string(dst.join("a.txt")).unwrap(), "new a.txt");
        assert_eq!(control("pause"), 200);
        go.send(()).unwrap();
        until("paused");
        fs::write(dst.join("b.txt"), "changed by another program").unwrap();
        assert_eq!(control("resume"), 200);
        until("conflict");
        assert!(jobs.json().contains("\"name\":\"b.txt\""), "{}", jobs.json());
        assert_eq!(fs::read_to_string(dst.join("b.txt")).unwrap(), "changed by another program");
        assert!(jobs.answer(&job.id, Choice::Skip, false));
        worker.join().unwrap().unwrap();
        assert_eq!(fs::read_to_string(dst.join("b.txt")).unwrap(), "changed by another program");
        assert_eq!(fs::read_dir(&dst).unwrap().count(), 2, "nothing is left behind");
        fs::remove_dir_all(&d).unwrap();
    }

    /// NX079-06: a move paused in the middle of a file whose copy another program then changes keeps the
    /// original, keeps nothing at the destination and leaves nothing behind. Left alone, or with only its time
    /// touched, it finishes.
    #[test]
    fn b79_a_paused_move_never_trusts_a_copy_that_was_changed() {
        for what in ["changed", "touched", "left alone"] {
            let change = what == "changed";
            let jobs = new_jobs();
            let d = tmpdir("pausedmove");
            let (src, dst) = (d.join("big.bin"), d.join("out"));
            fs::create_dir(&dst).unwrap();
            let bytes: Vec<u8> = (0..3_000_000u32).map(|i| (i % 253) as u8).collect();
            fs::write(&src, &bytes).unwrap();
            let job = jobs.start("move", "Moving");
            assert_eq!(jobs_route(&head("POST", "/_nx_ui/jobs/control", &[("id", &job.id), ("action", "pause")]), b"", &jobs).code, 200);
            let mover = {
                let (job, src, target) = (job.clone(), src.clone(), dst.join("big.bin"));
                thread::spawn(move || {
                    let meta = fs::symlink_metadata(&src).unwrap();
                    Copier::new(&job, true, &[], target.parent().unwrap()).file(&src, &target, &meta, None)
                })
            };
            for _ in 0..500 {
                if jobs.json().contains("\"state\":\"paused\"") { break; }
                thread::sleep(Duration::from_millis(5));
            }
            let stage = fs::read_dir(&dst).unwrap().next().unwrap().unwrap().path();
            let mut other = fs::OpenOptions::new().append(true).open(&stage).unwrap();
            match what {
                "changed" => other.write_all(b"not ours").unwrap(),
                "touched" => other.set_modified(SystemTime::now() + Duration::from_secs(5)).unwrap(),
                _ => {}
            }
            drop(other);
            assert_eq!(jobs_route(&head("POST", "/_nx_ui/jobs/control", &[("id", &job.id), ("action", "resume")]), b"", &jobs).code, 200);
            let result = mover.join().unwrap();
            if change {
                assert_eq!(result.unwrap_err(), COPY_TOUCHED);
                assert_eq!(fs::read(&src).unwrap(), bytes, "the original stays");
                assert_eq!(fs::read_dir(&dst).unwrap().count(), 0);
            } else {
                result.unwrap();
                assert!(!src.exists());
                assert_eq!(fs::read(dst.join("big.bin")).unwrap(), bytes);
            }
            fs::remove_dir_all(&d).unwrap();
        }
    }

    /// NX079-06: a half-made copy whose time was touched is judged by its bytes and its length.
    #[test]
    fn b79_a_half_made_copy_is_judged_by_its_bytes() {
        let d = tmpdir("beginslike");
        let bytes: Vec<u8> = (0..2_500_000u32).map(|i| (i % 249) as u8).collect();
        let (src, stage) = (d.join("whole.bin"), d.join("half.bin"));
        fs::write(&src, &bytes).unwrap();
        let half = 1_800_000usize;
        fs::write(&stage, &bytes[..half]).unwrap();
        assert!(begins_like(&src, &stage, half as u64));
        assert!(!begins_like(&src, &stage, half as u64 - 1) && !begins_like(&src, &stage, half as u64 + 1), "another length");
        for at in [0, 1 << 20, half - 1] {
            let mut edited = bytes[..half].to_vec();
            edited[at] ^= 1;
            fs::write(&stage, &edited).unwrap();
            assert!(!begins_like(&src, &stage, half as u64), "a byte changed at {at}");
        }
        fs::write(&stage, b"").unwrap();
        assert!(begins_like(&src, &stage, 0));
        assert!(!begins_like(&src, &d.join("gone"), 0));
        fs::remove_dir_all(&d).unwrap();
    }

    /// Build 83 (third review): while the finished part is compared, another program puts a file in its place, changes a byte
    /// that was already read, or only touches its time.
    #[test]
    fn b83_review_a_part_swapped_or_edited_while_it_is_compared_is_refused() {
        let d = tmpdir("comparing");
        let bytes: Vec<u8> = (0..2_500_000u32).map(|i| (i % 249) as u8).collect();
        let (src, stage, other) = (d.join("whole.bin"), d.join("part.bin"), d.join("other.bin"));
        fs::write(&src, &bytes).unwrap();
        let old = SystemTime::now() - Duration::from_secs(3600);
        let compare = |hook: WhileComparing| {
            fs::write(&stage, &bytes).unwrap();
            File::options().write(true).open(&stage).unwrap().set_modified(old).unwrap();
            fs::write(&other, b"abc").unwrap();
            WHILE_COMPARING.with(|h| *h.borrow_mut() = Some(hook));
            let same = begins_like(&src, &stage, bytes.len() as u64);
            WHILE_COMPARING.with(|h| *h.borrow_mut() = None);
            same
        };
        let from = other.clone();
        assert!(!compare(Box::new(move |stage, done| if done == 1 << 20 { fs::rename(&from, stage).unwrap() })), "swapped");
        assert_eq!(fs::read(&stage).unwrap(), b"abc", "the other file isn't touched");
        assert!(!compare(Box::new(|stage, done| if done == 1 << 20 {
            let mut f = File::options().write(true).open(stage).unwrap();
            f.seek(SeekFrom::Start(5)).unwrap();
            f.write_all(&[250]).unwrap();
        })), "a byte that was already read");
        let touch = |stage: &Path, ago: u64| File::options().write(true).open(stage).unwrap()
            .set_modified(SystemTime::now() - Duration::from_secs(ago)).unwrap();
        let mut times = 0;
        assert!(compare(Box::new(move |stage, done| if done == 1 << 20 { times += 1; if times == 1 { touch(stage, 60) } })), "touched once");
        let mut times = 0;
        assert!(!compare(Box::new(move |stage, done| if done == 1 << 20 { times += 1; touch(stage, 60 * times) })), "touched every time");
        fs::remove_dir_all(&d).unwrap();
    }

    fn route_answer(jobs: &SharedJobs, id: &str, choice: &str) -> u16 {
        let body = json!({ "choice": choice }).to_string();
        jobs_route(&head("POST", "/_nx_ui/jobs/answer", &[("id", id)]), body.as_bytes(), jobs).code
    }

    #[test]
    fn zip_then_extract_round_trips() {
        let jobs = new_jobs();
        let d = tmpdir("zip");
        let src = d.join("Project");
        fs::create_dir_all(src.join("sub")).unwrap();
        let big: Vec<u8> = (0..300_000u32).map(|i| (i % 251) as u8).collect();
        fs::write(src.join("data.bin"), &big).unwrap();
        fs::write(src.join("sub/readme.txt"), "hello zip ".repeat(1000)).unwrap();
        fs::write(src.join("photo.jpg"), b"not really a jpeg").unwrap();
        let body = json!({ "sources": [src.to_str().unwrap()], "dest": d.join("Project.zip").to_str().unwrap() }).to_string();
        let r = route(&head("POST", "/_nx_ui/pc/zip", &[]), body.as_bytes(), &jobs);
        let id = serde_json::from_slice::<Value>(&r.body).unwrap()["id"].as_str().unwrap().to_string();
        assert_eq!(wait(&jobs, &id)["state"], "done");
        let zsize = fs::metadata(d.join("Project.zip")).unwrap().len();
        assert!(zsize < 120_000, "deflate made it smaller: {zsize}");
        let body = json!({ "path": d.join("Project.zip").to_str().unwrap() }).to_string();
        let r = route(&head("POST", "/_nx_ui/pc/extract", &[]), body.as_bytes(), &jobs);
        assert_eq!(r.code, 200, "{}", String::from_utf8_lossy(&r.body));
        let id = serde_json::from_slice::<Value>(&r.body).unwrap()["id"].as_str().unwrap().to_string();
        let j = wait(&jobs, &id);
        assert_eq!(j["state"], "done", "{j}");
        let out = d.join("Project (2)/Project");
        assert_eq!(fs::read(out.join("data.bin")).unwrap(), big);
        assert_eq!(fs::read_to_string(out.join("sub/readme.txt")).unwrap(), "hello zip ".repeat(1000));
        assert_eq!(fs::read(out.join("photo.jpg")).unwrap(), b"not really a jpeg");
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn the_about_page_opens_only_the_project_page() {
        // Build 60: the address is fixed in the engine; the page sends no address.
        assert_eq!(REPO_URL, "https://github.com/amine-builds/Newexplorer");
        #[cfg(not(windows))]
        {
            let r = open_repo_page();
            assert_eq!(r.code, 200);
            assert!(String::from_utf8_lossy(&r.body).contains("amine-builds/Newexplorer"));
        }
    }

    /// Build 87: Home shows a pinned folder that isn't there now in grey.
    #[test]
    fn b87_home_hears_which_pinned_folders_are_there() {
        let (d, jobs) = (tmpdir("there"), SharedJobs::default());
        fs::create_dir_all(d.join("Photos")).unwrap();
        fs::write(d.join("note.txt"), b"a file is no folder").unwrap();
        let paths: Vec<String> = ["Photos", "note.txt", "gone", ""].iter().map(|n| if n.is_empty() { String::new() } else { d.join(n).display().to_string() }).collect();
        let ask = |body: Value| {
            let r = route(&head("POST", "/_nx_ui/pc/there", &[]), body.to_string().as_bytes(), &jobs);
            assert_eq!(r.code, 200);
            serde_json::from_slice::<Value>(&r.body).unwrap()
        };
        assert_eq!(ask(json!({ "paths": paths })), json!({ "there": [true, false, false, false] }));
        assert_eq!(ask(json!({ "paths": [] })), json!({ "there": [] }));
        assert_eq!(ask(json!({})), json!({ "there": [] }));
        fs::remove_dir_all(&d).unwrap();
    }

    /// A drive that doesn't answer holds nothing up, and it isn't asked again while it is still at it.
    #[test]
    fn b87_a_drive_that_does_not_answer_holds_nothing_up() {
        static ASKED: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        fn slow(p: &Path) -> bool {
            if p.ends_with("asleep") {
                ASKED.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
                thread::sleep(Duration::from_millis(900));
            }
            true
        }
        let paths = [PathBuf::from("nx87/asleep"), PathBuf::from("nx87/awake")];
        let begun = Instant::now();
        let look = || there_json(&paths, Duration::from_millis(200), slow);
        assert_eq!(look(), json!({ "there": [false, true] }));
        assert_eq!(look(), json!({ "there": [false, true] }));
        assert!(begun.elapsed() < Duration::from_millis(800), "{:?}", begun.elapsed());
        assert_eq!(ASKED.load(std::sync::atomic::Ordering::SeqCst), 1);
        thread::sleep(Duration::from_millis(1100));
        assert_eq!(there_json(&paths, Duration::from_secs(5), slow), json!({ "there": [true, true] }), "awake again, and it counts again");
    }

    #[test]
    fn zip_names_cannot_escape_the_folder() {
        assert!(safe_parts("../evil.txt").is_none());
        assert!(safe_parts("C:/Windows/evil.txt").is_none());
        assert_eq!(safe_parts("a\\b/./c.txt").unwrap(), vec!["a", "b", "c.txt"]);
        assert_eq!(dos_to_system(dos_time(Ok(UNIX_EPOCH + Duration::from_secs(1_700_000_000))).0, dos_time(Ok(UNIX_EPOCH + Duration::from_secs(1_700_000_000))).1),
            Some(UNIX_EPOCH + Duration::from_secs(1_700_000_000)));
    }
}
