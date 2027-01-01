//! Root-jailed filesystem operations, atomic staging, parallel chunked upload manager,
//! recursive measurement, and server-side search.

use std::collections::{HashMap, VecDeque};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::{Component, Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::crypto::{generate_hex_id, Sha256};
use crate::file_id::Finished;
use crate::road::Road;

/// The bytes that arrived aren't the ones that were sent.
pub const SHA_MISMATCH: &str = "SHA-256 checksum mismatch on upload commit.";

pub const DEFAULT_UPLOAD_CHUNK_SIZE: usize = 4 * 1024 * 1024;
pub const MAX_UPLOAD_SESSIONS: usize = 64;
const STALE_UPLOAD_TTL: Duration = Duration::from_secs(3600);
/// Build 76 review (B76-03): why a commit or a download stopped after the sender's access was withdrawn.
pub const WITHDRAWN: &str = "This iPhone's access to the PC was withdrawn. Nothing was published.";
/// Build 87: what a device may do in this folder was changed in the Companion while something ran.
pub const NARROWED: &str = "What this device may do in this folder was changed on the PC, so this stopped. Nothing was changed there, and the original stays.";
/// Asked again and again while something runs: None while it may go on, otherwise what is said.
pub type Goes<'a> = &'a dyn Fn() -> Option<&'static str>;

#[derive(Debug, Clone)]
pub struct FsEntry {
    pub name: String,
    pub rel_path: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: Option<SystemTime>,
}

#[derive(Debug, Clone)]
pub struct SearchHit {
    pub name: String,
    pub parent_rel: String,
    pub is_dir: bool,
    pub size: u64,
    pub modified: Option<SystemTime>,
}

#[derive(Debug, Clone)]
pub struct DirMeasure {
    pub bytes: u64,
    pub files: u64,
    pub folders: u64,
    pub complete: bool,
}

impl Default for DirMeasure {
    fn default() -> Self {
        Self {
            bytes: 0,
            files: 0,
            folders: 0,
            complete: true,
        }
    }
}

/// Build 85: the line in the Companion's code that made an error. Never a path of this PC.
pub type Place = &'static std::panic::Location<'static>;

/// Build 85: the words of an error, with the place in the code that made it and Windows' number if there is one.
#[derive(Clone, Debug)]
pub struct Said {
    pub text: String,
    pub os: Option<i32>,
    pub at: Place,
}

/// Build 85: words made by hand. Every such error goes through here, so each one knows its line.
#[track_caller]
pub fn said(text: impl Into<String>) -> Said {
    Said { text: text.into(), os: None, at: std::panic::Location::caller() }
}

impl std::ops::Deref for Said {
    type Target = str;
    fn deref(&self) -> &str {
        &self.text
    }
}

/// Build 85: an error that Windows or a library made, with the place in the code that met it.
#[derive(Debug)]
pub struct Met {
    pub error: io::Error,
    pub at: Place,
}

#[track_caller]
pub fn met(error: io::Error) -> Met {
    Met { error, at: std::panic::Location::caller() }
}

impl std::ops::Deref for Met {
    type Target = io::Error;
    fn deref(&self) -> &io::Error {
        &self.error
    }
}

#[derive(Debug)]
pub enum FsError {
    Forbidden(Said),
    NotFound(Said),
    Conflict(Said),
    BadRequest(Said),
    /// A destination revision the client pinned no longer matches (HTTP 412).
    PreconditionFailed(Said),
    /// The destination of a chunked upload changed before commit (HTTP 409, kept for older apps).
    DestinationChanged(Said),
    /// Build 83 (section 5, rule 5): request body ended early while reading from the network (HTTP 500 unchanged, logged as `body_ended`).
    BodyEnded(Met),
    /// Build 83 (section 5, rule 5): reading request body timed out (HTTP 500 unchanged, logged as `timed_out`).
    TimedOut(Met),
    /// Build 83 (section 5, rule 5): disk seek/write error on the PC (HTTP 500 unchanged, logged as `disk`).
    DiskIo(Met),
    /// Build 84: a program on the PC has the item open, so nothing has moved. A clear no (HTTP 409), logged as `in_use`.
    InUse(Met),
    Io(Met),
}

impl From<io::Error> for FsError {
    /// Build 85: `#[track_caller]`, so each `?` gives its own file and line.
    #[track_caller]
    fn from(e: io::Error) -> Self {
        let words = |e: &io::Error, at| Said { text: e.to_string(), os: e.raw_os_error(), at };
        let at = std::panic::Location::caller();
        match e.kind() {
            io::ErrorKind::NotFound => FsError::NotFound(words(&e, at)),
            io::ErrorKind::AlreadyExists => FsError::Conflict(words(&e, at)),
            io::ErrorKind::PermissionDenied => FsError::Forbidden(words(&e, at)),
            _ => FsError::Io(Met { error: e, at }),
        }
    }
}

impl FsError {
    /// Build 84: Windows' errors 32 and 33 after one step, a single rename or the deletion of a single file. Nothing has changed then.
    fn of_one_step(self) -> Self {
        match self {
            FsError::Io(e) if cfg!(windows) && matches!(e.raw_os_error(), Some(32 | 33)) => FsError::InUse(e),
            other => other,
        }
    }

    /// Build 79 (NX079-03): why, as one fixed word for the log. Never the message, which can come from
    /// Windows and name a file.
    pub fn reason(&self) -> &'static str {
        match self {
            FsError::Forbidden(m) => match &**m {
                "Path escapes shared root." | "Resolved path escapes shared root." | "Path traversal is not allowed." => "outside_root",
                "Symbolic links are not accessible over WebDAV." | "Symbolic links are unsupported." => "link",
                "Invalid path characters." | "Control characters in path." | "Invalid Windows filename character."
                | "Invalid path segment." => "name",
                WITHDRAWN => "access_withdrawn",
                NARROWED => "rule_changed",
                OLD_OPEN => "old_open",
                OLD_WRITE_PROTECTED => "old_write_protected",
                "Cannot delete shared root." | "Cannot move the shared root." | "Cannot copy the shared root." => "root_itself",
                _ => "refused_by_system",
            },
            FsError::NotFound(_) => "not_found",
            FsError::Conflict(_) => "conflict",
            FsError::BadRequest(m) if &**m == SHA_MISMATCH => "checksum_mismatch",
            FsError::BadRequest(_) => "bad_request",
            FsError::PreconditionFailed(_) => "revision_changed",
            FsError::DestinationChanged(_) => "destination_changed",
            FsError::BodyEnded(_) => "body_ended",
            FsError::TimedOut(_) => "timed_out",
            FsError::DiskIo(_) => "disk",
            FsError::InUse(_) => "in_use",
            FsError::Io(_) => "io",
        }
    }

    /// Build 85: where in the code the error began.
    pub fn place(&self) -> Place {
        match self {
            FsError::Forbidden(m) | FsError::NotFound(m) | FsError::Conflict(m) | FsError::BadRequest(m)
            | FsError::PreconditionFailed(m) | FsError::DestinationChanged(m) => m.at,
            FsError::BodyEnded(e) | FsError::TimedOut(e) | FsError::DiskIo(e) | FsError::InUse(e) | FsError::Io(e) => e.at,
        }
    }

    /// Windows' own number, also of the errors that became words.
    pub fn os(&self) -> Option<i32> {
        match self {
            FsError::Forbidden(m) | FsError::NotFound(m) | FsError::Conflict(m) | FsError::BadRequest(m)
            | FsError::PreconditionFailed(m) | FsError::DestinationChanged(m) => m.os,
            FsError::BodyEnded(e) | FsError::TimedOut(e) | FsError::DiskIo(e) | FsError::InUse(e) | FsError::Io(e) => e.raw_os_error(),
        }
    }
}

impl std::fmt::Display for FsError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            FsError::Forbidden(m)
            | FsError::NotFound(m)
            | FsError::Conflict(m)
            | FsError::BadRequest(m)
            | FsError::PreconditionFailed(m)
            | FsError::DestinationChanged(m) => f.write_str(m),
            FsError::InUse(_) => f.write_str("A program on the PC has it open."),
            FsError::BodyEnded(e) | FsError::TimedOut(e) | FsError::DiskIo(e) | FsError::Io(e) => write!(f, "{}", e.error),
        }
    }
}

/// Normalizes a logical WebDAV/API path (e.g. `"/Docs//Notes/"` -> `"/Docs/Notes"`).
/// Rejects path traversal (`..`), NUL bytes, backslashes, or control characters.
pub fn normalize_logical_path(raw: &str) -> Result<String, FsError> {
    if raw.contains('\0') || raw.contains('\\') {
        return Err(FsError::Forbidden(said("Invalid path characters.")));
    }
    let mut segments: Vec<&str> = Vec::new();
    for seg in raw.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." {
            return Err(FsError::Forbidden(said("Path traversal is not allowed.")));
        }
        if seg.chars().any(|c| (c as u32) < 0x20) {
            return Err(FsError::Forbidden(said("Control characters in path.")));
        }
        segments.push(seg);
    }
    if segments.is_empty() {
        Ok("/".to_string())
    } else {
        Ok(format!("/{}", segments.join("/")))
    }
}

/// Resolves a logical path strictly inside `canonical_root`, verifying that no existing
/// ancestor or target escapes the root via symlinks/junctions.
pub fn resolve_jailed_path(canonical_root: &Path, logical: &str) -> Result<(String, PathBuf), FsError> {
    let norm = normalize_logical_path(logical)?;
    let mut current = canonical_root.to_path_buf();
    if norm == "/" {
        return Ok((norm, current));
    }
    let parts: Vec<&str> = norm[1..].split('/').collect();
    for (idx, seg) in parts.iter().enumerate() {
        if seg.contains(':') && cfg!(windows) {
            return Err(FsError::Forbidden(said("Invalid Windows filename character.")));
        }
        let candidate = current.join(seg);
        match fs::symlink_metadata(&candidate) {
            Ok(meta) => {
                if meta.file_type().is_symlink() {
                    return Err(FsError::Forbidden(said("Symbolic links are not accessible over WebDAV.")));
                }
                let canon = fs::canonicalize(&candidate)?;
                if !canon.starts_with(canonical_root) {
                    return Err(FsError::Forbidden(said("Path escapes shared root.")));
                }
                current = canon;
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                // Remaining segments do not exist yet (e.g. MKCOL, PUT, MOVE destination).
                // Ensure the existing parent is inside canonical_root and append remaining safe names.
                for rest in &parts[idx..] {
                    if rest.contains(':') && cfg!(windows) {
                        return Err(FsError::Forbidden(said("Invalid Windows filename character.")));
                    }
                    let mut comps = Path::new(rest).components();
                    match (comps.next(), comps.next()) {
                        (Some(Component::Normal(_)), None) => current.push(rest),
                        _ => return Err(FsError::Forbidden(said("Invalid path segment."))),
                    }
                }
                break;
            }
            Err(e) => return Err(FsError::from(e)),
        }
    }
    if !current.starts_with(canonical_root) {
        return Err(FsError::Forbidden(said("Resolved path escapes shared root.")));
    }
    Ok((norm, current))
}

pub fn list_directory(canonical_root: &Path, logical: &str) -> Result<Vec<FsEntry>, FsError> {
    let (norm, dir_path) = resolve_jailed_path(canonical_root, logical)?;
    let meta = fs::symlink_metadata(&dir_path)?;
    if !meta.is_dir() {
        return Err(FsError::BadRequest(said("Path is not a directory.")));
    }
    let mut entries = Vec::new();
    for item in fs::read_dir(&dir_path)? {
        let Ok(entry) = item else { continue };
        let Ok(name) = entry.file_name().into_string() else {
            continue;
        };
        if name.starts_with(".NX-") {
            continue;
        }
        let Ok(m) = entry.metadata() else { continue };
        let Ok(sym) = fs::symlink_metadata(entry.path()) else {
            continue;
        };
        if sym.file_type().is_symlink() {
            continue;
        }
        let is_dir = m.is_dir();
        let rel_path = if norm == "/" {
            format!("/{name}")
        } else {
            format!("{norm}/{name}")
        };
        entries.push(FsEntry {
            name,
            rel_path,
            is_dir,
            size: if is_dir { 0 } else { m.len() },
            modified: m.modified().ok(),
        });
    }
    entries.sort_by(|a, b| {
        b.is_dir
            .cmp(&a.is_dir)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
            .then_with(|| a.name.cmp(&b.name))
    });
    Ok(entries)
}

pub fn stat_entry(canonical_root: &Path, logical: &str) -> Result<FsEntry, FsError> {
    let (norm, path) = resolve_jailed_path(canonical_root, logical)?;
    let meta = fs::symlink_metadata(&path)?;
    if meta.file_type().is_symlink() {
        return Err(FsError::Forbidden(said("Symbolic links are unsupported.")));
    }
    let name = if norm == "/" {
        String::new()
    } else {
        norm.rsplit('/').next().unwrap_or("").to_string()
    };
    let is_dir = meta.is_dir();
    Ok(FsEntry {
        name,
        rel_path: norm,
        is_dir,
        size: if is_dir { 0 } else { meta.len() },
        modified: meta.modified().ok(),
    })
}

pub fn sha256_file(path: &Path) -> io::Result<(String, u64)> {
    sha256_file_cancellable(path, None)
}

/// Build 75 (NX075-02): 1 MiB reads, and a cancel flag checked between reads so an aborted commit
/// stops hashing at once instead of reading a multi-GiB file to the end.
/// Build 83 (section 3): hashes an already-open file in 1 MiB steps, calling `stop()` before every read
/// so client disconnect, cancel, or access withdrawal stops hashing immediately.
pub fn sha256_reader_until<F: Fn() -> bool>(f: &mut File, stop: F) -> io::Result<(String, u64)> {
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1024 * 1024];
    let mut total = 0u64;
    loop {
        if stop() {
            return Err(io::Error::new(io::ErrorKind::Interrupted, "Cancelled."));
        }
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        total += n as u64;
    }
    Ok((hasher.finalize_hex(), total))
}

pub fn sha256_file_cancellable(path: &Path, cancelled: Option<&AtomicBool>) -> io::Result<(String, u64)> {
    let mut f = File::open(path)?;
    sha256_reader_until(&mut f, || cancelled.is_some_and(|c| c.load(Ordering::Relaxed)))
}

/// Build 85: what an upload says when another program changed the file on the PC before it had its name.
pub(crate) const UPLOAD_TOUCHED: &str = "The file was changed by another program before the upload was finished. Nothing was replaced.";

/// Build 85: the SHA-256 and the size of a file that has arrived, and which file it was. The latter is noted before the first byte is read.
fn read_and_remember(path: &Path, cancelled: Option<&AtomicBool>) -> io::Result<((String, u64), Option<Finished>)> {
    let mut f = File::open(path)?;
    let seen = Finished::read(path, &f).ok();
    Ok((sha256_reader_until(&mut f, || cancelled.is_some_and(|c| c.load(Ordering::Relaxed)))?, seen))
}

/// Build 85: it lies in a folder that other programs can write to, so it is looked at again right before it gets its name, as every copy
/// inside this PC is. When only its time was touched (a virus scanner, an indexer), its bytes are read once more and decide.
pub(crate) fn is_what_was_read(path: &Path, seen: &Option<Finished>, sha256: &str, cancelled: Option<&AtomicBool>) -> bool {
    if seen.as_ref().is_some_and(Finished::intact) { return true; }
    read_and_remember(path, cancelled).is_ok_and(|((now, _), seen)| now == sha256 && seen.is_some_and(|s| s.intact()))
}

pub const MAX_MEASURE_FOLDERS: usize = 50_000;

pub fn measure_directory(canonical_root: &Path, logical: &str) -> Result<DirMeasure, FsError> {
    measure_directory_with(
        canonical_root,
        logical,
        MAX_MEASURE_FOLDERS,
        |p| fs::read_dir(p),
        |p| fs::symlink_metadata(p),
    )
}

fn measure_directory_with<R, M>(
    canonical_root: &Path,
    logical: &str,
    max_folders: usize,
    mut read_dir: R,
    mut stat: M,
) -> Result<DirMeasure, FsError>
where
    R: FnMut(&Path) -> io::Result<fs::ReadDir>,
    M: FnMut(&Path) -> io::Result<fs::Metadata>,
{
    let (_norm, root_dir) = resolve_jailed_path(canonical_root, logical)?;
    let meta = stat(&root_dir)?;
    if !meta.is_dir() {
        return Err(FsError::BadRequest(said("Path is not a directory.")));
    }
    let mut measure = DirMeasure::default();
    let mut stack = vec![root_dir];
    let mut visited = 0usize;
    while let Some(dir) = stack.pop() {
        visited += 1;
        // Stop at the folder limit and mark the count incomplete so Info still works
        // while folder progress avoids showing a misleading percentage.
        if visited > max_folders {
            measure.complete = false;
            break;
        }
        let rd = match read_dir(&dir) {
            Ok(rd) => rd,
            Err(e) => {
                if visited == 1 {
                    return Err(FsError::from(e));
                }
                measure.complete = false;
                continue;
            }
        };
        for item in rd {
            let Ok(entry) = item else {
                measure.complete = false;
                continue;
            };
            let path = entry.path();
            let Ok(sym) = stat(&path) else {
                measure.complete = false;
                continue;
            };
            if sym.file_type().is_symlink() {
                continue;
            }
            if let Some(name) = path.file_name().and_then(|s| s.to_str()) {
                if name.starts_with(".NX-") {
                    continue;
                }
            }
            if sym.is_dir() {
                measure.folders += 1;
                stack.push(path);
            } else if sym.is_file() {
                measure.files += 1;
                measure.bytes = measure.bytes.saturating_add(sym.len());
            }
        }
    }
    Ok(measure)
}

pub fn search_files(
    canonical_root: &Path,
    logical: &str,
    query: &str,
    include_hidden: bool,
    limit: usize,
) -> Result<Vec<SearchHit>, FsError> {
    let (norm, start_dir) = resolve_jailed_path(canonical_root, logical)?;
    let meta = fs::symlink_metadata(&start_dir)?;
    if !meta.is_dir() {
        return Err(FsError::BadRequest(said("Search root is not a directory.")));
    }
    let needle = query.trim().to_lowercase();
    if needle.is_empty() {
        return Ok(Vec::new());
    }
    let cap = limit.clamp(1, 500);
    let mut results = Vec::new();
    let mut queue: VecDeque<(PathBuf, String)> = VecDeque::new();
    queue.push_back((start_dir, norm));
    let mut visited = 0usize;

    while let Some((dir, rel_dir)) = queue.pop_front() {
        visited += 1;
        if visited > 25_000 {
            break;
        }
        let Ok(rd) = fs::read_dir(&dir) else {
            continue;
        };
        for item in rd.flatten() {
            let path = item.path();
            let Ok(name) = item.file_name().into_string() else {
                continue;
            };
            if name.starts_with(".NX-") {
                continue;
            }
            if !include_hidden && name.starts_with('.') {
                continue;
            }
            let Ok(sym) = fs::symlink_metadata(&path) else {
                continue;
            };
            if sym.file_type().is_symlink() {
                continue;
            }
            let is_dir = sym.is_dir();
            if name.to_lowercase().contains(&needle) {
                results.push(SearchHit {
                    name: name.clone(),
                    parent_rel: rel_dir.clone(),
                    is_dir,
                    size: if is_dir { 0 } else { sym.len() },
                    modified: sym.modified().ok(),
                });
                if results.len() >= cap {
                    return Ok(results);
                }
            }
            if is_dir {
                let child_rel = if rel_dir == "/" {
                    format!("/{name}")
                } else {
                    format!("{rel_dir}/{name}")
                };
                queue.push_back((path, child_rel));
            }
        }
    }
    Ok(results)
}

pub fn create_dir(canonical_root: &Path, logical: &str) -> Result<(), FsError> {
    let (norm, target) = resolve_jailed_path(canonical_root, logical)?;
    if norm == "/" {
        return Err(FsError::Conflict(said("Root already exists.")));
    }
    let Some(parent) = target.parent() else {
        return Err(FsError::Conflict(said("Missing parent directory.")));
    };
    if !parent.exists() {
        return Err(FsError::Conflict(said("Parent directory does not exist.")));
    }
    if target.exists() {
        return Err(FsError::Conflict(said("Item already exists.")));
    }
    fs::create_dir(&target)?;
    Ok(())
}

/// Safely removes a file or directory recursively without traversing symlinks/junctions.
pub fn remove_item(canonical_root: &Path, logical: &str) -> Result<(), FsError> {
    let (norm, target) = resolve_jailed_path(canonical_root, logical)?;
    if norm == "/" {
        return Err(FsError::Forbidden(said("Cannot delete shared root.")));
    }
    // Of a folder a part may be gone already, so only a single file gets the clear no.
    let single = fs::symlink_metadata(&target).is_ok_and(|m| !m.is_dir());
    remove_path_safe(&target, 0).map_err(|e| if single { FsError::from(e).of_one_step() } else { e.into() })
}

fn remove_path_safe(path: &Path, depth: usize) -> io::Result<()> {
    if depth > 128 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Directory nesting too deep to delete.",
        ));
    }
    let meta = fs::symlink_metadata(path)?;
    if meta.file_type().is_symlink() || meta.is_file() {
        return fs::remove_file(path);
    }
    if meta.is_dir() {
        for item in fs::read_dir(path)? {
            let entry = item?;
            remove_path_safe(&entry.path(), depth + 1)?;
        }
        return fs::remove_dir(path);
    }
    fs::remove_file(path)
}

/// Salted revision of a resolved path and its metadata. A new shared path or engine process
/// gives a new value, so a client must ask the server for it (HEAD `X-NX-Revision`).
pub fn resource_stamp(path: &Path, meta: Option<&fs::Metadata>) -> String {
    static SALT: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    let salt = SALT.get_or_init(||crate::crypto::generate_hex_id().unwrap_or_default());
    let mut h = Sha256::new();
    h.update(salt.as_bytes());
    h.update(path.as_os_str().as_encoded_bytes());
    if let Some(m) = meta {
        h.update(&m.len().to_le_bytes());
        h.update(format!("{:?}{:?}",m.modified().ok(),m.created().ok()).as_bytes());
        #[cfg(unix)]
        { use std::os::unix::fs::MetadataExt; h.update(&m.ino().to_le_bytes()); }
    }
    h.finalize_hex()
}

/// Build 75 (NX075-03): which shared folder this is, the same after the PC or the Companion restarts.
/// Unlike `resource_stamp` it has no per-process salt: the canonical path and the disk it is on, so another
/// folder, or the same path on another disk, gives another id. 64 upper-case hex digits.
pub fn stable_root_id(path: &Path) -> String {
    let canonical = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
    let mut h = Sha256::new();
    h.update(b"nx-root-id-v1\0");
    h.update(canonical.as_os_str().as_encoded_bytes());
    h.update(b"\0");
    h.update(&volume_id(&canonical).to_le_bytes());
    h.finalize_hex().to_ascii_uppercase()
}

#[cfg(unix)]
fn volume_id(path: &Path) -> u64 {
    use std::os::unix::fs::MetadataExt;
    fs::metadata(path).map(|m| m.dev()).unwrap_or(0)
}

/// The volume serial number of the disk the folder is on (0 when Windows can't say).
#[cfg(windows)]
fn volume_id(path: &Path) -> u64 {
    use std::os::windows::ffi::OsStrExt;
    #[link(name = "kernel32")]
    extern "system" {
        fn GetVolumePathNameW(file: *const u16, out: *mut u16, out_len: u32) -> i32;
        fn GetVolumeInformationW(root: *const u16, name: *mut u16, name_len: u32, serial: *mut u32, max_comp: *mut u32, flags: *mut u32, fs: *mut u16, fs_len: u32) -> i32;
    }
    // `canonicalize` gives `\\?\C:\...` or `\\?\UNC\server\share\...`; ask with the plain form.
    let raw = path.as_os_str().to_string_lossy();
    let plain = if let Some(rest) = raw.strip_prefix(r"\\?\UNC\") { format!(r"\\{rest}") }
        else { raw.strip_prefix(r"\\?\").unwrap_or(&raw).to_string() };
    let wide: Vec<u16> = std::ffi::OsStr::new(&plain).encode_wide().chain(std::iter::once(0)).collect();
    let mut root = [0u16; 1024];
    if unsafe { GetVolumePathNameW(wide.as_ptr(), root.as_mut_ptr(), root.len() as u32) } == 0 {
        return 0;
    }
    let mut serial: u32 = 0;
    let ok = unsafe {
        GetVolumeInformationW(root.as_ptr(), std::ptr::null_mut(), 0, &mut serial, std::ptr::null_mut(),
                              std::ptr::null_mut(), std::ptr::null_mut(), 0)
    };
    if ok == 0 { 0 } else { serial as u64 }
}

#[cfg(not(any(unix, windows)))]
fn volume_id(_path: &Path) -> u64 { 0 }

/// A destination revision sent by the app: exactly 64 hex digits.
pub fn is_revision(value: &str) -> bool {
    value.len() == 64 && value.bytes().all(|b| b.is_ascii_hexdigit())
}

/// The destination the user approved for Replace must still be the same file.
/// A missing, replaced, edited or non-file destination is refused, never treated as new.
pub fn check_dest_revision(path: &Path, expected: &str) -> Result<fs::Metadata, FsError> {
    let refused = || FsError::PreconditionFailed(said("The destination changed after Replace was chosen. Nothing was replaced."));
    let meta = fs::symlink_metadata(path).map_err(|_| refused())?;
    if !meta.is_file() || !resource_stamp(path, Some(&meta)).eq_ignore_ascii_case(expected) {
        return Err(refused());
    }
    Ok(meta)
}

/// Exercise legacy, unpinned MOVE requests in the filesystem tests.
#[cfg(test)]
pub fn move_item(
    canonical_root: &Path,
    src_logical: &str,
    dst_logical: &str,
    overwrite: bool,
) -> Result<bool, FsError> {
    move_item_expecting(canonical_root, src_logical, dst_logical, overwrite, None)
}

/// Moves or renames an item. For pinned replacements, verify the approved
/// destination revision immediately before publishing the staged file.
pub fn move_item_expecting(
    canonical_root: &Path,
    src_logical: &str,
    dst_logical: &str,
    overwrite: bool,
    expected_dest: Option<&str>,
) -> Result<bool, FsError> {
    if let Some(rev) = expected_dest {
        if !is_revision(rev) {
            return Err(FsError::BadRequest(said("Invalid destination revision.")));
        }
        if !overwrite {
            return Err(FsError::BadRequest(said("A destination revision needs Overwrite: T.")));
        }
    }
    let (src_norm, src_path) = resolve_jailed_path(canonical_root, src_logical)?;
    let (dst_norm, dst_path) = resolve_jailed_path(canonical_root, dst_logical)?;
    if src_norm == "/" || dst_norm == "/" {
        return Err(FsError::Forbidden(said("Cannot move the shared root.")));
    }
    if !src_path.exists() {
        return Err(FsError::NotFound(said("Source item not found.")));
    }
    if src_norm == dst_norm {
        return Ok(false);
    }
    if dst_norm.starts_with(&format!("{src_norm}/")) {
        return Err(FsError::Conflict(said("Cannot move a folder into itself.")));
    }
    let Some(dst_parent) = dst_path.parent() else {
        return Err(FsError::Conflict(said("Missing destination parent.")));
    };
    if !dst_parent.exists() {
        return Err(FsError::Conflict(said("Destination parent directory does not exist.")));
    }

    let desired_leaf = dst_norm
        .rsplit('/')
        .next()
        .ok_or_else(|| FsError::BadRequest(said("Invalid destination name.")))?;
    let target_with_casing = dst_parent.join(desired_leaf);

    // Case-only rename (same folder, case-insensitively equal): two-phase rename via temp name.
    // Use the exact logical leaf name because fs::canonicalize returns the old on-disk casing on
    // case-insensitive filesystems (macOS APFS / Windows NTFS).
    if src_norm.eq_ignore_ascii_case(&dst_norm) {
        if expected_dest.is_some() {
            return Err(FsError::BadRequest(said("A destination revision does not apply to a case-only rename.")));
        }
        let id = generate_hex_id().map_err(|e| FsError::Io(met(e)))?;
        let temp = dst_parent.join(format!(".NX-case-{id}"));
        crate::pc_files::publish_new(&src_path, &temp).map_err(|e| FsError::from(e).of_one_step())?;
        if let Err(e) = crate::pc_files::publish_new(&temp, &target_with_casing) {
            let _ = crate::pc_files::publish_new(&temp, &src_path);
            return Err(FsError::from(e));
        }
        return Ok(true);
    }

    if let Some(rev) = expected_dest {
        check_dest_revision(&dst_path, rev)?;
        publish_file(&src_path, &target_with_casing, true).map_err(FsError::of_one_step)?;
        return Ok(true);
    }
    let existed = dst_path.exists();
    if existed && !overwrite {
        return Err(FsError::Conflict(said("Destination already exists.")));
    }
    publish_file(&src_path, &target_with_casing, existed && overwrite).map_err(FsError::of_one_step)?;
    Ok(existed)
}

/// `stops`: asked when the copy is there, right before it gets its name. It hears whether that replaces a file.
pub fn copy_item(
    canonical_root: &Path,
    src_logical: &str,
    dst_logical: &str,
    overwrite: bool,
    stops: &dyn Fn(bool) -> Option<&'static str>,
) -> Result<bool, FsError> {
    let (src_norm, src_path) = resolve_jailed_path(canonical_root, src_logical)?;
    let (dst_norm, dst_path) = resolve_jailed_path(canonical_root, dst_logical)?;
    if src_norm == "/" || dst_norm == "/" {
        return Err(FsError::Forbidden(said("Cannot copy the shared root.")));
    }
    let meta = fs::symlink_metadata(&src_path)?;
    if !meta.is_file() {
        return Err(FsError::BadRequest(said("Server-side COPY only supports files.")));
    }
    let Some(dst_parent) = dst_path.parent() else {
        return Err(FsError::Conflict(said("Missing destination parent.")));
    };
    if !dst_parent.exists() {
        return Err(FsError::Conflict(said("Destination parent does not exist.")));
    }
    let existed = dst_path.exists();
    if existed && !overwrite {
        return Err(FsError::Conflict(said("Destination already exists.")));
    }
    let id = generate_hex_id().map_err(|e| FsError::Io(met(e)))?;
    let staged = dst_parent.join(format!(".NX-copy-{id}"));
    if let Err(e) = fs::copy(&src_path, &staged) {
        let _ = fs::remove_file(&staged);
        return Err(FsError::from(e));
    }
    let done = stops(existed).map_or(Ok(()), |why| Err(FsError::Forbidden(said(why))));
    if let Err(e) = done.and_then(|()| publish_file(&staged, &dst_path, existed && overwrite)) {
        let _ = fs::remove_file(&staged);
        return Err(e);
    }
    Ok(existed)
}

/// Same-volume replacement must leave the old destination intact on failure.
pub fn publish_file(staged: &Path, dst: &Path, replacing: bool) -> Result<(), FsError> {
    if !replacing || !dst.exists() { return crate::pc_files::publish_new(staged,dst).map_err(|e| e.into()); }
    if !fs::symlink_metadata(staged)?.is_file() || !fs::symlink_metadata(dst)?.is_file() {
        return Err(FsError::Conflict(said("Cannot replace a folder. Choose a new name.")));
    }
    fs::rename(staged,dst).map_err(|e| why_not_replaced(e, dst))
}

/// Build 84: why the old file kept its place (HTTP 403, shown on the iPhone as they are).
pub const OLD_OPEN: &str = "A program on the PC has the old file open.";
pub const OLD_WRITE_PROTECTED: &str = "The old file is write-protected on the PC.";

/// Windows says error 5 for both, and for everything else that it doesn't allow. The look comes after the refusal and changes nothing.
#[cfg(windows)]
fn why_not_replaced(refused: io::Error, old: &Path) -> FsError {
    use std::os::windows::fs::OpenOptionsExt;
    if refused.raw_os_error() != Some(5) { return refused.into(); }
    if fs::symlink_metadata(old).is_ok_and(|m| m.permissions().readonly()) { return FsError::Forbidden(said(OLD_WRITE_PROTECTED)); }
    // Asks only for the right to delete it, and lets others do everything. A program that has it open without allowing that: error 32.
    match OpenOptions::new().access_mode(0x0001_0000).share_mode(7).open(old) {
        Err(e) if e.raw_os_error() == Some(32) => FsError::Forbidden(said(OLD_OPEN)),
        _ => refused.into(),
    }
}

#[cfg(not(windows))]
fn why_not_replaced(refused: io::Error, _old: &Path) -> FsError { refused.into() }

pub fn mtime_epoch(time: Option<SystemTime>) -> Option<f64> {
    time.and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_secs_f64())
}

/// Manages active parallel chunked uploads (`/_nx/v1/upload/*`).
pub struct UploadManager {
    sessions: Mutex<HashMap<String, std::sync::Arc<UploadSession>>>,
    /// Build 75 (NX075-02): uploads being hashed and published. An abort meanwhile sets the flag, and
    /// the commit deletes the staged file and leaves the destination as it was.
    /// Build 75 (NX075-04): with the upload's size, for its status.
    committing: Mutex<HashMap<String, (Arc<AtomicBool>, u64)>>,
    /// Build 75 (NX075-04): how recent uploads ended, kept for `UPLOAD_RECEIPT_TTL`. A committed one is
    /// its receipt: a commit whose answer was lost is confirmed from here, never written twice.
    ended: Mutex<HashMap<String, UploadEnd>>,
}

/// Build 75 (NX075-04): how long the end of an upload is remembered.
pub const UPLOAD_RECEIPT_TTL: Duration = Duration::from_secs(600);
const MAX_UPLOAD_RECEIPTS: usize = 512;

#[derive(Clone, Debug)]
struct UploadEnd {
    committed: bool,
    size: u64,
    sha256: Option<String>,
    at: Instant,
}

/// Build 75 (NX075-04): the byte ranges a receiver has written, sorted and merged, as `[start, end)`.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct ByteRanges(Vec<(u64, u64)>);

impl ByteRanges {
    pub fn add(&mut self, start: u64, end: u64) {
        if end <= start {
            return;
        }
        self.0.push((start, end));
        self.0.sort_unstable();
        let mut merged: Vec<(u64, u64)> = Vec::with_capacity(self.0.len());
        for &(a, b) in &self.0 {
            match merged.last_mut() {
                Some(last) if a <= last.1 => last.1 = last.1.max(b),
                _ => merged.push((a, b)),
            }
        }
        self.0 = merged;
    }

    pub fn list(&self) -> &[(u64, u64)] {
        &self.0
    }

    pub fn covered(&self) -> u64 {
        self.0.iter().map(|(a, b)| b - a).sum()
    }

    /// Every byte of a file of `size` bytes is here.
    pub fn is_complete(&self, size: u64) -> bool {
        size == 0 || self.0 == [(0, size)]
    }

    /// The ranges of a file of `size` bytes still to send.
    pub fn missing(&self, size: u64) -> Vec<(u64, u64)> {
        let mut out = Vec::new();
        let mut at = 0u64;
        for &(a, b) in &self.0 {
            if a >= size {
                break;
            }
            if a > at {
                out.push((at, a));
            }
            at = at.max(b);
        }
        if at < size {
            out.push((at, size));
        }
        out
    }
}

/// Build 75 (NX075-04): where an upload stands, as `GET /_nx/v1/upload/{id}/status` gives it.
#[derive(Clone, Debug, PartialEq)]
pub struct UploadStatus {
    /// "open", "committing", "committed" or "aborted".
    pub state: &'static str,
    pub expected_size: u64,
    pub received: ByteRanges,
    pub commit_sha256: Option<String>,
}

impl UploadStatus {
    pub fn to_json(&self) -> serde_json::Value {
        serde_json::json!({
            "state": self.state,
            "expected_size": self.expected_size,
            "received_ranges": self.received.list().iter().map(|(a, b)| [*a, *b]).collect::<Vec<_>>(),
            "confirmed_bytes": self.received.covered(),
            "commit_sha256": self.commit_sha256,
        })
    }
}

pub struct UploadSession {
    pub target_path: PathBuf,
    pub staged_path: PathBuf,
    pub expected_size: u64,
    original: Option<fs::Metadata>,
    /// The destination revision the app pinned at init (Replace was approved for that file).
    expected_dest: Option<String>,
    pub last_activity: Mutex<Instant>,
    /// Single open handle for the staged file, locked only around short disk seek+write slices
    /// (never while waiting on network reads) and dropped before commit/abort rename on Windows.
    file: Mutex<Option<File>>,
    /// Shared lock held for reading during chunk writes, and exclusively during commit/abort
    /// so zero Windows file handles remain open when renaming or deleting `staged_path`.
    pub io_gate: RwLock<bool>,
    /// Build 75 (NX075-04): the bytes written so far, counted only once a write succeeded.
    received: Mutex<ByteRanges>,
    /// Build 83 (section 5, rule 4): cumulative PC receive/write/lock metrics for 5 s progress and end summary.
    metrics: Mutex<ReceiveMetrics>,
}

struct ReceiveMetrics {
    operation: String,
    bytes: u64,
    /// Build 83 (repair 2.1): exact cumulative write & lock durations (converted to ms only when emitting).
    write_dur: Duration,
    lock_wait_dur: Duration,
    max_read_gap_ms: u64,
    open_chunks: u32,
    last_read: Option<Instant>,
    last_emit: Instant,
    /// Build 83 (repair 2.7): network kind & link speed for incidents on this upload session.
    last_way: Option<(Road, std::net::SocketAddr)>,
    net_kind: Option<&'static str>,
    link_mbps: Option<u64>,
}

impl ReceiveMetrics {
    fn new() -> Self {
        Self {
            operation: String::new(),
            bytes: 0,
            write_dur: Duration::ZERO,
            lock_wait_dur: Duration::ZERO,
            max_read_gap_ms: 0,
            open_chunks: 0,
            last_read: None,
            last_emit: Instant::now(),
            last_way: None,
            net_kind: None,
            link_mbps: None,
        }
    }

    fn write_ms(&self) -> u64 {
        self.write_dur.as_millis() as u64
    }

    fn lock_wait_ms(&self) -> u64 {
        self.lock_wait_dur.as_millis() as u64
    }

    /// Build 83 (repairs 2.1 & 2.7): accumulates exact durations and reports whether read_gap >= 10 s.
    fn record_slice(&mut self, slice_bytes: u64, write_dur: Duration, lock_wait_dur: Duration, read_gap: Duration, now: Instant) -> bool {
        self.bytes = self.bytes.saturating_add(slice_bytes);
        self.write_dur = self.write_dur.saturating_add(write_dur);
        self.lock_wait_dur = self.lock_wait_dur.saturating_add(lock_wait_dur);
        let gap_ms = read_gap.as_millis() as u64;
        if gap_ms > self.max_read_gap_ms {
            self.max_read_gap_ms = gap_ms;
        }
        self.last_read = Some(now);
        read_gap >= Duration::from_secs(10)
    }
}

impl UploadSession {
    fn close_file(&self) {
        if let Ok(mut guard) = self.file.lock() {
            if let Some(mut f) = guard.take() {
                let _ = f.flush();
            }
        }
    }
}

impl UploadManager {
    pub fn new() -> Self {
        Self {
            sessions: Mutex::new(HashMap::new()),
            committing: Mutex::new(HashMap::new()),
            ended: Mutex::new(HashMap::new()),
        }
    }

    /// Build 86: this upload puts its file in the place of one that is there.
    pub fn replaces(&self, id: &str) -> bool {
        self.sessions.lock().unwrap_or_else(|p| p.into_inner()).get(id).is_some_and(|s| s.original.is_some() || s.expected_dest.is_some())
    }

    /// Build 87: this upload goes into the folder of the request. One that isn't known here any more is answered as before.
    pub fn is_in(&self, id: &str, root: &Path) -> bool {
        self.sessions.lock().unwrap_or_else(|p| p.into_inner()).get(id).is_none_or(|s| s.target_path.starts_with(root))
    }

    #[cfg(test)]
    pub fn init_upload(
        &self,
        canonical_root: &Path,
        logical_path: &str,
        expected_size: u64,
        overwrite: bool,
    ) -> Result<String, FsError> {
        self.init_upload_expecting(canonical_root, logical_path, expected_size, overwrite, None)
    }

    /// For a pinned upload, verify the destination before staging and again at commit.
    pub fn init_upload_expecting(
        &self,
        canonical_root: &Path,
        logical_path: &str,
        expected_size: u64,
        overwrite: bool,
        expected_dest: Option<&str>,
    ) -> Result<String, FsError> {
        if let Some(rev) = expected_dest {
            if !is_revision(rev) {
                return Err(FsError::BadRequest(said("Invalid destination revision.")));
            }
            if !overwrite {
                return Err(FsError::BadRequest(said("A destination revision needs overwrite.")));
            }
        }
        self.cleanup_stale();
        let (norm, target_path) = resolve_jailed_path(canonical_root, logical_path)?;
        if norm == "/" {
            return Err(FsError::BadRequest(said("Cannot upload over root directory.")));
        }
        let parent = target_path
            .parent()
            .ok_or_else(|| FsError::Conflict(said("Missing parent directory.")))?;
        // A pinned replace is refused as "destination changed" before any other check, so a file
        // that became a folder or went away gets the same 412 as one that was edited.
        let pinned = match expected_dest {
            Some(rev) => Some(check_dest_revision(&target_path, rev)?),
            None => None,
        };
        if !parent.exists() {
            return Err(FsError::Conflict(said("Parent directory does not exist.")));
        }
        if target_path.exists() && !overwrite {
            return Err(FsError::Conflict(said("Target file already exists.")));
        }
        if target_path.is_dir() {
            return Err(FsError::Conflict(said("Target path is a directory.")));
        }

        let original = match pinned {
            Some(meta) => Some(meta),
            None if overwrite => fs::symlink_metadata(&target_path).ok(),
            None => None,
        };
        let id = generate_hex_id().map_err(|e| FsError::Io(met(e)))?;
        let staged_path = parent.join(format!(".NX-up-{id}"));
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&staged_path)?;
        if expected_size > 0 {
            if let Err(e) = file.set_len(expected_size) {
                drop(file);
                let _ = fs::remove_file(&staged_path);
                return Err(FsError::from(e));
            }
        }

        let session = std::sync::Arc::new(UploadSession {
            target_path,
            staged_path,
            expected_size,
            original,
            expected_dest: expected_dest.map(str::to_string),
            last_activity: Mutex::new(Instant::now()),
            file: Mutex::new(Some(file)),
            io_gate: RwLock::new(true),
            received: Mutex::new(ByteRanges::default()),
            metrics: Mutex::new(ReceiveMetrics::new()),
        });

        let mut map = self.sessions.lock().unwrap();
        if map.len() >= MAX_UPLOAD_SESSIONS {
            session.close_file();
            let _ = fs::remove_file(&session.staged_path);
            return Err(FsError::Conflict(said("Too many active upload sessions.")));
        }
        map.insert(id.clone(), session);
        Ok(id)
    }

    /// Streams a chunk at `offset` into the session's staged file.
    /// `reader_fn` receives a slice-writing sink that acquires the file mutex only for each
    /// short disk write so parallel streams can read from network sockets concurrently.
    pub fn write_chunk<F>(&self, id: &str, offset: u64, chunk_len: u64, reader_fn: F) -> Result<u64, FsError>
    where
        F: FnOnce(&mut dyn FnMut(&[u8]) -> io::Result<()>) -> io::Result<u64>,
    {
        let session = {
            let map = self.sessions.lock().unwrap();
            map.get(id).cloned()
        }
        .ok_or_else(|| FsError::NotFound(said("Upload session not found.")))?;

        let end = offset
            .checked_add(chunk_len)
            .ok_or_else(|| FsError::BadRequest(said("Chunk offset overflow.")))?;
        if end > session.expected_size {
            return Err(FsError::BadRequest(said(format!(
                "Chunk range {offset}..{end} exceeds declared size {}.",
                session.expected_size
            ))));
        }

        let active = session.io_gate.read().unwrap();
        if !*active {
            return Err(FsError::Conflict(said("Upload session is already closed.")));
        }

        if let Ok(mut ts) = session.last_activity.lock() {
            *ts = Instant::now();
        }

        let chunk_started = Instant::now();
        // Build 83 (repair 2.2): pause while reading starts from the end of the previous write, never including lock/disk time.
        let mut read_ready_at = chunk_started;
        let mut bytes_in_chunk: u64 = 0;
        let mut disk_err: Option<io::Error> = None;
        {
            let mut m = session.metrics.lock().unwrap_or_else(|p| p.into_inner());
            m.open_chunks = m.open_chunks.saturating_add(1);
        }
        struct ChunkActiveGuard<'a>(&'a Mutex<ReceiveMetrics>);
        impl Drop for ChunkActiveGuard<'_> {
            fn drop(&mut self) {
                let mut m = self.0.lock().unwrap_or_else(|p| p.into_inner());
                m.open_chunks = m.open_chunks.saturating_sub(1);
            }
        }
        let _active_guard = ChunkActiveGuard(&session.metrics);

        let mut cursor = offset;
        let mut write_slice = |bytes: &[u8]| -> io::Result<()> {
            if bytes.is_empty() {
                return Ok(());
            }
            let arrival = Instant::now();
            let read_gap = arrival.saturating_duration_since(read_ready_at);

            let t_lock = Instant::now();
            let mut guard = session.file.lock().unwrap();
            let lock_wait_dur = t_lock.elapsed();
            let Some(file) = guard.as_mut() else {
                let e = io::Error::new(io::ErrorKind::BrokenPipe, "Upload file handle is closed.");
                return Err(e);
            };
            let t_write = Instant::now();
            if let Err(e) = file.seek(SeekFrom::Start(cursor)).and_then(|_| file.write_all(bytes)) {
                let raw = e.raw_os_error();
                let kind = e.kind();
                disk_err = Some(raw.map(io::Error::from_raw_os_error).unwrap_or_else(|| io::Error::new(kind, e.to_string())));
                return Err(e);
            }
            let write_dur = t_write.elapsed();
            drop(guard);
            let done_write_at = Instant::now();
            read_ready_at = done_write_at;

            cursor = cursor
                .checked_add(bytes.len() as u64)
                .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "Chunk offset overflow"))?;
            bytes_in_chunk = bytes_in_chunk.saturating_add(bytes.len() as u64);
            crate::awake::bytes_moved();

            // Build 83 (section 5 + repairs 2.1, 2.2, 2.7): accumulate exact durations and emit every 5 s (plus 1 s ring tick).
            let mut m = session.metrics.lock().unwrap_or_else(|p| p.into_inner());
            let stalled = m.record_slice(bytes.len() as u64, write_dur, lock_wait_dur, read_gap, done_write_at);
            let op_copy = m.operation.clone();
            let (net_kind, link_mbps) = (m.net_kind, m.link_mbps);
            let snap = (m.bytes, m.write_ms(), m.lock_wait_ms(), m.max_read_gap_ms, m.open_chunks);
            let should_emit = done_write_at.saturating_duration_since(m.last_emit) >= Duration::from_secs(5);
            if should_emit { m.last_emit = done_write_at; }
            drop(m);

            crate::nxlog::record_tick(&op_copy, snap.0, snap.1, snap.2, snap.3, snap.4);
            if stalled {
                crate::nxlog::record_incident(&op_copy, "stall_10s", net_kind, link_mbps);
            }
            if should_emit {
                crate::nxlog::event("pc_receive", &op_copy, serde_json::json!({
                    "bytes": snap.0, "max_read_gap_ms": snap.3, "write_ms": snap.1, "lock_wait_ms": snap.2
                }));
            }
            Ok(())
        };

        let written = match reader_fn(&mut write_slice) {
            Ok(n) => n,
            Err(e) => {
                let dur_ms = chunk_started.elapsed().as_millis() as u64;
                let (op_copy, net_kind, link_mbps) = {
                    let m = session.metrics.lock().unwrap_or_else(|p| p.into_inner());
                    (m.operation.clone(), m.net_kind, m.link_mbps)
                };
                let (fs_err, reason) = if let Some(de) = disk_err {
                    (FsError::DiskIo(met(de)), "disk")
                } else if matches!(e.kind(), io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock) {
                    (FsError::TimedOut(met(e)), "timed_out")
                } else {
                    (FsError::BodyEnded(met(e)), "body_ended")
                };
                // Build 83 (repair 2.5): omit `attempt` because the PC does not know which attempt the iPhone is on.
                crate::nxlog::event("piece_failed", &op_copy, serde_json::json!({
                    "offset": offset, "length": chunk_len, "received": bytes_in_chunk,
                    "duration_ms": dur_ms, "reason": reason
                }));
                crate::nxlog::record_incident(&op_copy, reason, net_kind, link_mbps);
                return Err(fs_err);
            }
        };
        if let Ok(mut ts) = session.last_activity.lock() {
            *ts = Instant::now();
        }
        // Build 75 (NX075-04): only bytes that reached the file count as received.
        let reached = written.min(chunk_len);
        session.received.lock().unwrap_or_else(|p| p.into_inner()).add(offset, offset + reached);
        Ok(written)
    }

    /// Build 75 (NX075-04): where an upload stands. None: this Companion never had it, or forgot it.
    pub fn upload_status(&self, id: &str) -> Option<UploadStatus> {
        if let Some(session) = self.sessions.lock().unwrap_or_else(|p| p.into_inner()).get(id) {
            return Some(UploadStatus {
                state: "open",
                expected_size: session.expected_size,
                received: session.received.lock().unwrap_or_else(|p| p.into_inner()).clone(),
                commit_sha256: None,
            });
        }
        if let Some((_, size)) = self.committing.lock().unwrap_or_else(|p| p.into_inner()).get(id) {
            let mut all = ByteRanges::default();
            all.add(0, *size);
            return Some(UploadStatus { state: "committing", expected_size: *size, received: all, commit_sha256: None });
        }
        let mut ended = self.ended.lock().unwrap_or_else(|p| p.into_inner());
        ended.retain(|_, e| e.at.elapsed() < UPLOAD_RECEIPT_TTL);
        ended.get(id).map(|e| {
            let mut got = ByteRanges::default();
            if e.committed {
                got.add(0, e.size);
            }
            UploadStatus {
                state: if e.committed { "committed" } else { "aborted" },
                expected_size: e.size,
                received: got,
                commit_sha256: e.sha256.clone(),
            }
        })
    }

    fn remember_end(&self, id: &str, committed: bool, size: u64, sha256: Option<String>) {
        let mut ended = self.ended.lock().unwrap_or_else(|p| p.into_inner());
        ended.retain(|_, e| e.at.elapsed() < UPLOAD_RECEIPT_TTL);
        if ended.len() >= MAX_UPLOAD_RECEIPTS {
            if let Some(oldest) = ended.iter().min_by_key(|(_, e)| e.at).map(|(k, _)| k.clone()) {
                ended.remove(&oldest);
            }
        }
        ended.insert(id.to_string(), UploadEnd { committed, size, sha256, at: Instant::now() });
    }

    /// Build 75 (NX075-04): commits an upload; a repeated commit of one already published is answered
    /// from its receipt (when the digests agree), so a lost answer never writes the file twice.
    /// Build 75 review (FIX-03): an upload is always in exactly one of open, committing or ended (in that
    /// lock order), so `/status` never answers 404 in between and a stop during the commit is honoured.
    #[cfg(test)]
    pub fn commit_upload(&self, id: &str, expected_sha256: Option<&str>) -> Result<(u64, String), FsError> {
        self.commit_upload_if(id, expected_sha256, &|| None)
    }

    /// Build 76 review (B76-03): `commit_upload`, publishing only while `stops()` says nothing (the sender's
    /// access to the share was not withdrawn meanwhile, and the rules of its place still let it). It is asked again right before the file is
    /// published, after the long checksum, so a revocation that wins the race leaves nothing published.
    pub fn commit_upload_if(&self, id: &str, expected_sha256: Option<&str>, stops: Goes) -> Result<(u64, String), FsError> {
        if let Some(answer) = self.answer_from_receipt(id, expected_sha256) {
            return answer;
        }
        if self.committing.lock().unwrap_or_else(|p| p.into_inner()).contains_key(id) {
            return Err(FsError::Conflict(said("This upload is being committed. Ask for its status.")));
        }
        // Missing bytes: the upload stays open so the sender can send them and commit again.
        if let Some(session) = self.sessions.lock().unwrap_or_else(|p| p.into_inner()).get(id) {
            let got = session.received.lock().unwrap_or_else(|p| p.into_inner());
            if !got.is_complete(session.expected_size) {
                return Err(FsError::Conflict(said(format!(
                    "Upload is missing {} byte(s). Send them, then commit again.",
                    session.expected_size.saturating_sub(got.covered())
                ))));
            }
        }
        if let Some(why) = stops() {
            return Err(FsError::Forbidden(said(why)));
        }
        match self.commit_upload_once(id, expected_sha256, stops) {
            // Another commit finished (or started) in between: answer as that one did.
            Err(FsError::NotFound(msg)) => match self.answer_from_receipt(id, expected_sha256) {
                Some(answer) => answer,
                None if self.committing.lock().unwrap_or_else(|p| p.into_inner()).contains_key(id) => {
                    Err(FsError::Conflict(said("This upload is being committed. Ask for its status.")))
                }
                None => Err(FsError::NotFound(msg)),
            },
            other => other,
        }
    }

    fn answer_from_receipt(&self, id: &str, expected_sha256: Option<&str>) -> Option<Result<(u64, String), FsError>> {
        let end = {
            let mut ended = self.ended.lock().unwrap_or_else(|p| p.into_inner());
            ended.retain(|_, e| e.at.elapsed() < UPLOAD_RECEIPT_TTL);
            ended.get(id).cloned()
        }?;
        let want = expected_sha256.map(str::trim).filter(|w| !w.is_empty());
        Some(match (&end.sha256, end.committed) {
            (Some(sha), true) if want.is_none_or(|w| w.eq_ignore_ascii_case(sha)) => Ok((end.size, sha.clone())),
            (_, true) => Err(FsError::BadRequest(said(SHA_MISMATCH))),
            _ => Err(FsError::Conflict(said("This upload was stopped. Nothing was published."))),
        })
    }

    /// Build 83 (section 5): associates the copy's operation id with this upload session for PC receive logs.
    pub fn set_operation(&self, id: &str, op: &str) {
        if let Some(session) = self.sessions.lock().unwrap_or_else(|p| p.into_inner()).get(id) {
            let mut m = session.metrics.lock().unwrap_or_else(|p| p.into_inner());
            if m.operation.is_empty() {
                m.operation = crate::nxlog::op(op).to_string();
            }
        }
    }

    /// Build 83 (repair 2.7): records the local connection's network kind & speed for incidents on this session
    /// without re-querying Windows when the way and the local socket address haven't changed.
    pub fn note_connection(&self, id: &str, road: Road, local_addr: Option<std::net::SocketAddr>) {
        if let Some(session) = self.sessions.lock().unwrap_or_else(|p| p.into_inner()).get(id) {
            let needs_lookup = {
                let m = session.metrics.lock().unwrap_or_else(|p| p.into_inner());
                m.net_kind.is_none() || (local_addr.is_some() && m.last_way != local_addr.map(|a| (road, a)))
            };
            if needs_lookup {
                let (kind, mbps) = crate::nxlog::pc_network_info(road, local_addr);
                let mut m = session.metrics.lock().unwrap_or_else(|p| p.into_inner());
                m.last_way = local_addr.map(|a| (road, a));
                m.net_kind = Some(kind);
                m.link_mbps = mbps;
            }
        }
    }

    pub fn set_network(&self, id: &str, kind: &'static str, link_mbps: Option<u64>, road: Road, local_addr: Option<std::net::SocketAddr>) {
        if let Some(session) = self.sessions.lock().unwrap_or_else(|p| p.into_inner()).get(id) {
            let mut m = session.metrics.lock().unwrap_or_else(|p| p.into_inner());
            m.last_way = local_addr.map(|a| (road, a));
            m.net_kind = Some(kind);
            m.link_mbps = link_mbps;
        }
    }

    fn emit_receive_end(session: &UploadSession) {
        let m = session.metrics.lock().unwrap_or_else(|p| p.into_inner());
        let w = m.write_ms();
        let l = m.lock_wait_ms();
        if m.bytes > 0 || w > 0 || l > 0 {
            crate::nxlog::event("pc_receive_end", &m.operation, serde_json::json!({
                "bytes": m.bytes, "max_read_gap_ms": m.max_read_gap_ms,
                "write_ms": w, "lock_wait_ms": l
            }));
        }
    }

    fn commit_upload_once(
        &self,
        id: &str,
        expected_sha256: Option<&str>,
        stops: Goes,
    ) -> Result<(u64, String), FsError> {
        let cancel = Arc::new(AtomicBool::new(false));
        // Lock order: sessions, then committing. The upload moves from one to the other with no gap.
        let session = {
            let mut map = self.sessions.lock().unwrap_or_else(|p| p.into_inner());
            let Some(session) = map.remove(id) else {
                return Err(FsError::NotFound(said("Upload session not found.")));
            };
            self.committing
                .lock()
                .unwrap_or_else(|p| p.into_inner())
                .insert(id.to_string(), (cancel.clone(), session.expected_size));
            session
        };
        struct Committing<'a>(&'a Mutex<HashMap<String, (Arc<AtomicBool>, u64)>>, &'a str);
        impl Drop for Committing<'_> {
            fn drop(&mut self) { self.0.lock().unwrap_or_else(|p| p.into_inner()).remove(self.1); }
        }
        let _committing = Committing(&self.committing, id);
        Self::emit_receive_end(&session);
        let result = self.publish_upload(&session, &cancel, expected_sha256, stops);
        // The receipt is written before the upload leaves `committing` (the guard drops after this).
        match &result {
            Ok((size, sha)) => self.remember_end(id, true, *size, Some(sha.clone())),
            Err(_) => self.remember_end(id, false, session.expected_size, None),
        }
        result
    }

    fn publish_upload(
        &self,
        session: &UploadSession,
        cancel: &Arc<AtomicBool>,
        expected_sha256: Option<&str>,
        stops: Goes,
    ) -> Result<(u64, String), FsError> {
        let stopped = || -> Result<(u64, String), FsError> {
            let _ = fs::remove_file(&session.staged_path);
            Err(FsError::from(io::Error::new(io::ErrorKind::Interrupted, "Upload cancelled.")))
        };
        // Wait for any in-flight chunk writes to finish and close the file handle cleanly before
        // hashing and renaming (required on Windows where open handles block rename/delete).
        {
            let mut active = session.io_gate.write().unwrap_or_else(|p| p.into_inner());
            *active = false;
        }
        let synced = session.file.lock().unwrap_or_else(|p|p.into_inner()).as_ref()
            .ok_or_else(||io::Error::other("Closed upload")).and_then(File::sync_all);
        session.close_file();
        if let Err(e) = synced { let _ = fs::remove_file(&session.staged_path); return Err(e.into()); }
        if cancel.load(Ordering::Relaxed) {
            return stopped();
        }

        let ((actual_sha, actual_size), seen) = match read_and_remember(&session.staged_path, Some(cancel)) {
            Ok(both) => both,
            Err(e) => {
                let _ = fs::remove_file(&session.staged_path);
                return Err(FsError::from(e));
            }
        };

        if actual_size != session.expected_size {
            let _ = fs::remove_file(&session.staged_path);
            return Err(FsError::BadRequest(said(format!(
                "Uploaded size {actual_size} does not match expected {}.",
                session.expected_size
            ))));
        }

        if let Some(want) = expected_sha256 {
            let trimmed = want.trim();
            if !trimmed.is_empty() && !actual_sha.eq_ignore_ascii_case(trimmed) {
                let _ = fs::remove_file(&session.staged_path);
                return Err(FsError::BadRequest(said(SHA_MISMATCH)));
            }
        }

        // Build 76 review (B76-03): asked again after the checksum, just before anything is published.
        if let Some(why) = stops() {
            let _ = fs::remove_file(&session.staged_path);
            return Err(FsError::Forbidden(said(why)));
        }
        if !is_what_was_read(&session.staged_path, &seen, &actual_sha, Some(cancel)) {
            if cancel.load(Ordering::Relaxed) { return stopped(); }
            let _ = fs::remove_file(&session.staged_path);
            return Err(io::Error::other(UPLOAD_TOUCHED).into());
        }
        if let Some(rev) = &session.expected_dest {
            if let Err(e) = check_dest_revision(&session.target_path, rev) {
                let _ = fs::remove_file(&session.staged_path);
                return Err(e);
            }
        }
        if let Some(old) = &session.original {
            if !fs::symlink_metadata(&session.target_path).is_ok_and(|m| crate::pc_files::unchanged(old,&m)) {
                let _=fs::remove_file(&session.staged_path);
                let msg = said("The destination changed during upload.");
                return Err(if session.expected_dest.is_some() { FsError::PreconditionFailed(msg) } else { FsError::DestinationChanged(msg) });
            }
        }
        if cancel.load(Ordering::Relaxed) {
            return stopped();
        }
        if let Err(e) = publish_file(&session.staged_path, &session.target_path, session.original.is_some()) {
            let _ = fs::remove_file(&session.staged_path);
            return Err(e);
        }

        Ok((actual_size, actual_sha))
    }

    pub fn abort_upload(&self, id: &str) -> bool {
        // Build 75 review (FIX-03): same lock order as the commit (sessions, then committing), so an
        // upload moving between the two is always found in one of them.
        let session = {
            let mut map = self.sessions.lock().unwrap_or_else(|p| p.into_inner());
            if let Some((flag, _)) = self.committing.lock().unwrap_or_else(|p| p.into_inner()).get(id) {
                flag.store(true, Ordering::Relaxed);
                return true;
            }
            map.remove(id)
        };
        if let Some(session) = session {
            Self::emit_receive_end(&session);
            let (op_copy, net_kind, link_mbps) = {
                let m = session.metrics.lock().unwrap_or_else(|p| p.into_inner());
                (m.operation.clone(), m.net_kind, m.link_mbps)
            };
            crate::nxlog::record_incident(&op_copy, "cancelled", net_kind, link_mbps);
            let mut active = session.io_gate.write().unwrap();
            *active = false;
            session.close_file();
            let _ = fs::remove_file(&session.staged_path);
            self.remember_end(id, false, session.expected_size, None);
            true
        } else {
            false
        }
    }

    pub fn cleanup_stale(&self) {
        let mut expired = Vec::new();
        {
            let mut map = self.sessions.lock().unwrap();
            let now = Instant::now();
            map.retain(|_, s| {
                let last = s
                    .last_activity
                    .lock()
                    .map(|t| *t)
                    .unwrap_or(now);
                if now.duration_since(last) > STALE_UPLOAD_TTL {
                    expired.push(s.clone());
                    false
                } else {
                    true
                }
            });
        }
        for s in expired {
            let mut active = s.io_gate.write().unwrap();
            *active = false;
            s.close_file();
            let _ = fs::remove_file(&s.staged_path);
        }
    }
}

impl Drop for UploadManager {
    fn drop(&mut self) {
        if let Ok(mut map) = self.sessions.lock() {
            for (_, s) in map.drain() {
                s.close_file();
                let _ = fs::remove_file(&s.staged_path);
            }
        }
    }
}


/// Build 83 (section 6, rule 3): moved out of removed `bench.rs` for callers that still need it.
pub const KEEP_FREE_BYTES: u64 = 2 * (1 << 30);
pub const MAX_PREVIEW_ROOM_BYTES: u64 = 4 * (1 << 30) + 256 * (1 << 20);

/// An opaque id: 32 lowercase hexadecimal characters.
pub fn valid_id(s: &str) -> bool {
    s.len() == 32 && s.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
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

/// Whether `bytes` more fit on the drive of `dir`, keeping [`KEEP_FREE_BYTES`] free.
/// Unknown free space returns true within the preview limit.
pub fn room_for(dir: &Path, bytes: u64) -> bool {
    bytes <= MAX_PREVIEW_ROOM_BYTES && free_space(dir).map_or(true, |free| free >= bytes.saturating_add(KEEP_FREE_BYTES))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Build 75 (NX075-04): an upload missing bytes stays open and says what it lacks; a repeated
    /// commit is answered from its receipt; a stopped upload never publishes.
    #[test]
    fn b75_upload_status_ranges_and_commit_receipts() {
        let tmp = std::env::temp_dir().join(format!("nx-b75-up-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&tmp).unwrap();
        let root = fs::canonicalize(&tmp).unwrap();
        let mgr = UploadManager::new();
        let data: Vec<u8> = (0..20_000u32).map(|i| (i % 251) as u8).collect();
        let mut h = Sha256::new();
        h.update(&data);
        let sha = h.finalize_hex();

        let id = mgr.init_upload(&root, "/r.bin", data.len() as u64, true).unwrap();
        // Build 85: each part that comes in keeps the PC awake.
        let parts = crate::awake::calls_during(|| {
            mgr.write_chunk(&id, 12_000, 8_000, |sink| { sink(&data[12_000..16_000])?; sink(&data[16_000..])?; Ok(8_000) }).unwrap();
        });
        assert_eq!(parts, 2);
        let st = mgr.upload_status(&id).unwrap();
        assert_eq!(st.state, "open");
        assert_eq!(st.received.list(), &[(12_000, 20_000)]);
        assert_eq!(st.received.missing(20_000), vec![(0, 12_000)]);
        assert_eq!(st.to_json()["received_ranges"], serde_json::json!([[12_000, 20_000]]));

        // Missing bytes: a conflict, and the upload stays open.
        assert!(matches!(mgr.commit_upload(&id, Some(&sha)), Err(FsError::Conflict(_))));
        assert_eq!(mgr.upload_status(&id).unwrap().state, "open");
        assert!(!root.join("r.bin").exists());

        mgr.write_chunk(&id, 0, 12_000, |sink| { sink(&data[..12_000])?; Ok(12_000) }).unwrap();
        assert!(mgr.upload_status(&id).unwrap().received.is_complete(20_000));
        assert_eq!(mgr.commit_upload(&id, Some(&sha)).unwrap(), (20_000, sha.clone()));
        assert_eq!(fs::read(root.join("r.bin")).unwrap(), data);

        // The same commit again: the receipt, nothing written twice. Another digest: refused.
        fs::write(root.join("r.bin"), b"changed after").unwrap();
        assert_eq!(mgr.commit_upload(&id, Some(&sha.to_lowercase())).unwrap(), (20_000, sha.clone()));
        assert_eq!(fs::read(root.join("r.bin")).unwrap(), b"changed after");
        assert!(mgr.commit_upload(&id, Some(&"0".repeat(64))).is_err());
        let done = mgr.upload_status(&id).unwrap();
        assert_eq!(done.state, "committed");
        assert_eq!(done.commit_sha256.as_deref(), Some(sha.as_str()));
        assert!(done.received.is_complete(20_000));

        // A stopped upload: aborted in its status, and a later commit publishes nothing.
        let id2 = mgr.init_upload(&root, "/s.bin", 10, true).unwrap();
        mgr.write_chunk(&id2, 0, 10, |sink| { sink(&[1u8; 10])?; Ok(10) }).unwrap();
        assert!(mgr.abort_upload(&id2));
        assert_eq!(mgr.upload_status(&id2).unwrap().state, "aborted");
        assert!(matches!(mgr.commit_upload(&id2, None), Err(FsError::Conflict(_))));
        assert!(!root.join("s.bin").exists());
        assert!(mgr.upload_status("never-seen").is_none());

        let mut r = ByteRanges::default();
        r.add(10, 20);
        r.add(30, 40);
        r.add(15, 32);
        assert_eq!(r.list(), &[(10, 40)]);
        assert_eq!(r.missing(50), vec![(0, 10), (40, 50)]);
        assert_eq!(ByteRanges::default().missing(0), Vec::<(u64, u64)>::new());
        let _ = fs::remove_dir_all(&tmp);
    }

    /// Build 75 review (FIX-03): while a commit hashes and publishes, the status goes open, committing,
    /// then committed or aborted, with no gap; a stop during the commit publishes nothing; a second
    /// commit at the same time is a conflict, not "not found".
    #[test]
    fn b75r_commit_status_has_no_gaps_and_a_stop_during_commit_wins() {
        let tmp = std::env::temp_dir().join(format!("nx-b75r-up-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&tmp).unwrap();
        let root = fs::canonicalize(&tmp).unwrap();
        let mgr = UploadManager::new();
        const SIZE: u64 = 96 << 20;
        let block = vec![7u8; 1 << 20];
        let fill = |id: &str| {
            for i in 0..(SIZE >> 20) {
                mgr.write_chunk(id, i << 20, 1 << 20, |sink| { sink(&block)?; Ok(1 << 20) }).unwrap();
            }
        };
        let rank = |st: Option<&str>| match st { Some("open") => 0, Some("committing") => 1, Some(_) => 2, None => 9 };

        // 1. A commit watched from another thread: every answer is a state, never None, never backwards.
        let id = mgr.init_upload(&root, "/big.bin", SIZE, true).unwrap();
        fill(&id);
        let done = std::sync::atomic::AtomicBool::new(false);
        let seen = std::thread::scope(|scope| {
            let watcher = scope.spawn(|| {
                let mut seen = Vec::new();
                while !done.load(Ordering::Relaxed) {
                    seen.push(mgr.upload_status(&id).map(|s| s.state));
                }
                seen.push(mgr.upload_status(&id).map(|s| s.state));
                seen
            });
            let second = scope.spawn(|| {
                // Wait until the first commit is under way, then try a second one.
                while mgr.upload_status(&id).map(|s| s.state) == Some("open") { std::hint::spin_loop(); }
                mgr.commit_upload(&id, None)
            });
            let first = mgr.commit_upload(&id, None);
            done.store(true, Ordering::Relaxed);
            assert!(first.is_ok(), "{first:?}");
            let second = second.join().unwrap();
            assert!(matches!(second, Ok(_) | Err(FsError::Conflict(_))), "second commit: {second:?}");
            watcher.join().unwrap()
        });
        assert!(seen.iter().all(|s| s.is_some()), "a gap in the status");
        assert!(seen.windows(2).all(|w| rank(w[0]) <= rank(w[1])), "status went backwards");
        assert_eq!(*seen.last().unwrap(), Some("committed"));
        assert_eq!(fs::metadata(root.join("big.bin")).unwrap().len(), SIZE);

        // 2. A stop while it commits: nothing published, the receipt keeps the real size.
        let id2 = mgr.init_upload(&root, "/stop.bin", SIZE, true).unwrap();
        fill(&id2);
        // The commit starts when the helper runs, and the helper waits only while the upload is open. Should the commit be
        // faster all the same, the test fails and doesn't wait for ever.
        let running = std::sync::Barrier::new(2);
        std::thread::scope(|scope| {
            let stopper = scope.spawn(|| {
                running.wait();
                while mgr.upload_status(&id2).map(|s| s.state) == Some("open") { std::hint::spin_loop(); }
                mgr.abort_upload(&id2)
            });
            running.wait();
            let result = mgr.commit_upload(&id2, None);
            assert!(stopper.join().unwrap(), "the stop was not taken during the commit");
            assert!(result.is_err(), "a stopped upload was published");
        });
        assert!(!root.join("stop.bin").exists());
        let st = mgr.upload_status(&id2).unwrap();
        assert_eq!((st.state, st.expected_size), ("aborted", SIZE));
        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn b75_sha256_file_stops_when_cancelled() {
        let dir = std::env::temp_dir().join(crate::crypto::generate_hex_id().unwrap());
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("big.bin");
        fs::write(&path, vec![7u8; 3 * 1024 * 1024 + 5]).unwrap();
        let (hex, n) = sha256_file(&path).unwrap();
        assert_eq!(n, 3 * 1024 * 1024 + 5);
        let mut h = Sha256::new();
        h.update(&vec![7u8; 3 * 1024 * 1024 + 5]);
        assert_eq!(hex, h.finalize_hex());
        let stop = AtomicBool::new(true);
        let err = sha256_file_cancellable(&path, Some(&stop)).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::Interrupted);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_late_destination_and_lost_move_response_keep_both_payloads() {
        let tmp=std::env::temp_dir().join(generate_hex_id().unwrap());
        fs::create_dir_all(&tmp).unwrap();
        let root=fs::canonicalize(&tmp).unwrap();
        let mgr=UploadManager::new();
        let id=mgr.init_upload(&root,"/late",0,true).unwrap();
        fs::write(root.join("late"),b"keep").unwrap();
        assert!(mgr.commit_upload(&id,None).is_err());
        assert_eq!(fs::read(root.join("late")).unwrap(),b"keep");
        fs::write(root.join("new"),b"new").unwrap();
        move_item(&root,"/late","/backup",false).unwrap();
        move_item(&root,"/new","/late",false).unwrap();
        assert!(move_item(&root,"/backup","/late",false).is_err());
        assert_eq!(fs::read(root.join("late")).unwrap(),b"new");
        assert_eq!(fs::read(root.join("backup")).unwrap(),b"keep");
        fs::remove_dir_all(tmp).unwrap();
    }

    #[test]
    fn path_jail_blocks_traversal_and_resolves_clean_paths() {
        let tmp = std::env::temp_dir().join(format!("nx-jail-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(tmp.join("sub")).unwrap();
        let root = fs::canonicalize(&tmp).unwrap();

        assert!(resolve_jailed_path(&root, "/../etc/passwd").is_err());
        assert!(resolve_jailed_path(&root, "/sub/../../outside").is_err());
        assert!(resolve_jailed_path(&root, "/bad\\slash").is_err());
        assert!(resolve_jailed_path(&root, "/bad\0null").is_err());

        let (norm, resolved) = resolve_jailed_path(&root, "///sub//newfile.txt").unwrap();
        assert_eq!(norm, "/sub/newfile.txt");
        assert_eq!(resolved, root.join("sub").join("newfile.txt"));

        let _ = fs::remove_dir_all(&tmp);
    }

    #[test]
    fn upload_manager_idempotent_retry_and_single_handle_commit_work() {
        let tmp = std::env::temp_dir().join(format!("nx-upm-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&tmp).unwrap();
        let root = fs::canonicalize(&tmp).unwrap();
        let mgr = UploadManager::new();

        let id = mgr.init_upload(&root, "/big.bin", 16384, true).unwrap();

        // Write second half, then write first half with corrupt bytes, then retry first half cleanly.
        let part2 = vec![0xBBu8; 8192];
        let bad_part1 = vec![0x11u8; 8192];
        let good_part1 = vec![0xAAu8; 8192];

        mgr.write_chunk(&id, 8192, 8192, |sink| {
            sink(&part2)?;
            Ok(part2.len() as u64)
        })
        .unwrap();
        mgr.write_chunk(&id, 0, 8192, |sink| {
            sink(&bad_part1)?;
            Ok(bad_part1.len() as u64)
        })
        .unwrap();
        // Idempotent retry overwrites offset 0 with clean bytes.
        mgr.write_chunk(&id, 0, 8192, |sink| {
            sink(&good_part1[..4096])?;
            sink(&good_part1[4096..])?;
            Ok(good_part1.len() as u64)
        })
        .unwrap();

        // 64-bit offset above declared size (>4 GiB) must be rejected without overflowing.
        assert!(mgr
            .write_chunk(&id, 5_368_709_120, 4096, |_| Ok(4096))
            .is_err());

        let mut expected = Vec::with_capacity(16384);
        expected.extend_from_slice(&good_part1);
        expected.extend_from_slice(&part2);
        let mut h = Sha256::new();
        h.update(&expected);
        let expected_sha = h.finalize_hex();

        let (sz, actual_sha) = mgr.commit_upload(&id, Some(&expected_sha)).unwrap();
        assert_eq!(sz, 16384);
        assert_eq!(actual_sha, expected_sha);
        assert_eq!(fs::read(root.join("big.bin")).unwrap(), expected);

        let _ = fs::remove_dir_all(&tmp);
    }

    // NX073-02 F1: the destination revision approved for Replace is checked on the PC.
    fn replace_root() -> (PathBuf, PathBuf) {
        let tmp = std::env::temp_dir().join(format!("nx-rev-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&tmp).unwrap();
        let root = fs::canonicalize(&tmp).unwrap();
        (tmp, root)
    }

    fn stamp_of(root: &Path, name: &str) -> String {
        let p = root.join(name);
        resource_stamp(&p, Some(&fs::symlink_metadata(&p).unwrap()))
    }

    fn no_staged_files(root: &Path) -> bool {
        fs::read_dir(root).unwrap().flatten()
            .all(|e| !e.file_name().to_string_lossy().starts_with(".NX-"))
    }

    #[test]
    fn f1_move_replaces_only_the_approved_destination() {
        let (tmp, root) = replace_root();
        fs::write(root.join("test.txt"), b"old").unwrap();
        fs::write(root.join(".NX-put-a"), b"new").unwrap();
        let rev = stamp_of(&root, "test.txt");
        assert!(move_item_expecting(&root, "/.NX-put-a", "/test.txt", true, Some(&rev)).unwrap());
        assert_eq!(fs::read(root.join("test.txt")).unwrap(), b"new");
        assert!(no_staged_files(&root));
        fs::remove_dir_all(tmp).unwrap();
    }

    #[test]
    fn f1_move_refuses_an_edited_deleted_recreated_or_folder_destination() {
        let (tmp, root) = replace_root();
        // Edited after approval.
        fs::write(root.join("a.txt"), b"old").unwrap();
        let rev = stamp_of(&root, "a.txt");
        fs::write(root.join("a.txt"), b"edited on the PC").unwrap();
        fs::write(root.join(".NX-put-a"), b"new").unwrap();
        let err = move_item_expecting(&root, "/.NX-put-a", "/a.txt", true, Some(&rev)).unwrap_err();
        assert!(matches!(err, FsError::PreconditionFailed(_)));
        assert_eq!(fs::read(root.join("a.txt")).unwrap(), b"edited on the PC");
        assert_eq!(fs::read(root.join(".NX-put-a")).unwrap(), b"new");

        // Deleted after approval: refused, not created as a new file.
        fs::write(root.join("b.txt"), b"old").unwrap();
        let rev = stamp_of(&root, "b.txt");
        fs::remove_file(root.join("b.txt")).unwrap();
        fs::write(root.join(".NX-put-b"), b"new").unwrap();
        let err = move_item_expecting(&root, "/.NX-put-b", "/b.txt", true, Some(&rev)).unwrap_err();
        assert!(matches!(err, FsError::PreconditionFailed(_)));
        assert!(!root.join("b.txt").exists());
        assert!(root.join(".NX-put-b").exists());

        // Recreated with the same bytes under the same name.
        fs::write(root.join("c.txt"), b"same").unwrap();
        let rev = stamp_of(&root, "c.txt");
        std::thread::sleep(Duration::from_millis(20));
        fs::write(root.join("c.tmp"), b"same").unwrap();
        fs::rename(root.join("c.tmp"), root.join("c.txt")).unwrap();
        fs::write(root.join(".NX-put-c"), b"new").unwrap();
        let err = move_item_expecting(&root, "/.NX-put-c", "/c.txt", true, Some(&rev)).unwrap_err();
        assert!(matches!(err, FsError::PreconditionFailed(_)));
        assert_eq!(fs::read(root.join("c.txt")).unwrap(), b"same");

        // A folder now stands at the approved name.
        fs::write(root.join("d"), b"old").unwrap();
        let rev = stamp_of(&root, "d");
        fs::remove_file(root.join("d")).unwrap();
        fs::create_dir(root.join("d")).unwrap();
        fs::write(root.join(".NX-put-d"), b"new").unwrap();
        let err = move_item_expecting(&root, "/.NX-put-d", "/d", true, Some(&rev)).unwrap_err();
        assert!(matches!(err, FsError::PreconditionFailed(_)));
        assert!(root.join("d").is_dir());
        fs::remove_dir_all(tmp).unwrap();
    }

    #[test]
    fn f1_malformed_revisions_are_rejected_not_ignored() {
        let (tmp, root) = replace_root();
        fs::write(root.join("a.txt"), b"old").unwrap();
        fs::write(root.join(".NX-put-a"), b"new").unwrap();
        let good = stamp_of(&root, "a.txt");
        let bad_values = ["".to_string(), "abc".into(), "zz".into(), "g".repeat(64), "a".repeat(63), "a".repeat(65)];
        for bad in &bad_values {
            let err = move_item_expecting(&root, "/.NX-put-a", "/a.txt", true, Some(bad.as_str())).unwrap_err();
            assert!(matches!(err, FsError::BadRequest(_)), "{bad:?}");
        }
        let err = move_item_expecting(&root, "/.NX-put-a", "/a.txt", false, Some(&good)).unwrap_err();
        assert!(matches!(err, FsError::BadRequest(_)));
        assert_eq!(fs::read(root.join("a.txt")).unwrap(), b"old");
        assert!(is_revision(&good));
        fs::remove_dir_all(tmp).unwrap();
    }

    #[test]
    fn f1_unpinned_move_keeps_its_old_behaviour() {
        let (tmp, root) = replace_root();
        fs::write(root.join("a.txt"), b"old").unwrap();
        fs::write(root.join(".NX-put-a"), b"new").unwrap();
        assert!(move_item(&root, "/.NX-put-a", "/a.txt", true).unwrap());
        assert_eq!(fs::read(root.join("a.txt")).unwrap(), b"new");
        fs::write(root.join(".NX-put-b"), b"two").unwrap();
        assert!(matches!(move_item(&root, "/.NX-put-b", "/a.txt", false), Err(FsError::Conflict(_))));
        fs::remove_dir_all(tmp).unwrap();
    }

    fn upload_bytes(mgr: &UploadManager, id: &str, bytes: &[u8]) {
        mgr.write_chunk(id, 0, bytes.len() as u64, |sink| { sink(bytes)?; Ok(bytes.len() as u64) }).unwrap();
    }

    #[test]
    fn f1_chunked_upload_checks_the_revision_at_init_and_commit() {
        let (tmp, root) = replace_root();
        let mgr = UploadManager::new();

        // Matching revision: replaced.
        fs::write(root.join("big.bin"), b"old").unwrap();
        let rev = stamp_of(&root, "big.bin");
        let id = mgr.init_upload_expecting(&root, "/big.bin", 4, true, Some(&rev)).unwrap();
        upload_bytes(&mgr, &id, b"new!");
        mgr.commit_upload(&id, None).unwrap();
        assert_eq!(fs::read(root.join("big.bin")).unwrap(), b"new!");

        // Changed before init: refused before anything is staged.
        let rev = stamp_of(&root, "big.bin");
        fs::write(root.join("big.bin"), b"edited").unwrap();
        let err = mgr.init_upload_expecting(&root, "/big.bin", 4, true, Some(&rev)).unwrap_err();
        assert!(matches!(err, FsError::PreconditionFailed(_)));
        assert!(no_staged_files(&root));

        // Deleted before init: refused, not created.
        let rev = stamp_of(&root, "big.bin");
        fs::remove_file(root.join("big.bin")).unwrap();
        let err = mgr.init_upload_expecting(&root, "/big.bin", 4, true, Some(&rev)).unwrap_err();
        assert!(matches!(err, FsError::PreconditionFailed(_)));
        assert!(!root.join("big.bin").exists());

        // Changed during the upload: refused at commit, PC copy and nothing staged left.
        fs::write(root.join("big.bin"), b"old").unwrap();
        let rev = stamp_of(&root, "big.bin");
        let id = mgr.init_upload_expecting(&root, "/big.bin", 4, true, Some(&rev)).unwrap();
        upload_bytes(&mgr, &id, b"new!");
        fs::write(root.join("big.bin"), b"edited during upload").unwrap();
        let err = mgr.commit_upload(&id, None).unwrap_err();
        assert!(matches!(err, FsError::PreconditionFailed(_)));
        assert_eq!(fs::read(root.join("big.bin")).unwrap(), b"edited during upload");
        assert!(no_staged_files(&root));

        // Malformed revision: rejected.
        assert!(matches!(mgr.init_upload_expecting(&root, "/big.bin", 4, true, Some("nope")),
            Err(FsError::BadRequest(_))));
        assert!(matches!(mgr.init_upload_expecting(&root, "/big.bin", 4, false, Some(&rev)),
            Err(FsError::BadRequest(_))));
        fs::remove_dir_all(tmp).unwrap();
    }

    #[test]
    fn nx073_03_pinned_init_refuses_a_file_that_became_a_folder_with_412() {
        let (tmp, root) = replace_root();
        let mgr = UploadManager::new();
        fs::write(root.join("big.bin"), b"old").unwrap();
        let rev = stamp_of(&root, "big.bin");
        fs::remove_file(root.join("big.bin")).unwrap();
        fs::create_dir(root.join("big.bin")).unwrap();
        fs::write(root.join("big.bin").join("inside.txt"), b"keep").unwrap();
        let err = mgr.init_upload_expecting(&root, "/big.bin", 4, true, Some(&rev)).unwrap_err();
        assert!(matches!(err, FsError::PreconditionFailed(_)), "{err:?}");
        assert!(no_staged_files(&root));
        assert!(root.join("big.bin").is_dir());
        assert_eq!(fs::read(root.join("big.bin").join("inside.txt")).unwrap(), b"keep");
        assert!(mgr.sessions.lock().unwrap().is_empty());
        fs::remove_dir_all(tmp).unwrap();
    }

    #[test]
    fn nx073_03_unpinned_init_keeps_its_original_responses() {
        let (tmp, root) = replace_root();
        let mgr = UploadManager::new();
        // A folder at the name: the same 409 Conflict as before.
        fs::create_dir(root.join("dir")).unwrap();
        let err = mgr.init_upload(&root, "/dir", 4, true).unwrap_err();
        assert!(matches!(err, FsError::Conflict(_)), "{err:?}");
        // An existing file without overwrite: 409 Conflict as before.
        fs::write(root.join("a.bin"), b"old").unwrap();
        let err = mgr.init_upload(&root, "/a.bin", 4, false).unwrap_err();
        assert!(matches!(err, FsError::Conflict(_)), "{err:?}");
        // A missing parent: 409 Conflict as before.
        let err = mgr.init_upload(&root, "/missing/a.bin", 4, true).unwrap_err();
        assert!(matches!(err, FsError::Conflict(_)), "{err:?}");
        assert!(no_staged_files(&root));
        // A plain new file still starts.
        assert!(mgr.init_upload(&root, "/new.bin", 4, false).is_ok());
        fs::remove_dir_all(tmp).unwrap();
    }

    #[test]
    fn f1_unpinned_commit_still_refuses_a_changed_destination_with_409() {
        let (tmp, root) = replace_root();
        let mgr = UploadManager::new();
        fs::write(root.join("big.bin"), b"old").unwrap();
        let id = mgr.init_upload(&root, "/big.bin", 4, true).unwrap();
        upload_bytes(&mgr, &id, b"new!");
        fs::write(root.join("big.bin"), b"edited during upload").unwrap();
        assert!(matches!(mgr.commit_upload(&id, None), Err(FsError::DestinationChanged(_))));
        assert_eq!(fs::read(root.join("big.bin")).unwrap(), b"edited during upload");
        fs::remove_dir_all(tmp).unwrap();
    }

    /// Build 85: another program writes into the file, or swaps it, after its bytes were compared. It never gets the name.
    #[test]
    fn b85_an_upload_that_another_program_touches_gets_no_name() {
        let (tmp, root) = replace_root();
        let mgr = UploadManager::new();
        let hidden = || fs::read_dir(&root).unwrap().map(|e| e.unwrap().path()).find(|p| p.file_name().unwrap().to_string_lossy().starts_with(".NX-up-"));
        let later = |f: &File| f.set_modified(SystemTime::now() + Duration::from_secs(60)).unwrap();
        // `stops` is asked a second time between the reading and the publishing.
        type Touch<'a> = &'a dyn Fn(&Path);
        let upload = |touch: Touch| {
            fs::write(root.join("a.bin"), b"old").unwrap();
            let id = mgr.init_upload(&root, "/a.bin", 4, true).unwrap();
            upload_bytes(&mgr, &id, b"new!");
            let asked = std::cell::Cell::new(0);
            mgr.commit_upload_if(&id, None, &|| {
                asked.set(asked.get() + 1);
                if asked.get() == 2 { touch(&hidden().unwrap()); }
                None
            })
        };
        let touches: [Touch; 3] = [
            &|p| { fs::write(p, b"bad!").unwrap(); later(&OpenOptions::new().write(true).open(p).unwrap()) },
            &|p| { fs::remove_file(p).unwrap(); fs::write(p, b"another file").unwrap() },
            &|p| fs::remove_file(p).unwrap(),
        ];
        for (n, touch) in touches.iter().enumerate() {
            let end = upload(touch);
            assert!(matches!(&end, Err(FsError::Io(e)) if e.to_string() == UPLOAD_TOUCHED), "{n}: {end:?}");
            assert_eq!(fs::read(root.join("a.bin")).unwrap(), b"old", "{n}");
            assert!(hidden().is_none(), "{n}: nothing is left");
        }
        // Only its time: the bytes are read again and are right.
        upload(&|p| later(&OpenOptions::new().write(true).open(p).unwrap())).unwrap();
        assert_eq!(fs::read(root.join("a.bin")).unwrap(), b"new!");
        fs::remove_dir_all(tmp).unwrap();
    }

    /// Build 87: a WebDAV copy that may not end any more gets no name, nothing of it stays, and the file that was there is untouched.
    #[test]
    fn b87_a_copy_asks_once_more_before_it_gets_its_name() {
        let dir = std::env::temp_dir().join(format!("nx-copyitem-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let root = fs::canonicalize(&dir).unwrap();
        for (name, text) in [("a.txt", "new"), ("old.txt", "old")] { fs::write(root.join(name), text).unwrap(); }
        for (to, replaces) in [("/old.txt", true), ("/free.txt", false)] {
            let asked = std::cell::Cell::new(None);
            let stops = |r: bool| { asked.set(Some((r, fs::read_dir(&root).unwrap().count()))); Some(NARROWED) };
            assert!(matches!(copy_item(&root, "/a.txt", to, true, &stops), Err(FsError::Forbidden(m)) if &*m == NARROWED));
            assert_eq!(asked.get(), Some((replaces, 3)), "{to}: the copy is there when it is asked");
        }
        assert_eq!((fs::read_dir(&root).unwrap().count(), fs::read(root.join("old.txt")).unwrap()), (2, b"old".to_vec()));
        assert!(copy_item(&root, "/a.txt", "/old.txt", true, &|_| None).unwrap());
        assert_eq!(fs::read(root.join("old.txt")).unwrap(), b"new");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Build 76 review (B76-03): an upload whose iPhone loses access publishes nothing, whether access
    /// ends before the commit starts or while the file is being checked.
    #[test]
    fn b76_03_commit_after_access_ends_publishes_nothing() {
        let tmp = std::env::temp_dir().join(format!("nx-b76-03-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&tmp).unwrap();
        let root = fs::canonicalize(&tmp).unwrap();
        let mgr = UploadManager::new();
        let data = vec![9u8; 50_000];

        let id = mgr.init_upload(&root, "/before.bin", data.len() as u64, true).unwrap();
        mgr.write_chunk(&id, 0, 50_000, |sink| { sink(&data)?; Ok(50_000) }).unwrap();
        assert!(matches!(mgr.commit_upload_if(&id, None, &|| Some(WITHDRAWN)), Err(FsError::Forbidden(m)) if &*m == WITHDRAWN));
        assert!(!root.join("before.bin").exists());

        // Allowed when the commit starts, withdrawn by the time hashing ends.
        let id = mgr.init_upload(&root, "/during.bin", data.len() as u64, true).unwrap();
        mgr.write_chunk(&id, 0, 50_000, |sink| { sink(&data)?; Ok(50_000) }).unwrap();
        let asked = std::sync::atomic::AtomicUsize::new(0);
        let stops = || (asked.fetch_add(1, std::sync::atomic::Ordering::SeqCst) > 0).then_some(WITHDRAWN);
        assert!(matches!(mgr.commit_upload_if(&id, None, &stops), Err(FsError::Forbidden(_))));
        assert!(asked.load(std::sync::atomic::Ordering::SeqCst) >= 2, "checked again after hashing");
        assert!(!root.join("during.bin").exists());

        // Still allowed: published as before.
        let id = mgr.init_upload(&root, "/kept.bin", data.len() as u64, true).unwrap();
        mgr.write_chunk(&id, 0, 50_000, |sink| { sink(&data)?; Ok(50_000) }).unwrap();
        assert!(mgr.commit_upload_if(&id, None, &|| None).is_ok());
        assert_eq!(fs::read(root.join("kept.bin")).unwrap(), data);
        fs::remove_dir_all(tmp).unwrap();
    }

    #[test]
    fn b83_measure_directory_partial_cases() {
        let tmp = std::env::temp_dir().join(format!("nx-b83-measure-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(tmp.join("blocked")).unwrap();
        fs::write(tmp.join("ok.bin"), vec![1u8; 1024]).unwrap();
        let root = fs::canonicalize(&tmp).unwrap();
        let blocked = root.join("blocked");

        // 1. Readable tree: complete is true.
        let full = measure_directory(&root, "/").unwrap();
        assert_eq!((full.bytes, full.files, full.folders, full.complete), (1024, 1, 1, true));

        // 2. Unreadable nested subfolder: counts what it can read and marks complete = false.
        let partial = measure_directory_with(
            &root,
            "/",
            MAX_MEASURE_FOLDERS,
            |p| {
                if p == blocked {
                    Err(io::Error::new(io::ErrorKind::PermissionDenied, "denied"))
                } else {
                    fs::read_dir(p)
                }
            },
            |p| fs::symlink_metadata(p),
        )
        .unwrap();
        assert_eq!((partial.bytes, partial.files, partial.folders, partial.complete), (1024, 1, 1, false));

        // 3. Unreadable target folder itself: stays an error.
        let err = measure_directory_with(
            &root,
            "/",
            MAX_MEASURE_FOLDERS,
            |p| {
                if p == root {
                    Err(io::Error::new(io::ErrorKind::PermissionDenied, "denied"))
                } else {
                    fs::read_dir(p)
                }
            },
            |p| fs::symlink_metadata(p),
        )
        .unwrap_err();
        assert!(matches!(err, FsError::Forbidden(_)), "{err:?}");

        // 4. Item disappears while counting: skipped, complete = false.
        let vanish = root.join("vanish.bin");
        fs::write(&vanish, b"gone").unwrap();
        let vanished = measure_directory_with(
            &root,
            "/",
            MAX_MEASURE_FOLDERS,
            |p| fs::read_dir(p),
            |p| {
                if p == vanish {
                    let _ = fs::remove_file(p);
                }
                fs::symlink_metadata(p)
            },
        )
        .unwrap();
        assert_eq!((vanished.bytes, vanished.files, vanished.folders, vanished.complete), (1024, 1, 1, false));

        // 5. More folders than the limit: stops and marks complete = false.
        fs::create_dir_all(root.join("sub1")).unwrap();
        fs::create_dir_all(root.join("sub2")).unwrap();
        fs::create_dir_all(root.join("sub3")).unwrap();
        // root + blocked + sub1 + sub2 + sub3 = 5 directories total.
        let at_limit = measure_directory_with(&root, "/", 5, |p| fs::read_dir(p), |p| fs::symlink_metadata(p)).unwrap();
        assert!(at_limit.complete);
        let over_limit = measure_directory_with(&root, "/", 3, |p| fs::read_dir(p), |p| fs::symlink_metadata(p)).unwrap();
        assert!(!over_limit.complete);
        assert_eq!(over_limit.files, 1);
        assert_eq!(over_limit.bytes, 1024);

        let _ = fs::remove_dir_all(&tmp);
    }

    #[cfg(unix)]
    #[test]
    fn b83_measure_directory_unix_unreadable_subfolder_and_root() {
        use std::os::unix::fs::PermissionsExt;
        let tmp = std::env::temp_dir().join(format!("nx-b83-chmod-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(tmp.join("blocked")).unwrap();
        fs::write(tmp.join("ok.bin"), vec![1u8; 1024]).unwrap();
        fs::set_permissions(tmp.join("blocked"), fs::Permissions::from_mode(0o000)).unwrap();
        let root = fs::canonicalize(&tmp).unwrap();
        let nested = measure_directory(&root, "/");
        let direct = measure_directory(&root, "/blocked");
        let _ = fs::set_permissions(tmp.join("blocked"), fs::Permissions::from_mode(0o700));
        let _ = fs::remove_dir_all(&tmp);

        let m = nested.expect("unreadable subfolder must return partial measure");
        assert_eq!((m.bytes, m.files, m.folders, m.complete), (1024, 1, 1, false));
        assert!(matches!(direct, Err(FsError::Forbidden(_))), "{direct:?}");
    }

    #[test]
    fn b83_sha256_reader_until_stops_immediately_on_cancel() {
        let dir = std::env::temp_dir().join(format!("nx-sha-cancel-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("big.bin");
        fs::write(&path, vec![0xABu8; 3 * 1024 * 1024]).unwrap();
        let mut f = File::open(&path).unwrap();
        let calls = std::cell::Cell::new(0usize);
        let err = sha256_reader_until(&mut f, || {
            let n = calls.get();
            calls.set(n + 1);
            n >= 1
        }).unwrap_err();
        assert_eq!(err.kind(), io::ErrorKind::Interrupted);
        assert_eq!(calls.get(), 2, "must stop right after the first 1 MiB read");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn b83_write_chunk_separates_body_ended_from_disk_error() {
        let dir = std::env::temp_dir().join(format!("nx-wc-err-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let canonical = fs::canonicalize(&dir).unwrap();
        let mgr = UploadManager::new();
        let id = mgr.init_upload(&canonical, "/test.bin", 1024, false).unwrap();

        // 1. Network EOF while reading request body -> FsError::BodyEnded ("body_ended").
        let e1 = mgr.write_chunk(&id, 0, 512, |sink| {
            sink(b"hello")?;
            Err(io::Error::new(io::ErrorKind::UnexpectedEof, "client closed early"))
        }).unwrap_err();
        assert_eq!(e1.reason(), "body_ended");

        // 2. Network read timeout -> FsError::TimedOut ("timed_out").
        let e2 = mgr.write_chunk(&id, 0, 512, |_| {
            Err(io::Error::new(io::ErrorKind::TimedOut, "socket timed out"))
        }).unwrap_err();
        assert_eq!(e2.reason(), "timed_out");

        // 3. Simulated disk write failure (closed handle / read-only file) -> reason is NOT body_ended.
        let id2 = mgr.init_upload(&canonical, "/disk.bin", 1024, false).unwrap();
        {
            let map = mgr.sessions.lock().unwrap();
            let s = map.get(&id2).unwrap();
            // Replace handle with read-only file so write_all triggers a real OS disk write error.
            let ro = File::open(&s.staged_path).unwrap();
            *s.file.lock().unwrap() = Some(ro);
        }
        let e3 = mgr.write_chunk(&id2, 0, 512, |sink| {
            sink(b"write-fails-on-disk")?;
            Ok(19)
        }).unwrap_err();
        assert_eq!(e3.reason(), "disk");

        mgr.abort_upload(&id);
        mgr.abort_upload(&id2);
        let _ = fs::remove_dir_all(&dir);
    }

    /// Build 83 (repair 2.1): 10,000 slices of 0.2 ms add up to exactly 2,000 ms (not 0 ms).
    #[test]
    fn b83_r21_submillisecond_slices_accumulate_exactly() {
        let mut m = ReceiveMetrics::new();
        let now = Instant::now();
        for _ in 0..10_000 {
            let stalled = m.record_slice(16_384, Duration::from_micros(200), Duration::from_micros(50), Duration::from_micros(100), now);
            assert!(!stalled);
        }
        assert_eq!(m.write_ms(), 2_000, "10,000 x 0.2 ms must equal 2,000 ms");
        assert_eq!(m.lock_wait_ms(), 500, "10,000 x 0.05 ms must equal 500 ms");
    }

    /// Build 83 (repair 2.2): holding the file lock while bytes are already buffered must NOT inflate max_read_gap_ms.
    #[test]
    fn b83_r22_slow_lock_does_not_inflate_read_gap() {
        let dir = std::env::temp_dir().join(format!("nx-b83-r22-{}", crate::crypto::generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let mgr = UploadManager::new();
        let id = mgr.init_upload(&dir, "/lockgap.bin", 32_768, true).unwrap();
        let session = mgr.sessions.lock().unwrap().get(&id).unwrap().clone();

        // Hold the file lock for 220 ms while the writer already has slices ready in memory.
        let holder = session.clone();
        let t = std::thread::spawn(move || {
            let _g = holder.file.lock().unwrap();
            std::thread::sleep(Duration::from_millis(220));
        });
        std::thread::sleep(Duration::from_millis(25));

        let payload = vec![0x5Au8; 16_384];
        mgr.write_chunk(&id, 0, 32_768, |sink| {
            sink(&payload)?;
            sink(&payload)?;
            Ok(32_768)
        }).unwrap();
        t.join().unwrap();

        let m = session.metrics.lock().unwrap();
        assert!(m.lock_wait_ms() >= 120, "lock wait should reflect the held file lock, got {} ms", m.lock_wait_ms());
        assert!(m.max_read_gap_ms < 100, "read gap must NOT include lock/disk wait, got {} ms", m.max_read_gap_ms);

        let _ = fs::remove_dir_all(&dir);
    }

    /// Build 83 (repairs 2.5 & 2.7): PC piece_failed omits unknown attempt, incident includes network kind & speed,
    /// and a 10 s read gap triggers stall_10s.
    #[test]
    fn b83_r25_r27_piece_failed_omits_attempt_and_incidents_carry_network_and_stall() {
        // 1. 10-second read gap triggers stall detection on ReceiveMetrics.
        let mut m = ReceiveMetrics::new();
        let now = Instant::now();
        assert!(!m.record_slice(16_384, Duration::from_millis(1), Duration::ZERO, Duration::from_millis(9_999), now));
        assert!(m.record_slice(16_384, Duration::from_millis(1), Duration::ZERO, Duration::from_secs(10), now));
        assert_eq!(m.max_read_gap_ms, 10_000);

        // 2. UploadSession failure logs piece_failed without `attempt` and incident with network kind & link_mbps.
        let dir = std::env::temp_dir().join(format!("nx-b83-r27-{}", crate::crypto::generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let mgr = UploadManager::new();
        let id = mgr.init_upload(&dir, "/netinc.bin", 65_536, true).unwrap();
        let op = crate::crypto::generate_hex_id().unwrap();
        mgr.set_operation(&id, &op);
        mgr.set_network(&id, "wifi", Some(866), Road::Network, None);

        let err = mgr.write_chunk(&id, 0, 65_536, |sink| {
            sink(&[1u8; 4096])?;
            Err(io::Error::new(io::ErrorKind::UnexpectedEof, "dropped"))
        }).unwrap_err();
        assert!(matches!(err, FsError::BodyEnded(_)));

        let rows: Vec<serde_json::Value> = crate::nxlog::rows()
            .unwrap_or_default()
            .iter()
            .filter_map(|l| serde_json::from_str(l).ok())
            .filter(|v: &serde_json::Value| v["operation"].as_str() == Some(op.as_str()))
            .collect();
        let pf = rows.iter().find(|r| r["stage"] == "piece_failed").expect("piece_failed recorded");
        assert!(pf["data"].get("attempt").is_none(), "PC piece_failed must omit unknown attempt: {pf}");
        assert_eq!(pf["data"]["received"], 4096);
        assert_eq!(pf["data"]["reason"], "body_ended");

        let inc = rows.iter().find(|r| r["stage"] == "incident").expect("incident recorded");
        assert_eq!(inc["data"]["kind"], "wifi");
        assert_eq!(inc["data"]["link_mbps"], 866);
        assert_eq!(inc["data"]["reason"], "body_ended");

        let _ = fs::remove_dir_all(&dir);
    }

}
