//! Build 76 (NX076-04): benchmark payloads, their manifests, and the app-owned folders they go to.
//!
//! A benchmark copies **random, incompressible** files that NewExplorer made for the test, never the
//! user's files. On this PC they live in `bench\<session>` beside the Companion's settings (for example
//! `%APPDATA%\NewExplorer\bench`), outside every shared folder, and are never listed in a share. Each
//! copy is checked file by file against the manifest: the exact set of relative paths, each length and
//! each SHA-256. A missing, changed or extra file fails the run.
//!
//! The iPhone starts a test with `POST /_nx/v1/bench/open` and then sends its normal requests with an
//! `X-NX-Bench: <session>` header. The server then serves that request from the session's folder in
//! place of the shared folder (see server.rs), so the production engines run unchanged. A session is a
//! 128-bit random id given only over an authenticated connection; it expires, and every session folder
//! left by a crash is removed when the Companion starts.
//!
//! Nothing here follows a link or a reparse point: a session folder holding one fails its check, and
//! removal never leaves the session's own folder.
//!
//! Build 79 (NX079-08): a session keeps its folder's real path (Windows spells it differently from the
//! path it was made with, and the server compares paths strictly) and which folder that is. A folder put
//! in its place is never served or removed. A session answers only the iPhone that opened it.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::crypto::{to_hex, Sha256};

pub const KIB: u64 = 1 << 10;
pub const MIB: u64 = 1 << 20;
pub const GIB: u64 = 1 << 30;

/// The folder beside the settings that holds every session folder.
pub const DIR_NAME: &str = "bench";
/// Most sessions open at once.
pub const MAX_SESSIONS: usize = 2;
/// A session nobody touched for this long is closed and its folder removed.
pub const SESSION_IDLE: Duration = Duration::from_secs(30 * 60);
/// Space left free on the drive after a test's files are written.
pub const KEEP_FREE: u64 = 2 * GIB;
/// The most a session may hold.
pub const MAX_SESSION_BYTES: u64 = 4 * GIB + 256 * MIB;

/// An opaque id: 32 lowercase hexadecimal characters.
pub fn valid_id(s: &str) -> bool {
    s.len() == 32 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

pub fn new_id() -> io::Result<String> {
    let mut raw = [0u8; 16];
    crate::crypto::fill_random(&mut raw)?;
    Ok(to_hex(&raw))
}

// MARK: - Workloads

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Stage {
    /// Short runs that compare many settings.
    Screen,
    /// Longer runs that confirm the best ones against the baseline.
    Confirm,
    /// The Build 75 full workloads (00-ENGINEERING.md), only when chosen.
    Full,
}

/// One kind of test payload.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Spec {
    pub id: &'static str,
    pub title: &'static str,
    pub stage: Stage,
    pub files: u32,
    pub each: u64,
    /// Files are spread over this many folders (0: all in the top folder).
    pub folders: u32,
}

impl Spec {
    pub fn total(&self) -> u64 {
        self.files as u64 * self.each
    }

    /// The relative paths and lengths, in order.
    pub fn layout(&self) -> Vec<(String, u64)> {
        (0..self.files)
            .map(|i| {
                let name = format!("f{i:04}.bin");
                let path = if self.folders == 0 { name } else { format!("d{:02}/{name}", i % self.folders) };
                (path, self.each)
            })
            .collect()
    }

    /// The top-level items of the payload: the folders, or the files when there are none.
    pub fn top_items(&self) -> Vec<String> {
        if self.folders == 0 {
            self.layout().into_iter().map(|(p, _)| p).collect()
        } else {
            (0..self.folders.min(self.files)).map(|d| format!("d{d:02}")).collect()
        }
    }

    pub fn workload(&self) -> crate::tuning::Workload {
        crate::tuning::Workload::of(self.files as usize)
    }

    pub fn to_json(&self) -> Value {
        json!({
            "id": self.id, "title": self.title,
            "stage": match self.stage { Stage::Screen => "screen", Stage::Confirm => "confirm", Stage::Full => "full" },
            "files": self.files, "each": self.each, "folders": self.folders, "bytes": self.total(),
            "workload": self.workload().word(),
        })
    }
}

/// Every workload. Screening and confirmation exist for one file and for a batch of files large
/// enough to be sent in pieces (so the piece size and Adaptive can show a difference). The batch of
/// small files can't choose a piece size: each of its files is one piece.
pub const SPECS: &[Spec] = &[
    Spec { id: "screen_one", title: "Quick · one 128 MB file", stage: Stage::Screen, files: 1, each: 128 * MIB, folders: 0 },
    Spec { id: "screen_batch", title: "Quick · 16 files of 16 MB", stage: Stage::Screen, files: 16, each: 16 * MIB, folders: 2 },
    Spec { id: "confirm_one", title: "Confirm · one 512 MB file", stage: Stage::Confirm, files: 1, each: 512 * MIB, folders: 0 },
    Spec { id: "confirm_batch", title: "Confirm · 32 files of 16 MB", stage: Stage::Confirm, files: 32, each: 16 * MIB, folders: 4 },
    Spec { id: "capacity_batch", title: "Capacity · 8 files of 64 MiB", stage: Stage::Full, files: 8, each: 64 * MIB, folders: 2 },
    Spec { id: "full_one", title: "Full · one 4 GB file", stage: Stage::Full, files: 1, each: 4 * GIB, folders: 0 },
    Spec { id: "full_small", title: "Full · 500 files of 128 KB in 10 folders", stage: Stage::Full, files: 500, each: 128 * KIB, folders: 10 },
    // Build 80 (NX080-06 c): Auto optimize's own sizes, never offered for single tests. The speed check, then the
    // quick and confirmation runs for a link from 2 to below 10 MB/s.
    Spec { id: "speed_check", title: "Speed check · one 16 MB file", stage: Stage::Screen, files: 1, each: 16 * MIB, folders: 0 },
    Spec { id: "small_one", title: "Quick, slow link · one 32 MB file", stage: Stage::Screen, files: 1, each: 32 * MIB, folders: 0 },
    Spec { id: "small_batch", title: "Quick, slow link · 8 files of 4 MB", stage: Stage::Screen, files: 8, each: 4 * MIB, folders: 2 },
    Spec { id: "small_confirm_one", title: "Confirm, slow link · one 64 MB file", stage: Stage::Confirm, files: 1, each: 64 * MIB, folders: 0 },
    Spec { id: "small_confirm_batch", title: "Confirm, slow link · 16 files of 4 MB", stage: Stage::Confirm, files: 16, each: 4 * MIB, folders: 2 },
];

/// Build 80 (NX080-06 c): the workloads only Auto optimize uses; the tab doesn't offer them for single tests.
pub fn optimize_only(id: &str) -> bool {
    id == "speed_check" || id.starts_with("small_")
}

/// Build 80 (NX080-06 c): the quick and confirmation workloads of Auto optimize for one file or a batch, in the sizes
/// that the measured speed asks for.
pub fn optimize_specs(workload: crate::tuning::Workload, sizes: crate::optimize::Sizes) -> (Spec, Spec) {
    use crate::optimize::Sizes;
    use crate::tuning::Workload;
    let ids = match (workload, sizes) {
        (Workload::One, Sizes::Normal) => ("screen_one", "confirm_one"),
        (Workload::Batch, Sizes::Normal) => ("screen_batch", "confirm_batch"),
        (Workload::One, Sizes::Small) => ("small_one", "small_confirm_one"),
        (Workload::Batch, Sizes::Small) => ("small_batch", "small_confirm_batch"),
    };
    (spec(ids.0).unwrap(), spec(ids.1).unwrap())
}

pub fn spec(id: &str) -> Option<Spec> {
    SPECS.iter().copied().find(|s| s.id == id)
}

/// The confirmation workload that matches a screening one.
pub fn confirm_for(screen: &Spec) -> Spec {
    match screen.workload() {
        crate::tuning::Workload::One => spec("confirm_one").unwrap(),
        crate::tuning::Workload::Batch => spec("confirm_batch").unwrap(),
    }
}

// MARK: - Manifests

#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub struct Entry {
    /// Relative, `/`-separated, only `[a-z0-9._-]` in each part, never starting with a dot.
    pub path: String,
    pub len: u64,
    pub sha256: String,
}

impl Entry {
    pub fn to_json(&self) -> Value {
        json!({"path": self.path, "len": self.len, "sha256": self.sha256})
    }
    pub fn from_json(v: &Value) -> Option<Entry> {
        let path = v["path"].as_str()?.to_string();
        let sha256 = v["sha256"].as_str()?.to_ascii_lowercase();
        if !valid_rel(&path) || sha256.len() != 64 || !sha256.bytes().all(|b| b.is_ascii_hexdigit()) {
            return None;
        }
        Some(Entry { path, len: v["len"].as_u64()?, sha256 })
    }
}

/// A relative test path: 1 to 4 parts of `[a-z0-9._-]`, none starting with a dot.
pub fn valid_rel(path: &str) -> bool {
    let parts: Vec<&str> = path.split('/').collect();
    !path.is_empty()
        && parts.len() <= 4
        && parts.iter().all(|p| {
            !p.is_empty() && p.len() <= 64 && !p.starts_with('.')
                && p.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'.' | b'_' | b'-'))
        })
}

/// A list of entries, read from JSON; None when any entry is invalid or repeated.
pub fn manifest_from_json(v: &Value) -> Option<Vec<Entry>> {
    let mut out = Vec::new();
    for e in v.as_array()? {
        out.push(Entry::from_json(e)?);
    }
    out.sort();
    if out.windows(2).any(|w| w[0].path == w[1].path) {
        return None;
    }
    Some(out)
}

pub fn manifest_json(entries: &[Entry]) -> Value {
    Value::Array(entries.iter().map(Entry::to_json).collect())
}

/// How a copy compares with its manifest.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Verdict {
    pub files: usize,
    pub bytes: u64,
    pub missing: usize,
    pub extra: usize,
    pub changed: usize,
}

impl Verdict {
    pub fn ok(&self) -> bool {
        self.missing == 0 && self.extra == 0 && self.changed == 0
    }
}

/// Exactly the expected files, each with its length and digest; anything else is counted against it.
pub fn verify(expected: &[Entry], got: &[Entry], staging_left: usize) -> Verdict {
    let want: HashMap<&str, &Entry> = expected.iter().map(|e| (e.path.as_str(), e)).collect();
    let mut v = Verdict { extra: staging_left, ..Default::default() };
    let mut seen = std::collections::HashSet::new();
    for g in got {
        if !seen.insert(g.path.as_str()) {
            v.extra += 1;
            continue;
        }
        match want.get(g.path.as_str()) {
            None => v.extra += 1,
            Some(e) if e.len != g.len || e.sha256 != g.sha256 => v.changed += 1,
            Some(_) => {
                v.files += 1;
                v.bytes += g.len;
            }
        }
    }
    v.missing = expected.iter().filter(|e| !seen.contains(e.path.as_str())).count();
    v
}

/// Reads every file under `dir` (relative paths, lengths, SHA-256). Folders are walked; a link, a
/// reparse point or anything that isn't a file or folder is an error, never followed. Names starting
/// with a dot (staging left behind) are counted apart; any other name a test can't make is an extra.
pub fn scan(dir: &Path, stop: &dyn Fn() -> bool) -> Result<(Vec<Entry>, usize), String> {
    let mut out = Vec::new();
    let mut staging = 0usize;
    let mut todo = vec![(dir.to_path_buf(), String::new(), 0usize)];
    while let Some((at, rel, depth)) = todo.pop() {
        let mut kids: Vec<_> = fs::read_dir(&at).map_err(|_| "The test folder couldn't be read.".to_string())?.collect::<Result<_, _>>().map_err(|_| "The test folder couldn't be read.".to_string())?;
        kids.sort_by_key(|k| k.file_name());
        for kid in kids {
            if stop() {
                return Err("Stopped.".into());
            }
            let name = kid.file_name().to_string_lossy().into_owned();
            let meta = fs::symlink_metadata(kid.path()).map_err(|_| "The test folder couldn't be read.".to_string())?;
            if is_link(&meta) {
                return Err("The test folder holds a link, which is never followed.".into());
            }
            let child = if rel.is_empty() { name.clone() } else { format!("{rel}/{name}") };
            if name.starts_with('.') {
                staging += 1;
                continue;
            }
            if meta.is_dir() {
                if depth >= 3 {
                    return Err("The test folder is deeper than a test makes.".into());
                }
                todo.push((kid.path(), child, depth + 1));
            } else if meta.is_file() {
                if out.len() >= 10_000 {
                    return Err("The test folder holds more files than a test makes.".into());
                }
                let (sha, len) = crate::fs_ops::sha256_file(&kid.path()).map_err(|_| "A test file couldn't be read.".to_string())?;
                out.push(Entry { path: child, len, sha256: sha });
            } else {
                return Err("The test folder holds something that isn't a file.".into());
            }
        }
    }
    out.sort();
    Ok((out, staging))
}

fn is_link(meta: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if meta.file_attributes() & 0x400 != 0 {
            return true;
        }
    }
    meta.file_type().is_symlink()
}

/// Removes a link or junction itself, never what it points to (B76-12). On Windows a link to a folder
/// (a directory symlink or a junction) is removed with `remove_dir`; `remove_file` refuses it there. On
/// Linux and macOS every symlink is removed with `remove_file`; `remove_dir` would fail with ENOTDIR.
/// Rust's `Metadata::is_dir()` is false for any link on Windows, so the folder bit is read directly.
fn remove_link(path: &Path, meta: &fs::Metadata) -> io::Result<()> {
    if cfg!(windows) && link_to_folder(meta) {
        fs::remove_dir(path)
    } else {
        fs::remove_file(path)
    }
}

#[cfg(windows)]
fn link_to_folder(meta: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
    meta.is_dir() || meta.file_attributes() & FILE_ATTRIBUTE_DIRECTORY != 0
}

#[cfg(not(windows))]
fn link_to_folder(meta: &fs::Metadata) -> bool {
    meta.is_dir()
}

// MARK: - Random payloads

/// Fills buffers with random, incompressible bytes (ChaCha20 keystream from a random key).
pub struct Noise {
    key: ring::aead::LessSafeKey,
    counter: u64,
}

impl Noise {
    pub fn new() -> io::Result<Noise> {
        let mut raw = [0u8; 32];
        crate::crypto::fill_random(&mut raw)?;
        let key = ring::aead::UnboundKey::new(&ring::aead::CHACHA20_POLY1305, &raw)
            .map_err(|_| io::Error::new(io::ErrorKind::Other, "random"))?;
        Ok(Noise { key: ring::aead::LessSafeKey::new(key), counter: 0 })
    }

    pub fn fill(&mut self, buf: &mut [u8]) {
        buf.fill(0);
        let mut nonce = [0u8; 12];
        nonce[4..].copy_from_slice(&self.counter.to_le_bytes());
        self.counter += 1;
        // The keystream XOR zeros; the tag is not needed.
        let _ = self.key.seal_in_place_separate_tag(ring::aead::Nonce::assume_unique_for_key(nonce), ring::aead::Aad::empty(), buf);
    }
}

/// Writes the payload of `spec` under `dir` (which must be empty) and returns its manifest.
pub fn generate(dir: &Path, spec: &Spec, stop: &dyn Fn() -> bool) -> Result<Vec<Entry>, String> {
    let mut noise = Noise::new().map_err(|_| "Random data couldn't be made.".to_string())?;
    let mut buf = vec![0u8; MIB as usize];
    let mut out = Vec::new();
    for (rel, len) in spec.layout() {
        let path = dir.join(rel.replace('/', std::path::MAIN_SEPARATOR_STR));
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent).map_err(|_| "The test folder couldn't be made.".to_string())?;
        }
        let mut f = fs::OpenOptions::new().write(true).create_new(true).open(&path).map_err(|_| "A test file couldn't be made.".to_string())?;
        let mut hash = Sha256::new();
        let mut left = len;
        while left > 0 {
            if stop() {
                return Err("Stopped.".into());
            }
            let n = left.min(buf.len() as u64) as usize;
            noise.fill(&mut buf[..n]);
            hash.update(&buf[..n]);
            f.write_all(&buf[..n]).map_err(|_| "A test file couldn't be written.".to_string())?;
            left -= n as u64;
        }
        f.sync_all().map_err(|_| "A test file couldn't be written.".to_string())?;
        out.push(Entry { path: rel, len, sha256: hash.finalize_hex() });
    }
    out.sort();
    Ok(out)
}

/// Free bytes on the drive that holds `dir`, when the system says.
pub fn free_space(dir: &Path) -> Option<u64> {
    #[cfg(windows)]
    {
        use std::os::windows::ffi::OsStrExt;
        #[link(name = "kernel32")]
        extern "system" {
            fn GetDiskFreeSpaceExW(root: *const u16, avail: *mut u64, total: *mut u64, free: *mut u64) -> i32;
        }
        let w: Vec<u16> = dir.as_os_str().encode_wide().chain(std::iter::once(0)).collect();
        let (mut avail, mut total, mut free) = (0u64, 0u64, 0u64);
        if unsafe { GetDiskFreeSpaceExW(w.as_ptr(), &mut avail, &mut total, &mut free) } != 0 {
            return Some(avail);
        }
        None
    }
    #[cfg(not(windows))]
    {
        let _ = dir;
        None
    }
}

/// Whether `bytes` more fit on the drive of `dir`, keeping [`KEEP_FREE`] free. Unknown: yes, within the
/// session limit.
pub fn room_for(dir: &Path, bytes: u64) -> bool {
    bytes <= MAX_SESSION_BYTES && free_space(dir).map_or(true, |free| free >= bytes.saturating_add(KEEP_FREE))
}

/// Removes a session folder: only a folder directly inside `base` whose name is a session id.
pub fn remove_session_dir(base: &Path, id: &str) -> io::Result<()> {
    if !valid_id(id) {
        return Err(io::Error::new(io::ErrorKind::InvalidInput, "not a session"));
    }
    let dir = base.join(id);
    match fs::symlink_metadata(&dir) {
        Ok(m) if is_link(&m) => remove_link(&dir, &m),
        // `remove_dir_all` doesn't follow links or junctions inside the folder.
        Ok(m) if m.is_dir() => fs::remove_dir_all(&dir),
        Ok(_) => fs::remove_file(&dir),
        Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

// MARK: - Payloads this PC sends

/// Test files this PC made to send, in their own folder beside the settings; removed when dropped.
pub struct Payload {
    pub spec: Spec,
    pub dir: PathBuf,
    pub manifest: Vec<Entry>,
    base: PathBuf,
}

impl Payload {
    /// Writes `spec`'s files under a new folder in `base` (see [`base`]). Refused when there isn't room.
    pub fn make(base: &Path, spec: Spec, stop: &dyn Fn() -> bool) -> Result<Payload, String> {
        let base = base.to_path_buf();
        fs::create_dir_all(&base).map_err(|_| "The test folder couldn't be made.".to_string())?;
        if !room_for(&base, spec.total()) {
            return Err("There isn't enough free space on this PC for the test.".into());
        }
        let id = new_id().map_err(|_| "Random data couldn't be made.".to_string())?;
        let dir = base.join(&id);
        fs::create_dir(&dir).map_err(|_| "The test folder couldn't be made.".to_string())?;
        // Dropped on failure, which removes what was written.
        let mut payload = Payload { spec, dir, manifest: Vec::new(), base };
        payload.manifest = generate(&payload.dir, &spec, stop)?;
        Ok(payload)
    }

    /// The top-level items to send.
    pub fn items(&self) -> Vec<PathBuf> {
        self.spec.top_items().iter().map(|n| self.dir.join(n)).collect()
    }
}

impl Drop for Payload {
    fn drop(&mut self) {
        if let Some(id) = self.dir.file_name().map(|n| n.to_string_lossy().into_owned()) {
            let _ = remove_session_dir(&self.base, &id);
        }
    }
}

/// The folder that holds every test folder on this PC.
pub fn base() -> Option<PathBuf> {
    sessions().base.clone()
}

// A diagnostic sample, separate from the transfer buffer budget.
#[cfg(windows)]
pub fn resources() -> (Option<usize>, bool) {
    #[repr(C)]
    struct Counters { size: u32, faults: u32, peak: usize, other: [usize; 7] }
    #[repr(C)]
    struct Status { size: u32, load: u32, total: u64, available: u64, other: [u64; 5] }
    #[link(name = "kernel32")]
    extern "system" {
        fn GetCurrentProcess() -> *mut std::ffi::c_void;
        fn K32GetProcessMemoryInfo(handle: *mut std::ffi::c_void, data: *mut Counters, size: u32) -> i32;
        fn GlobalMemoryStatusEx(data: *mut Status) -> i32;
    }
    let size = std::mem::size_of::<Counters>() as u32;
    let mut counters = Counters { size, faults: 0, peak: 0, other: [0; 7] };
    let mut status = Status { size: std::mem::size_of::<Status>() as u32, load: 0, total: 0, available: 0, other: [0; 5] };
    // Both calls fill caller-owned fixed Win32 structures. The process handle is borrowed.
    unsafe {
        let ok = K32GetProcessMemoryInfo(GetCurrentProcess(), &mut counters, size) != 0;
        let pressure = GlobalMemoryStatusEx(&mut status) != 0 && status.available < 256 * MIB;
        (ok.then_some(counters.peak), pressure)
    }
}
#[cfg(not(windows))]
pub fn resources() -> (Option<usize>, bool) { (None, false) }

// Under Testing only. A unique disposable file, one synchronized write, two reads
// without hashing, then one timed read with SHA-256. Never count this as a transfer.
pub fn storage_probe(base: &Path) -> io::Result<Value> {
    use std::io::{Read, Seek};
    static ACTIVE: Mutex<()> = Mutex::new(());
    let _gate = ACTIVE.try_lock().map_err(|_| io::Error::other("busy"))?;
    let size = 16 * MIB;
    if resources().1 || !room_for(base, size) { return Err(io::Error::other("capacity")); }
    let id = new_id()?;
    let dir = base.join(&id);
    fs::create_dir(&dir)?;
    let result = (|| {
        let mut file = fs::OpenOptions::new().read(true).write(true).create_new(true).open(dir.join("block"))?;
        let mut data = vec![0u8; MIB as usize];
        Noise::new()?.fill(&mut data);
        let mut expected = crate::crypto::Sha256::new();
        for _ in 0..16 { expected.update(&data); }
        let started = Instant::now();
        for _ in 0..16 { file.write_all(&data)?; }
        file.sync_all()?;
        let mut times = vec![started.elapsed().as_micros() as u64];
        let mut digest = crate::crypto::Sha256::new();
        for pass in 0..3 {
            if resources().1 { return Err(io::Error::other("pressure")); }
            file.rewind()?;
            let start = Instant::now();
            for _ in 0..16 {
                file.read_exact(&mut data)?;
                if pass == 2 { digest.update(&data); }
            }
            times.push(start.elapsed().as_micros() as u64);
        }
        if digest.finalize_hex() != expected.finalize_hex() { return Err(io::Error::other("mismatch")); }
        Ok(json!({"bytes":size,"times_us":times,"read_passes":3,"peak_working_set":resources().0}))
    })();
    remove_session_dir(base, &id)?;
    result
}

// MARK: - Sessions the iPhone opens on this PC

#[derive(Clone, Debug, PartialEq)]
pub enum State {
    /// The PC is writing the files the iPhone will receive.
    Preparing,
    /// Ready: for a send to this PC, an empty folder; for a receive, the files and their manifest.
    Ready(Option<Vec<Entry>>),
    Failed(String),
}

struct Session {
    /// The real path of the folder (`fs::canonicalize`), as the server's path checks need it.
    dir: PathBuf,
    /// Build 79 (NX079-08): the folder made for this test, by its drive and number there.
    identity: (u64, u64),
    /// Build 79 (NX079-08): who opened it (the iPhone's pairing). Another one's requests never reach it.
    owner: String,
    /// Build 79 (NX079-08): the uploads in pieces started in this test, ended when it closes.
    uploads: HashSet<String>,
    limit: u64,
    used: u64,
    touched: Instant,
    state: State,
    stop: Arc<AtomicBool>,
}

/// The test sessions iPhones opened on this PC.
pub struct Sessions {
    base: Option<PathBuf>,
    map: Mutex<HashMap<String, Session>>,
}

impl Sessions {
    /// No folder: every open is refused.
    pub fn none() -> Sessions {
        Sessions { base: None, map: Mutex::new(HashMap::new()) }
    }

    /// Sessions under `dir/bench`; whatever an earlier run left there is removed now.
    pub fn at(dir: &Path) -> Sessions {
        let base = dir.join(DIR_NAME);
        if let Ok(list) = fs::read_dir(&base) {
            for e in list.flatten() {
                let name = e.file_name().to_string_lossy().into_owned();
                if valid_id(&name) {
                    let _ = remove_session_dir(&base, &name);
                }
            }
        }
        Sessions { base: Some(base), map: Mutex::new(HashMap::new()) }
    }

    fn expire(&self, map: &mut HashMap<String, Session>) {
        let Some(base) = &self.base else { return };
        let old: Vec<String> = map.iter().filter(|(_, s)| s.touched.elapsed() > SESSION_IDLE).map(|(k, _)| k.clone()).collect();
        for id in old {
            if let Some(s) = map.remove(&id) {
                s.stop.store(true, Ordering::Relaxed);
            }
            let _ = remove_session_dir(base, &id);
        }
    }

    /// A session opened by nobody in particular, for tests.
    #[cfg(test)]
    pub fn open(&self, receive: Option<Spec>, bytes: u64) -> Result<(String, State), String> {
        self.open_for("", receive, bytes)
    }

    /// Opens a session. `receive`: the PC writes `spec`'s payload for the iPhone to download; otherwise
    /// an empty folder for up to `bytes` that the iPhone uploads into. `owner` says whose it is.
    pub fn open_for(&self, owner: &str, receive: Option<Spec>, bytes: u64) -> Result<(String, State), String> {
        let base = self.base.as_ref().ok_or("Tests aren't available on this PC.")?;
        let limit = receive.map(|s| s.total()).unwrap_or(bytes);
        if limit == 0 || limit > MAX_SESSION_BYTES {
            return Err("The test is larger than a test may be.".into());
        }
        let mut map = self.map.lock().unwrap_or_else(|p| p.into_inner());
        self.expire(&mut map);
        if map.len() >= MAX_SESSIONS {
            return Err("Another test is running on this PC.".into());
        }
        fs::create_dir_all(base).map_err(|_| "The test folder couldn't be made.".to_string())?;
        if !room_for(base, limit) {
            return Err("There isn't enough free space on this PC for the test.".into());
        }
        let id = new_id().map_err(|_| "Random data couldn't be made.".to_string())?;
        let made = base.join(&id);
        fs::create_dir(&made).map_err(|_| "The test folder couldn't be made.".to_string())?;
        // Build 79 (NX079-08): the folder's real path and identity, or no test at all. Never the path it was
        // made with: on Windows that one doesn't match what the server's checks compare it to.
        let placed = fs::canonicalize(&made).ok().and_then(|d| crate::file_id::folder_identity(&d).map(|i| (d, i)));
        let Some((dir, identity)) = placed else {
            let _ = remove_session_dir(base, &id);
            return Err("The test folder couldn't be checked.".into());
        };
        let stop = Arc::new(AtomicBool::new(false));
        let state = if receive.is_some() { State::Preparing } else { State::Ready(None) };
        map.insert(id.clone(), Session {
            dir: dir.clone(), identity, owner: owner.to_string(), uploads: HashSet::new(),
            limit, used: 0, touched: Instant::now(), state: state.clone(), stop: stop.clone(),
        });
        drop(map);
        if let Some(spec) = receive {
            let me: &'static Sessions = sessions();
            let same = std::ptr::eq(me, self);
            let id2 = id.clone();
            let work = move |sessions: &Sessions| {
                let made = generate(&dir, &spec, &|| stop.load(Ordering::Relaxed) || resources().1);
                let mut map = sessions.map.lock().unwrap_or_else(|p| p.into_inner());
                if let Some(s) = map.get_mut(&id2) {
                    s.state = match made { Ok(m) => State::Ready(Some(m)), Err(e) => State::Failed(e) };
                    s.touched = Instant::now();
                }
            };
            if same {
                std::thread::spawn(move || work(sessions()));
            } else {
                work(self);
            }
        }
        let state = self.state(&id).unwrap_or(State::Failed("Closed.".into()));
        Ok((id, state))
    }

    pub fn state(&self, id: &str) -> Option<State> {
        let mut map = self.map.lock().unwrap_or_else(|p| p.into_inner());
        let s = map.get_mut(id)?;
        s.touched = Instant::now();
        Some(s.state.clone())
    }

    /// Build 79 (NX079-08): the session `id` is open and `owner` opened it.
    pub fn belongs(&self, id: &str, owner: &str) -> bool {
        self.map.lock().unwrap_or_else(|p| p.into_inner()).get(id).is_some_and(|s| s.owner == owner)
    }

    /// Build 79 (NX079-08): notes an upload in pieces started in this test.
    pub fn note_upload(&self, id: &str, upload: &str) {
        if let Some(s) = self.map.lock().unwrap_or_else(|p| p.into_inner()).get_mut(id) {
            s.uploads.insert(upload.to_string());
        }
    }

    /// Build 79 (NX079-08): `upload` was started in this test, so a test request may go on with it. The
    /// uploads into the shared folder are out of a test's reach.
    pub fn owns_upload(&self, id: &str, upload: &str) -> bool {
        self.map.lock().unwrap_or_else(|p| p.into_inner()).get(id).is_some_and(|s| s.uploads.contains(upload))
    }

    /// Build 79 (NX079-08): the uploads started in this test.
    pub fn uploads(&self, id: &str) -> Vec<String> {
        self.map.lock().unwrap_or_else(|p| p.into_inner()).get(id).map(|s| s.uploads.iter().cloned().collect()).unwrap_or_default()
    }

    /// The folder a request with `X-NX-Bench: id` is served from, while the session is ready and the folder
    /// there is still the one made for it.
    pub fn root(&self, id: &str) -> Option<PathBuf> {
        if !valid_id(id) {
            return None;
        }
        let mut map = self.map.lock().unwrap_or_else(|p| p.into_inner());
        let s = map.get_mut(id)?;
        if !matches!(s.state, State::Ready(_)) || crate::file_id::folder_identity(&s.dir) != Some(s.identity) {
            return None;
        }
        s.touched = Instant::now();
        Some(s.dir.clone())
    }

    /// Counts an upload of `bytes` into the session; refused past its limit or the drive's free space.
    pub fn reserve(&self, id: &str, bytes: u64) -> bool {
        let mut map = self.map.lock().unwrap_or_else(|p| p.into_inner());
        let Some(s) = map.get_mut(id) else { return false };
        if s.used.saturating_add(bytes) > s.limit || !room_for(&s.dir, bytes) {
            return false;
        }
        s.used += bytes;
        true
    }

    /// The files in the session's folder now (or in `sub`, a folder the test made).
    pub fn scan(&self, id: &str, sub: Option<&str>) -> Result<(Vec<Entry>, usize), String> {
        let dir = self.root(id).ok_or("This test isn't open on the PC.")?;
        let dir = match sub {
            Some(s) if valid_rel(s) => dir.join(s.replace('/', std::path::MAIN_SEPARATOR_STR)),
            Some(_) => return Err("That isn't a test folder.".into()),
            None => dir,
        };
        let stop = self.map.lock().unwrap_or_else(|p| p.into_inner()).get(id).map(|s| s.stop.clone()).ok_or("Closed.")?;
        scan(&dir, &|| stop.load(Ordering::Relaxed) || resources().1)
    }

    /// Empties the session's folder, so the next trial starts clean.
    pub fn clear(&self, id: &str) -> Result<(), String> {
        let dir = self.root(id).ok_or("This test isn't open on the PC.")?;
        for e in fs::read_dir(&dir).map_err(|_| "The test folder couldn't be read.".to_string())?.flatten() {
            let m = fs::symlink_metadata(e.path()).map_err(|_| "The test folder couldn't be read.".to_string())?;
            let r = if is_link(&m) { remove_link(&e.path(), &m) } else if m.is_dir() { fs::remove_dir_all(e.path()) } else { fs::remove_file(e.path()) };
            r.map_err(|_| "A test file couldn't be removed.".to_string())?;
        }
        if let Some(s) = self.map.lock().unwrap_or_else(|p| p.into_inner()).get_mut(id) {
            s.used = 0;
            s.uploads.clear();
        }
        Ok(())
    }

    /// Closes the session and removes its folder. None: no such session. Some(false): something is still
    /// there (a file in use, or another folder in its place); a start of the Companion removes what is ours.
    pub fn close(&self, id: &str) -> Option<bool> {
        let base = self.base.as_ref()?;
        let had = self.map.lock().unwrap_or_else(|p| p.into_inner()).remove(id)?;
        had.stop.store(true, Ordering::Relaxed);
        match crate::file_id::folder_identity(&had.dir) {
            Some(now) if now == had.identity => Some(remove_session_dir(base, id).is_ok()),
            // Not the folder made for this test: never removed.
            Some(_) => Some(false),
            None => Some(fs::symlink_metadata(&had.dir).is_err()),
        }
    }

    pub fn state_json(state: &State) -> Value {
        match state {
            State::Preparing => json!({"state": "preparing"}),
            State::Ready(None) => json!({"state": "ready"}),
            State::Ready(Some(m)) => json!({"state": "ready", "manifest": manifest_json(m)}),
            State::Failed(why) => json!({"state": "failed", "error": why}),
        }
    }
}

static SESSIONS: std::sync::OnceLock<Sessions> = std::sync::OnceLock::new();

/// Set once at start; until then (and in tests) no session can be opened.
pub fn init(dir: &Path) {
    let _ = SESSIONS.set(Sessions::at(dir));
}


#[cfg(not(test))]
pub fn sessions() -> &'static Sessions {
    SESSIONS.get_or_init(Sessions::none)
}

/// In tests every caller shares one throwaway folder, whichever test asks first.
#[cfg(test)]
pub fn sessions() -> &'static Sessions {
    SESSIONS.get_or_init(|| {
        let dir = std::env::temp_dir().join(format!("nx-bench-tests-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        Sessions::at(&dir)
    })
}

/// Reads a whole small file, for tests.
#[cfg(test)]
fn read_all(p: &Path) -> Vec<u8> {
    use std::io::Read;
    let mut v = Vec::new();
    fs::File::open(p).unwrap().read_to_end(&mut v).unwrap();
    v
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("nx-bench-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn b77_verified_action_fields_survive_sanitized_export() {
        let record = crate::nxlog::export_line("trial_action_verified", &"a".repeat(32),
            json!({"elapsed_ms":100,"bytes":42,"peak_working_set":123,"memory_pressure":false})).unwrap();
        let v: Value = serde_json::from_str(&record).unwrap();
        assert_eq!(v["data"]["elapsed_ms"], 100);
        assert_eq!(v["data"]["peak_working_set"], 123);
        assert_eq!(v["data"]["memory_pressure"], false);
        #[cfg(windows)]
        assert!(resources().0.unwrap() > 0);
    }

    #[test]
    fn b77_storage_checks_three_read_passes_and_cleans_up() {
        let base = tmp("isolate");
        let report = storage_probe(&base).unwrap();
        assert_eq!(report["read_passes"], 3);
        assert_eq!(report["times_us"].as_array().unwrap().len(), 4);
        assert_eq!(fs::read_dir(&base).unwrap().count(), 0);
        fs::remove_dir(base).unwrap();
    }

    #[test]
    fn workloads_match_the_plan() {
        let capacity = spec("capacity_batch").unwrap();
        assert_eq!((capacity.files, capacity.each, capacity.total()), (8, 64 * MIB, 512 * MIB));
        let full_small = spec("full_small").unwrap();
        assert_eq!((full_small.files, full_small.each, full_small.folders), (500, 128 * KIB, 10));
        assert_eq!(spec("full_one").unwrap().total(), 4 * GIB);
        let layout = full_small.layout();
        assert_eq!(layout.len(), 500);
        assert!(layout.iter().all(|(p, _)| valid_rel(p)));
        let dirs: std::collections::HashSet<_> = layout.iter().map(|(p, _)| p.split('/').next().unwrap().to_string()).collect();
        assert_eq!(dirs.len(), 10);
        assert_eq!(full_small.top_items().len(), 10);
        assert_eq!(spec("screen_one").unwrap().top_items(), vec!["f0000.bin".to_string()]);
        assert_eq!(confirm_for(&spec("screen_batch").unwrap()).id, "confirm_batch");
        // Every batch that can choose a piece size has files of at least two 4 MiB pieces. Build 80: the slow-link
        // batches of Auto optimize keep their files small on purpose (NX080-06 c).
        for s in SPECS.iter().filter(|s| s.stage != Stage::Full && s.files > 1 && !optimize_only(s.id)) {
            assert!(s.each >= 8 * MIB, "{}", s.id);
        }
        // Build 80 (NX080-06 c): the speed check and the small sizes, as planned, and only for Auto optimize.
        let size = |id: &str| { let s = spec(id).unwrap(); (s.files, s.each, s.folders) };
        assert_eq!(size("speed_check"), (1, 16 * MIB, 0));
        assert_eq!(size("small_one"), (1, 32 * MIB, 0));
        assert_eq!(size("small_batch"), (8, 4 * MIB, 2));
        assert_eq!(size("small_confirm_one"), (1, 64 * MIB, 0));
        assert_eq!(size("small_confirm_batch"), (16, 4 * MIB, 2));
        for id in ["speed_check", "small_one", "small_batch", "small_confirm_one", "small_confirm_batch"] {
            assert!(optimize_only(id) && crate::usb_bridge::workload_word_for_tests(id) == id, "{id}");
        }
        for s in SPECS.iter().filter(|s| !optimize_only(s.id)) {
            assert!(!s.id.starts_with("small_"));
        }
        assert_eq!(optimize_specs(crate::tuning::Workload::Batch, crate::optimize::Sizes::Small).1.id, "small_confirm_batch");
        assert_eq!(optimize_specs(crate::tuning::Workload::One, crate::optimize::Sizes::Normal).0.id, "screen_one");
    }

    #[test]
    fn payloads_are_random_and_match_their_manifest() {
        let d = tmp("gen");
        let spec = Spec { id: "t", title: "t", stage: Stage::Screen, files: 3, each: MIB + 7, folders: 2 };
        let m = generate(&d, &spec, &|| false).unwrap();
        assert_eq!(m.len(), 3);
        let (got, staging) = scan(&d, &|| false).unwrap();
        assert_eq!(staging, 0);
        assert_eq!(got, m);
        assert!(verify(&m, &got, 0).ok());
        // Incompressible: two files differ, and bytes look random.
        let a = read_all(&d.join("d00").join("f0000.bin"));
        let b = read_all(&d.join("d01").join("f0001.bin"));
        assert_ne!(a, b);
        let zeros = a.iter().filter(|&&x| x == 0).count();
        assert!(zeros < a.len() / 100, "{zeros}");
        let _ = fs::remove_dir_all(&d);
    }

    #[test]
    fn a_copy_is_checked_for_exactly_its_files() {
        let e = |p: &str, len: u64, c: char| Entry { path: p.into(), len, sha256: c.to_string().repeat(64) };
        let want = vec![e("a.bin", 5, 'a'), e("d00/b.bin", 6, 'b')];
        assert!(verify(&want, &want, 0).ok());
        // An extra file, even with a good copy, fails.
        let mut more = want.clone();
        more.push(e("duplicate.bin", 5, 'a'));
        let v = verify(&want, &more, 0);
        assert_eq!((v.ok(), v.extra, v.files), (false, 1, 2));
        // A missing, a changed and a short file fail.
        assert_eq!(verify(&want, &want[..1], 0).missing, 1);
        assert_eq!(verify(&want, &[e("a.bin", 5, 'c'), want[1].clone()], 0).changed, 1);
        assert_eq!(verify(&want, &[e("a.bin", 4, 'a'), want[1].clone()], 0).changed, 1);
        // Staging left behind counts as extra.
        assert!(!verify(&want, &want, 1).ok());
        // A manifest that repeats a path or holds a bad path is refused.
        assert!(manifest_from_json(&json!([want[0].to_json(), want[0].to_json()])).is_none());
        assert!(manifest_from_json(&json!([{"path":"../x","len":1,"sha256":"a".repeat(64)}])).is_none());
        assert!(manifest_from_json(&json!([{"path":".NX-up","len":1,"sha256":"a".repeat(64)}])).is_none());
        assert!(manifest_from_json(&json!([{"path":"C:/x","len":1,"sha256":"a".repeat(64)}])).is_none());
    }

    #[cfg(unix)]
    #[test]
    fn a_link_in_a_test_folder_fails_and_is_never_followed() {
        let d = tmp("link");
        let outside = tmp("outside");
        fs::write(outside.join("keep.txt"), b"user file").unwrap();
        std::os::unix::fs::symlink(&outside, d.join("x")).unwrap();
        assert!(scan(&d, &|| false).is_err());
        // Removing the session folder removes the link, not what it points to.
        let base = tmp("base");
        let id = "0123456789abcdef0123456789abcdef";
        fs::create_dir(base.join(id)).unwrap();
        std::os::unix::fs::symlink(&outside, base.join(id).join("x")).unwrap();
        remove_session_dir(&base, id).unwrap();
        assert!(outside.join("keep.txt").exists());
        assert!(!base.join(id).exists());
        assert!(remove_session_dir(&base, "../x").is_err());
        for p in [&d, &outside, &base] {
            let _ = fs::remove_dir_all(p);
        }
    }

    #[cfg(unix)]
    #[test]
    fn b76_12_a_session_folder_that_is_a_link_is_removed_as_a_link() {
        // POSIX: a symlink to a folder is removed with remove_file; the folder it points to stays whole.
        let base = tmp("linkbase");
        let outside = tmp("linkoutside");
        fs::write(outside.join("keep.txt"), b"user file").unwrap();
        let id = "fedcba9876543210fedcba9876543210";
        std::os::unix::fs::symlink(&outside, base.join(id)).unwrap();
        remove_session_dir(&base, id).unwrap();
        assert!(fs::symlink_metadata(base.join(id)).is_err(), "the link is gone");
        assert!(outside.join("keep.txt").exists(), "what it pointed to is untouched");
        let m = fs::symlink_metadata(&outside).unwrap();
        assert!(!is_link(&m));
        for p in [&base, &outside] {
            let _ = fs::remove_dir_all(p);
        }
    }

    #[cfg(windows)]
    #[test]
    fn b76_12_a_junction_is_removed_as_a_link_on_windows() {
        // Windows: a junction to a folder is removed with remove_dir; the folder it points to stays whole.
        let base = tmp("junctionbase");
        let outside = tmp("junctionoutside");
        fs::write(outside.join("keep.txt"), b"user file").unwrap();
        let id = "fedcba9876543210fedcba9876543210";
        let made = std::process::Command::new("cmd").args(["/C", "mklink", "/J"]).arg(base.join(id)).arg(&outside)
            .stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).status();
        assert!(made.map(|s| s.success()).unwrap_or(false), "mklink /J needs no special rights");
        let m = fs::symlink_metadata(base.join(id)).unwrap();
        assert!(is_link(&m) && link_to_folder(&m));
        remove_session_dir(&base, id).unwrap();
        assert!(fs::symlink_metadata(base.join(id)).is_err(), "the junction is gone");
        assert!(outside.join("keep.txt").exists(), "what it pointed to is untouched");
        for p in [&base, &outside] {
            let _ = fs::remove_dir_all(p);
        }
    }

    #[test]
    fn sessions_are_app_owned_bounded_and_cleaned() {
        let dir = tmp("sessions");
        // A folder left by a crash is removed at start; other things there are left alone.
        let left = dir.join(DIR_NAME).join("0123456789abcdef0123456789abcdef");
        fs::create_dir_all(&left).unwrap();
        fs::write(dir.join(DIR_NAME).join("note.txt"), b"x").unwrap();
        let s = Sessions::at(&dir);
        assert!(!left.exists());
        assert!(dir.join(DIR_NAME).join("note.txt").exists());
        // An upload session: an empty folder and a byte limit.
        let (id, state) = s.open(None, 10 * MIB).unwrap();
        assert_eq!(state, State::Ready(None));
        assert!(valid_id(&id));
        let root = s.root(&id).unwrap();
        // NX079-08: served by its real path, which on Windows isn't spelled like the one it was opened with.
        assert!(root.starts_with(fs::canonicalize(dir.join(DIR_NAME)).unwrap()));
        assert!(s.reserve(&id, 6 * MIB));
        assert!(!s.reserve(&id, 6 * MIB), "past its limit");
        assert!(s.root("0123456789abcdef0123456789abcdef").is_none());
        assert!(s.root("../../etc").is_none());
        // A receive session writes its files and their manifest.
        let small = Spec { id: "t", title: "t", stage: Stage::Screen, files: 2, each: 1000, folders: 0 };
        let (rid, state) = s.open(Some(small), 0).unwrap();
        let State::Ready(Some(m)) = state else { panic!("{state:?}") };
        assert_eq!(m.len(), 2);
        let (got, _) = s.scan(&rid, None).unwrap();
        assert!(verify(&m, &got, 0).ok());
        // At most two at once.
        assert!(s.open(None, MIB).is_err());
        // Clear empties the folder; close removes it.
        s.clear(&rid).unwrap();
        assert!(s.scan(&rid, None).unwrap().0.is_empty());
        assert_eq!((s.close(&rid), s.close(&id), s.close(&id)), (Some(true), Some(true), None));
        assert!(!root.exists() && s.root(&id).is_none());
        // Too large is refused before anything is written.
        assert!(s.open(None, MAX_SESSION_BYTES + 1).is_err());
        assert!(Sessions::none().open(None, MIB).is_err());
        let _ = fs::remove_dir_all(&dir);
    }

    /// NX079-08: the folder is served by its real path, so what is made inside it is found again, and
    /// only while it is the folder this session made.
    #[test]
    fn b79_a_session_uses_its_real_folder_and_nothing_put_in_its_place() {
        let dir = tmp("identity");
        let s = Sessions::at(&dir);
        let (id, _) = s.open_for("phone-a", None, MIB).unwrap();
        let root = s.root(&id).unwrap();
        assert_eq!(root, fs::canonicalize(dir.join(DIR_NAME).join(&id)).unwrap());
        crate::fs_ops::create_dir(&root, "/t1").unwrap();
        assert_eq!(crate::fs_ops::resolve_jailed_path(&root, "/t1/f.bin").unwrap().1, root.join("t1").join("f.bin"));

        // Only the one who opened it, and only the uploads started in it.
        assert!(s.belongs(&id, "phone-a") && !s.belongs(&id, "phone-b") && !s.belongs(&id, ""));
        s.note_upload(&id, "up1");
        assert!(s.owns_upload(&id, "up1") && !s.owns_upload(&id, "other"));

        // Another folder in its place is neither served nor removed.
        let made = dir.join(DIR_NAME).join(&id);
        fs::rename(&made, dir.join("moved")).unwrap();
        fs::create_dir(&made).unwrap();
        fs::write(made.join("not-ours.txt"), b"x").unwrap();
        assert!(s.root(&id).is_none() && s.clear(&id).is_err());
        assert_eq!(s.close(&id), Some(false));
        assert!(made.join("not-ours.txt").exists());

        // A folder that went away by itself is clean.
        let (id, _) = s.open_for("phone-a", None, MIB).unwrap();
        fs::remove_dir_all(dir.join(DIR_NAME).join(&id)).unwrap();
        assert_eq!(s.close(&id), Some(true));
        let _ = fs::remove_dir_all(&dir);
    }

    /// NX079-08: the fault Build 78 had on Windows, on any system: a test folder reached through a path that
    /// isn't its real one. Everything inside it works; links and ways out are still refused.
    #[cfg(unix)]
    #[test]
    fn b79_a_test_folder_behind_a_link_works_like_any_other() {
        let real = tmp("behind");
        let alias = std::env::temp_dir().join(format!("nx-bench-alias-{}", std::process::id()));
        let _ = fs::remove_file(&alias);
        std::os::unix::fs::symlink(&real, &alias).unwrap();
        let s = Sessions::at(&alias);
        let (id, _) = s.open(None, 10 * MIB).unwrap();
        let root = s.root(&id).unwrap();
        crate::fs_ops::create_dir(&root, "/t1").unwrap();
        crate::fs_ops::create_dir(&root, "/t1/d00").unwrap();
        let up = crate::fs_ops::UploadManager::new();
        let one = up.init_upload(&root, "/t1/d00/f.bin", 3, false).unwrap();
        up.write_chunk(&one, 0, 3, |sink| { sink(b"abc")?; Ok(3) }).unwrap();
        up.commit_upload(&one, None).unwrap();
        assert_eq!(crate::fs_ops::stat_entry(&root, "/t1/d00/f.bin").unwrap().size, 3);
        assert_eq!(crate::fs_ops::list_directory(&root, "/t1/d00").unwrap().len(), 1);
        assert_eq!(s.scan(&id, Some("t1")).unwrap().0.len(), 1);
        std::os::unix::fs::symlink("/etc", root.join("out")).unwrap();
        for bad in ["/out/passwd", "/../x", "/t1/../../x"] {
            assert!(crate::fs_ops::resolve_jailed_path(&root, bad).is_err(), "{bad}");
        }
        assert_eq!(s.close(&id), Some(true));
        let _ = fs::remove_file(&alias);
        let _ = fs::remove_dir_all(&real);
    }
}
