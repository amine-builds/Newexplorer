//! Build 62: archives in the PC app. ZIP, 7Z, RAR, TAR and TGZ open like folders (read-only), single
//! files inside them open in the viewer, and selected items (or everything) extract as a job.
//! Passwords for ZIP, 7Z and RAR stay in the engine's memory until it closes; they never go in an
//! address. Since build 67 ISO files open the same way: ISO 9660 and Joliet discs are read here
//! (iso9660.rs); discs that keep their files only in UDF are mounted by Windows without a drive
//! letter, so no Explorer window opens, and read from that hidden volume.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::jobs::SharedJobs;
use crate::pc_files::{arg, body_json, dos_to_system, safe_parts, shown, str_list, unique_in, Reply};
use crate::protocol::HttpRequestHead;

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Kind {
    Zip,
    SevenZ,
    Rar,
    Tar,
    TarGz,
    Iso,
}

/// Which kind of archive a file is, by its name.
pub fn kind_of(path: &Path) -> Option<Kind> {
    let n = path.file_name()?.to_string_lossy().to_ascii_lowercase();
    if n.ends_with(".tar.gz") || n.ends_with(".tgz") {
        return Some(Kind::TarGz);
    }
    match n.rsplit('.').next()? {
        "zip" => Some(Kind::Zip),
        "7z" => Some(Kind::SevenZ),
        "rar" => Some(Kind::Rar),
        "tar" => Some(Kind::Tar),
        "iso" => Some(Kind::Iso),
        _ => None,
    }
}

#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    /// The path inside the archive, with "/" between folders, made safe.
    pub name: String,
    pub dir: bool,
    pub size: u64,
    pub mtime: Option<u64>,
    pub encrypted: bool,
}

#[derive(Debug)]
pub enum ArcError {
    /// The archive (or the item) needs its password, and none was given.
    Password,
    /// The password that was given didn't open it.
    WrongPassword,
    Stopped,
    Other(String),
}

impl std::fmt::Display for ArcError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ArcError::Password => f.write_str("This archive needs its password."),
            ArcError::WrongPassword => f.write_str("That password didn't work, or the archive is damaged."),
            ArcError::Stopped => f.write_str("Cancelled"),
            ArcError::Other(m) => f.write_str(m),
        }
    }
}

impl From<io::Error> for ArcError {
    fn from(e: io::Error) -> Self {
        if e.kind() == io::ErrorKind::Interrupted {
            ArcError::Stopped
        } else {
            ArcError::Other(e.to_string())
        }
    }
}

fn zerr(e: zip::result::ZipError) -> ArcError {
    match e {
        zip::result::ZipError::InvalidPassword => ArcError::WrongPassword,
        zip::result::ZipError::Io(e) => e.into(),
        other => {
            let m = other.to_string();
            if m.to_ascii_lowercase().contains("password") {
                ArcError::Password
            } else {
                ArcError::Other(format!("This ZIP can't be read: {m}"))
            }
        }
    }
}

fn serr(e: sevenz_rust2::Error) -> ArcError {
    match e {
        sevenz_rust2::Error::PasswordRequired => ArcError::Password,
        sevenz_rust2::Error::MaybeBadPassword(_) => ArcError::WrongPassword,
        other => ArcError::Other(format!("This 7Z can't be read: {other}")),
    }
}

fn rerr(e: unrar::error::UnrarError) -> ArcError {
    use unrar::error::Code;
    match e.code {
        Code::MissingPassword => ArcError::Password,
        Code::BadPassword => ArcError::WrongPassword,
        _ => ArcError::Other(format!("This RAR can't be read: {e}")),
    }
}

/// "a\b/./c" as "a/b/c"; None for names that try to leave the archive's folder.
fn clean(name: &str) -> Option<String> {
    safe_parts(name).map(|p| p.join("/"))
}

fn dos_secs(date: u16, time: u16) -> Option<u64> {
    dos_to_system(time, date).and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_secs())
}

fn sys_secs(t: SystemTime) -> Option<u64> {
    t.duration_since(UNIX_EPOCH).ok().map(|d| d.as_secs())
}

// MARK: - Passwords, kept in memory only

fn passwords() -> &'static Mutex<HashMap<PathBuf, String>> {
    static P: OnceLock<Mutex<HashMap<PathBuf, String>>> = OnceLock::new();
    P.get_or_init(|| Mutex::new(HashMap::new()))
}

pub fn password_for(path: &Path) -> Option<String> {
    passwords().lock().unwrap().get(path).cloned()
}

fn remember(path: &Path, pw: &str) {
    passwords().lock().unwrap().insert(path.to_path_buf(), pw.to_string());
}

// MARK: - Listing

const MAX_ENTRIES: usize = 500_000;

pub fn list(path: &Path, pw: Option<&str>) -> Result<Vec<Entry>, ArcError> {
    let kind = kind_of(path).ok_or_else(|| ArcError::Other("This isn't an archive the app can open.".into()))?;
    let mut out = match kind {
        Kind::Zip => list_zip(path)?,
        Kind::SevenZ => list_7z(path, pw)?,
        Kind::Rar => list_rar(path, pw)?,
        Kind::Tar => list_tar(BufReader::new(File::open(path)?))?,
        Kind::TarGz => list_tar(flate2::read::GzDecoder::new(BufReader::new(File::open(path)?)))?,
        Kind::Iso => list_iso(path)?,
    };
    add_implied_folders(&mut out);
    Ok(out)
}

/// Some archives only list files; their folders are added so every level can be opened.
fn add_implied_folders(items: &mut Vec<Entry>) {
    let mut have: std::collections::HashSet<String> = items.iter().filter(|e| e.dir).map(|e| e.name.clone()).collect();
    let mut more = Vec::new();
    for e in items.iter() {
        let mut parts: Vec<&str> = e.name.split('/').collect();
        parts.pop();
        let mut acc = String::new();
        for p in parts {
            if !acc.is_empty() {
                acc.push('/');
            }
            acc.push_str(p);
            if have.insert(acc.clone()) {
                more.push(Entry { name: acc.clone(), dir: true, size: 0, mtime: None, encrypted: false });
            }
        }
    }
    // A name listed twice (a folder and its implied twin, or a file added twice) shows once.
    let mut seen = std::collections::HashSet::new();
    items.retain(|e| seen.insert((e.name.clone(), e.dir)));
    items.extend(more);
}

fn list_zip(path: &Path) -> Result<Vec<Entry>, ArcError> {
    let mut z = zip::ZipArchive::new(BufReader::new(File::open(path)?)).map_err(zerr)?;
    let mut out = Vec::new();
    for i in 0..z.len().min(MAX_ENTRIES) {
        let f = z.by_index_raw(i).map_err(zerr)?;
        let Some(name) = f.name().ok().and_then(|n| clean(&n)) else { continue };
        let mtime = f.last_modified().and_then(|d| dos_secs(d.datepart(), d.timepart()));
        out.push(Entry { name, dir: f.is_dir(), size: f.size(), mtime, encrypted: f.encrypted() });
    }
    Ok(out)
}

fn seven_pw(pw: Option<&str>) -> sevenz_rust2::Password {
    pw.map(sevenz_rust2::Password::new).unwrap_or_else(sevenz_rust2::Password::empty)
}

fn list_7z(path: &Path, pw: Option<&str>) -> Result<Vec<Entry>, ArcError> {
    let a = sevenz_rust2::Archive::open_with_password(path, &seven_pw(pw)).map_err(serr)?;
    let mut out = Vec::new();
    for (i, f) in a.files.iter().enumerate().take(MAX_ENTRIES) {
        if f.is_anti_item {
            continue;
        }
        let Some(name) = clean(&f.name) else { continue };
        let mtime = if f.has_last_modified_date { sys_secs(SystemTime::from(f.last_modified_date)) } else { None };
        out.push(Entry { name, dir: f.is_directory, size: f.size, mtime, encrypted: a.is_file_encrypted(i) });
    }
    Ok(out)
}

fn rar_open<'a>(path: &'a Path, pw: Option<&'a str>) -> unrar::Archive<'a> {
    match pw {
        Some(pw) => unrar::Archive::with_password(path, pw.as_bytes()),
        None => unrar::Archive::new(path),
    }
}

fn list_rar(path: &Path, pw: Option<&str>) -> Result<Vec<Entry>, ArcError> {
    let open = rar_open(path, pw).open_for_listing().map_err(rerr)?;
    let mut out = Vec::new();
    for h in open {
        let h = h.map_err(rerr)?;
        let Some(name) = clean(&h.filename.to_string_lossy()) else { continue };
        out.push(Entry {
            name,
            dir: h.is_directory(),
            size: h.unpacked_size,
            mtime: dos_secs((h.file_time >> 16) as u16, h.file_time as u16),
            encrypted: h.is_encrypted(),
        });
        if out.len() >= MAX_ENTRIES {
            break;
        }
    }
    Ok(out)
}

fn list_tar<R: Read>(r: R) -> Result<Vec<Entry>, ArcError> {
    let mut a = tar::Archive::new(r);
    let mut out = Vec::new();
    for e in a.entries()? {
        let e = e?;
        let t = e.header().entry_type();
        if !(t.is_file() || t.is_dir()) {
            continue;
        }
        let Some(name) = e.path().ok().and_then(|p| clean(&p.to_string_lossy())) else { continue };
        out.push(Entry { name, dir: t.is_dir(), size: e.header().size().unwrap_or(0), mtime: e.header().mtime().ok(), encrypted: false });
        if out.len() >= MAX_ENTRIES {
            break;
        }
    }
    Ok(out)
}

// MARK: - Extracting

/// Where each item goes, and how the work is reported.
pub struct Sink<'a> {
    /// The output path for an item, or None to leave it.
    pub want: &'a dyn Fn(&str, bool) -> Option<PathBuf>,
    /// Bytes written for an item.
    pub progress: &'a dyn Fn(&str, u64),
    /// True once the work should stop.
    pub stop: &'a dyn Fn() -> bool,
}

fn copy_out(r: &mut dyn Read, out: &Path, name: &str, sink: &Sink) -> Result<(), ArcError> {
    if let Some(d) = out.parent() {
        fs::create_dir_all(d)?;
    }
    let mut f = File::create(out)?;
    let mut buf = vec![0u8; 256 * 1024];
    let res = (|| -> Result<(), ArcError> {
        loop {
            if (sink.stop)() {
                return Err(ArcError::Stopped);
            }
            let n = r.read(&mut buf)?;
            if n == 0 {
                return Ok(());
            }
            f.write_all(&buf[..n])?;
            (sink.progress)(name, n as u64);
        }
    })();
    if res.is_err() {
        drop(f);
        let _ = fs::remove_file(out);
    }
    res
}

/// Writes the items `sink.want` asks for. Returns how many files were written.
pub fn extract(path: &Path, pw: Option<&str>, sink: &Sink) -> Result<usize, ArcError> {
    match kind_of(path).ok_or_else(|| ArcError::Other("This isn't an archive the app can open.".into()))? {
        Kind::Zip => extract_zip(path, pw, sink),
        Kind::SevenZ => extract_7z(path, pw, sink),
        Kind::Rar => extract_rar(path, pw, sink),
        Kind::Tar => extract_tar(BufReader::new(File::open(path)?), sink),
        Kind::TarGz => extract_tar(flate2::read::GzDecoder::new(BufReader::new(File::open(path)?)), sink),
        Kind::Iso => extract_iso(path, sink),
    }
}

// MARK: - ISO (build 67)

/// Where an ISO's files are read from: the ISO itself, or the hidden volume Windows mounted for a UDF disc.
enum IsoSource {
    Read(Vec<crate::iso9660::IsoItem>),
    Mounted(PathBuf),
}

fn iso_source(path: &Path) -> Result<IsoSource, ArcError> {
    match crate::iso9660::list(path) {
        Ok(items) => Ok(IsoSource::Read(items)),
        Err(crate::iso9660::IsoError::UdfOnly) => mount_hidden(path).map(IsoSource::Mounted).map_err(|m| ArcError::Other(format!("Couldn't open this UDF disc: {m}"))),
        Err(e) => Err(ArcError::Other(e.to_string())),
    }
}

/// Lists a mounted volume's folders and files, as archive entries.
fn walk_volume(root: &Path, mut each: impl FnMut(String, &Path, &fs::Metadata) -> Result<(), ArcError>) -> Result<(), ArcError> {
    let mut todo = vec![(root.to_path_buf(), String::new(), 0usize)];
    let mut count = 0usize;
    while let Some((dir, prefix, depth)) = todo.pop() {
        let Ok(rd) = fs::read_dir(&dir) else { continue };
        for e in rd.flatten() {
            let Ok(md) = e.metadata() else { continue };
            let n = e.file_name().to_string_lossy().into_owned();
            let name = if prefix.is_empty() { n } else { format!("{prefix}/{n}") };
            let Some(name) = clean(&name) else { continue };
            count += 1;
            if count > MAX_ENTRIES {
                return Ok(());
            }
            if md.is_dir() && depth < 64 {
                todo.push((e.path(), name.clone(), depth + 1));
            }
            each(name, &e.path(), &md)?;
        }
    }
    Ok(())
}

fn list_iso(path: &Path) -> Result<Vec<Entry>, ArcError> {
    match iso_source(path)? {
        IsoSource::Read(items) => Ok(items
            .into_iter()
            .filter_map(|i| Some(Entry { name: clean(&i.name)?, dir: i.dir, size: i.size, mtime: i.mtime, encrypted: false }))
            .collect()),
        IsoSource::Mounted(root) => {
            let mut out = Vec::new();
            walk_volume(&root, |name, _, md| {
                out.push(Entry { name, dir: md.is_dir(), size: if md.is_dir() { 0 } else { md.len() }, mtime: md.modified().ok().and_then(sys_secs), encrypted: false });
                Ok(())
            })?;
            Ok(out)
        }
    }
}

fn extract_iso(path: &Path, sink: &Sink) -> Result<usize, ArcError> {
    let mut n = 0;
    match iso_source(path)? {
        IsoSource::Read(items) => {
            for i in &items {
                let Some(name) = clean(&i.name) else { continue };
                let Some(out) = (sink.want)(&name, i.dir) else { continue };
                if i.dir {
                    fs::create_dir_all(&out)?;
                    continue;
                }
                copy_out(&mut crate::iso9660::open_item(path, i)?, &out, &name, sink)?;
                n += 1;
            }
        }
        IsoSource::Mounted(root) => {
            walk_volume(&root, |name, from, md| {
                let Some(out) = (sink.want)(&name, md.is_dir()) else { return Ok(()) };
                if md.is_dir() {
                    fs::create_dir_all(&out)?;
                    return Ok(());
                }
                copy_out(&mut File::open(from)?, &out, &name, sink)?;
                n += 1;
                Ok(())
            })?;
        }
    }
    Ok(n)
}

fn extract_zip(path: &Path, pw: Option<&str>, sink: &Sink) -> Result<usize, ArcError> {
    let mut z = zip::ZipArchive::new(BufReader::new(File::open(path)?)).map_err(zerr)?;
    let mut n = 0;
    for i in 0..z.len() {
        let (name, dir, enc) = {
            let f = z.by_index_raw(i).map_err(zerr)?;
            (f.name().ok().and_then(|x| clean(&x)), f.is_dir(), f.encrypted())
        };
        let Some(name) = name else { continue };
        let Some(out) = (sink.want)(&name, dir) else { continue };
        if dir {
            fs::create_dir_all(&out)?;
            continue;
        }
        let mut f = if enc {
            let pw = pw.ok_or(ArcError::Password)?;
            z.by_index_decrypt(i, pw.as_bytes()).map_err(zerr)?
        } else {
            z.by_index(i).map_err(zerr)?
        };
        match copy_out(&mut f, &out, &name, sink) {
            Err(ArcError::Other(_)) if enc => return Err(ArcError::WrongPassword),
            Err(e) => return Err(e),
            Ok(()) => n += 1,
        }
    }
    Ok(n)
}

fn extract_7z(path: &Path, pw: Option<&str>, sink: &Sink) -> Result<usize, ArcError> {
    let mut r = sevenz_rust2::ArchiveReader::open(path, seven_pw(pw)).map_err(serr)?;
    let encrypted = (0..r.archive().files.len()).any(|i| r.archive().is_file_encrypted(i));
    if encrypted && pw.is_none() {
        return Err(ArcError::Password);
    }
    let mut n = 0;
    let mut fail: Option<ArcError> = None;
    let res = r.for_each_entries_with_decision(|e, rd| {
        use sevenz_rust2::EntryDecision;
        if (sink.stop)() {
            fail = Some(ArcError::Stopped);
            return Ok(EntryDecision::Stop);
        }
        let Some(name) = clean(&e.name) else { return Ok(EntryDecision::Continue) };
        let Some(out) = (sink.want)(&name, e.is_directory) else { return Ok(EntryDecision::Continue) };
        if e.is_directory {
            if let Err(err) = fs::create_dir_all(&out) {
                fail = Some(err.into());
                return Ok(EntryDecision::Stop);
            }
            return Ok(EntryDecision::Continue);
        }
        match copy_out(rd, &out, &name, sink) {
            Ok(()) => {
                n += 1;
                Ok(EntryDecision::Continue)
            }
            Err(err) => {
                fail = Some(match err {
                    ArcError::Other(_) if encrypted => ArcError::WrongPassword,
                    other => other,
                });
                Ok(EntryDecision::Stop)
            }
        }
    });
    if let Some(f) = fail {
        return Err(f);
    }
    res.map_err(serr)?;
    Ok(n)
}

fn extract_rar(path: &Path, pw: Option<&str>, sink: &Sink) -> Result<usize, ArcError> {
    use unrar::error::Code;
    let mut open = rar_open(path, pw).open_for_processing().map_err(rerr)?;
    let mut n = 0;
    while let Some(h) = open.read_header().map_err(rerr)? {
        if (sink.stop)() {
            return Err(ArcError::Stopped);
        }
        let e = h.entry();
        let (dir, enc, size) = (e.is_directory(), e.is_encrypted(), e.unpacked_size);
        let name = clean(&e.filename.to_string_lossy());
        let out = name.as_deref().and_then(|nm| (sink.want)(nm, dir));
        open = match (name, out) {
            (Some(_), Some(out)) if dir => {
                fs::create_dir_all(&out)?;
                h.skip().map_err(rerr)?
            }
            (Some(name), Some(out)) => {
                if enc && pw.is_none() {
                    return Err(ArcError::Password);
                }
                if let Some(d) = out.parent() {
                    fs::create_dir_all(d)?;
                }
                let next = h.extract_to(&out).map_err(|err| if enc && err.code == Code::BadData { ArcError::WrongPassword } else { rerr(err) })?;
                (sink.progress)(&name, size);
                n += 1;
                next
            }
            _ => h.skip().map_err(rerr)?,
        };
    }
    Ok(n)
}

fn extract_tar<R: Read>(r: R, sink: &Sink) -> Result<usize, ArcError> {
    let mut a = tar::Archive::new(r);
    let mut n = 0;
    for e in a.entries()? {
        let mut e = e?;
        let t = e.header().entry_type();
        if !(t.is_file() || t.is_dir()) {
            continue;
        }
        let Some(name) = e.path().ok().and_then(|p| clean(&p.to_string_lossy())) else { continue };
        let Some(out) = (sink.want)(&name, t.is_dir()) else { continue };
        if t.is_dir() {
            fs::create_dir_all(&out)?;
            continue;
        }
        copy_out(&mut e, &out, &name, sink)?;
        n += 1;
    }
    Ok(n)
}

/// Checks a password by reading one small protected item. Archives with nothing protected pass.
pub fn check_password(path: &Path, pw: &str) -> Result<(), ArcError> {
    let items = list(path, Some(pw))?;
    let Some(probe) = items.iter().filter(|e| e.encrypted && !e.dir).min_by_key(|e| e.size).map(|e| e.name.clone()) else {
        return Ok(());
    };
    let tmp = std::env::temp_dir().join(format!("nx-pwcheck-{}-{}", std::process::id(), probe.len()));
    let want = |n: &str, d: bool| (!d && n == probe).then(|| tmp.clone());
    let res = extract(path, Some(pw), &Sink { want: &want, progress: &|_, _| {}, stop: &|| false });
    let _ = fs::remove_file(&tmp);
    res.map(|_| ())
}

/// Where a selected item goes: below `dest`, without the archive folder the window was showing.
fn relative_to(name: &str, base: &str) -> Option<String> {
    if base.is_empty() {
        return Some(name.to_string());
    }
    name.strip_prefix(base).and_then(|r| r.strip_prefix('/')).filter(|r| !r.is_empty()).map(str::to_string)
}

fn picked(name: &str, sel: &[String]) -> bool {
    sel.is_empty() || sel.iter().any(|s| name == s || name.strip_prefix(s.as_str()).is_some_and(|r| r.starts_with('/')))
}

/// Extracts the chosen items (or all of them) as a job. With no `dest`, everything goes into a new
/// folder named after the archive, next to it; with a `dest`, the items go straight into it, and an
/// item whose name is taken there gets a numbered name.
pub fn start_extract(jobs: &SharedJobs, path: PathBuf, names: Vec<String>, base: String, dest: Option<PathBuf>) -> Result<Value, Reply> {
    let pw = password_for(&path);
    let items = list(&path, pw.as_deref()).map_err(arc_reply)?;
    let chosen: Vec<&Entry> = items.iter().filter(|e| picked(&e.name, &names)).collect();
    if chosen.is_empty() {
        return Err(Reply::err(404, "Nothing to extract."));
    }
    if pw.is_none() && chosen.iter().any(|e| e.encrypted) {
        return Err(arc_reply(ArcError::Password));
    }
    let (target, new_folder) = match dest {
        Some(d) => (d, false),
        None => {
            let parent = path.parent().map(Path::to_path_buf).unwrap_or_default();
            let n = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
            let lower = n.to_ascii_lowercase();
            let stem = [".tar.gz", ".tgz", ".zip", ".7z", ".rar", ".tar", ".iso"].iter().find_map(|x| lower.ends_with(x).then(|| n[..n.len() - x.len()].to_string())).unwrap_or(n);
            let stem = crate::pc_files::clean_name(&stem).unwrap_or_else(|| "Extracted".into());
            (unique_in(&parent, &stem, true), true)
        }
    };
    let check_dir = if new_folder { target.parent().map(Path::to_path_buf).unwrap_or_default() } else { target.clone() };
    if !check_dir.is_dir() {
        return Err(Reply::err(404, "That folder isn't there any more."));
    }
    let files = chosen.iter().filter(|e| !e.dir).count();
    let total: u64 = chosen.iter().filter(|e| !e.dir).map(|e| e.size).sum();
    let label = format!("Extracting “{}”", path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default());
    let job = jobs.start("extract", &label);
    job.set_totals(files, total);
    let id = job.id.clone();
    let shown_target = shown(&target);
    thread::spawn(move || {
        if new_folder {
            if let Err(e) = fs::create_dir(&target) {
                job.finish_err(&format!("Couldn't extract: {e}"));
                return;
            }
        }
        // Top-level names already taken in the destination get numbered names, once each.
        let tops: Mutex<HashMap<String, PathBuf>> = Mutex::new(HashMap::new());
        let count = Mutex::new(0usize);
        let want = |name: &str, dir: bool| -> Option<PathBuf> {
            if !picked(name, &names) {
                return None;
            }
            let rel = relative_to(name, &base)?;
            let (top, rest) = match rel.split_once('/') {
                Some((t, r)) => (t.to_string(), Some(r.to_string())),
                None => (rel.clone(), None),
            };
            let mut tops = tops.lock().unwrap();
            let top_path = tops.entry(top.clone()).or_insert_with(|| if new_folder { target.join(&top) } else { unique_in(&target, &top, dir || rest.is_some()) }).clone();
            let out = match rest {
                Some(r) => r.split('/').fold(top_path, |p, s| p.join(s)),
                None => top_path,
            };
            if !dir {
                let mut c = count.lock().unwrap();
                *c += 1;
                job.set_item(rel.rsplit('/').next().unwrap_or(""), *c);
            }
            Some(out)
        };
        let progress = |_: &str, n: u64| job.add_bytes(n);
        let stop = || job.checkpoint().is_err();
        match extract(&path, pw.as_deref(), &Sink { want: &want, progress: &progress, stop: &stop }) {
            Ok(n) => job.finish_ok(json!({ "path": shown(&target), "files": n }).to_string()),
            Err(ArcError::Stopped) => {
                if new_folder {
                    let _ = fs::remove_dir_all(&target);
                }
                job.finish_cancelled()
            }
            Err(e) => job.finish_err(&format!("Couldn't extract: {e}")),
        }
    });
    Ok(json!({ "id": id, "path": shown_target }))
}

// MARK: - One item for the viewer

const VIEW_MAX: u64 = 2 * 1024 * 1024 * 1024;

fn view_dir() -> PathBuf {
    std::env::temp_dir().join("NewExplorer").join("viewer")
}

/// Removes viewer copies older than six hours.
fn tidy_view_dir() {
    let Ok(rd) = fs::read_dir(view_dir()) else { return };
    for e in rd.flatten() {
        let old = e.metadata().and_then(|m| m.modified()).map(|t| t.elapsed().unwrap_or_default() > Duration::from_secs(6 * 3600)).unwrap_or(true);
        if old {
            let _ = fs::remove_dir_all(e.path());
        }
    }
}

/// Copies one file out of the archive into the viewer's own folder and returns where it is.
pub fn view_entry(path: &Path, name: &str) -> Result<PathBuf, ArcError> {
    let pw = password_for(path);
    let items = list(path, pw.as_deref())?;
    let e = items.iter().find(|e| e.name == name && !e.dir).ok_or_else(|| ArcError::Other("That item isn't in the archive.".into()))?;
    if e.encrypted && pw.is_none() {
        return Err(ArcError::Password);
    }
    if e.size > VIEW_MAX {
        return Err(ArcError::Other("This item is too large to show from inside the archive. Extract it first.".into()));
    }
    tidy_view_dir();
    let mtime = fs::metadata(path).and_then(|m| m.modified()).ok().and_then(sys_secs).unwrap_or(0);
    let mut h = crate::crypto::Sha256::new();
    h.update(shown(path).as_bytes());
    h.update(b"\0");
    h.update(name.as_bytes());
    h.update(&mtime.to_le_bytes());
    let dir = view_dir().join(&h.finalize_hex()[..16]);
    let file_name = name.rsplit('/').next().unwrap_or("item").to_string();
    let out = dir.join(&file_name);
    if fs::metadata(&out).map(|m| m.len() == e.size).unwrap_or(false) {
        return Ok(out);
    }
    fs::create_dir_all(&dir)?;
    let want = |n: &str, d: bool| (!d && n == name).then(|| out.clone());
    let wrote = extract(path, pw.as_deref(), &Sink { want: &want, progress: &|_, _| {}, stop: &|| false })?;
    if wrote == 0 {
        return Err(ArcError::Other("That item couldn't be read from the archive.".into()));
    }
    Ok(out)
}

// MARK: - ISO, mounted by Windows

#[cfg(windows)]
fn powershell(script: &str, iso: &Path) -> Result<String, String> {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let out = std::process::Command::new("powershell.exe")
        .args(["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", script])
        .env("NX_ISO", iso)
        .creation_flags(CREATE_NO_WINDOW)
        .output()
        .map_err(|e| format!("Windows couldn't run PowerShell: {e}"))?;
    if out.status.success() {
        Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
    } else {
        let err = String::from_utf8_lossy(&out.stderr);
        Err(err.lines().find(|l| !l.trim().is_empty()).unwrap_or("Windows couldn't do that.").trim().to_string())
    }
}

/// UDF discs the app can't read itself, mounted by Windows with no drive letter, by ISO file.
fn hidden_mounts() -> &'static Mutex<HashMap<PathBuf, PathBuf>> {
    static M: OnceLock<Mutex<HashMap<PathBuf, PathBuf>>> = OnceLock::new();
    M.get_or_init(|| Mutex::new(HashMap::new()))
}

/// Whether the app mounted this ISO itself (so the window can offer to eject it).
pub fn is_mounted(iso: &Path) -> bool {
    hidden_mounts().lock().unwrap().contains_key(iso)
}

/// Mounts a UDF disc without a drive letter (or finds where it is already mounted) and returns its
/// volume, like \\?\Volume{...}\. Without a drive letter Windows doesn't open an Explorer window.
#[cfg(windows)]
fn mount_hidden(iso: &Path) -> Result<PathBuf, String> {
    if let Some(v) = hidden_mounts().lock().unwrap().get(iso).cloned() {
        if fs::read_dir(&v).is_ok() {
            return Ok(v);
        }
    }
    let script = "$ErrorActionPreference='Stop'; $p=$env:NX_ISO; $i=Get-DiskImage -ImagePath $p; if(-not $i.Attached){ $i=Mount-DiskImage -ImagePath $p -NoDriveLetter -PassThru; Start-Sleep -Milliseconds 500 }; ($i | Get-Volume | Select-Object -First 1).Path";
    let vol = powershell(script, iso)?;
    let vol = vol.lines().map(str::trim).find(|l| l.starts_with("\\\\?\\")).ok_or_else(|| "Windows mounted it, but didn't say where.".to_string())?;
    let v = PathBuf::from(if vol.ends_with('\\') { vol.to_string() } else { format!("{vol}\\") });
    crate::nxlog::log(&format!("ISO: mounted {} without a drive letter at {}", shown(iso), v.display()));
    hidden_mounts().lock().unwrap().insert(iso.to_path_buf(), v.clone());
    Ok(v)
}
#[cfg(not(windows))]
fn mount_hidden(_iso: &Path) -> Result<PathBuf, String> {
    Err("UDF discs need Windows.".into())
}

#[cfg(windows)]
pub fn eject_iso(iso: &Path) -> Result<(), String> {
    hidden_mounts().lock().unwrap().remove(iso);
    powershell("$ErrorActionPreference='Stop'; Dismount-DiskImage -ImagePath $env:NX_ISO | Out-Null", iso).map(|_| ())
}
#[cfg(not(windows))]
pub fn eject_iso(_iso: &Path) -> Result<(), String> {
    Err("Ejecting ISO files needs Windows.".into())
}

// MARK: - Routes

pub fn arc_reply(e: ArcError) -> Reply {
    match e {
        ArcError::Password | ArcError::WrongPassword => Reply::err(401, e.to_string()),
        ArcError::Stopped => Reply::err(409, "Cancelled"),
        ArcError::Other(m) => Reply::err(415, m),
    }
}

fn entry_json(e: &Entry) -> Value {
    json!({ "name": e.name.rsplit('/').next().unwrap_or(""), "inner": e.name, "dir": e.dir, "size": e.size, "mtime": e.mtime.unwrap_or(0), "enc": e.encrypted })
}

/// Handles `/_nx_ui/pc/archive/*` and `/_nx_ui/pc/iso/*` (the part after `/_nx_ui/pc/`).
pub fn route(method: &str, sub: &str, head: &HttpRequestHead, body: &[u8], jobs: &SharedJobs) -> Reply {
    let v = || body_json(body).unwrap_or(Value::Null);
    let bstr = |v: &Value, k: &str| v.get(k).and_then(|s| s.as_str()).unwrap_or("").to_string();
    match (method, sub) {
        ("GET", "archive/list") => {
            let path = PathBuf::from(arg(head, "path"));
            let pw = password_for(&path);
            match list(&path, pw.as_deref()) {
                Ok(items) => Reply::json(json!({
                    "path": shown(&path),
                    "items": items.iter().map(entry_json).collect::<Vec<_>>(),
                    "encrypted": items.iter().any(|e| e.encrypted),
                    "unlocked": pw.is_some(),
                    "mounted": is_mounted(&path),
                })),
                Err(e) => arc_reply(e),
            }
        }
        ("POST", "archive/unlock") => {
            let v = v();
            let (path, pw) = (PathBuf::from(bstr(&v, "path")), bstr(&v, "password"));
            if pw.is_empty() {
                return Reply::err(400, "Type the password.");
            }
            match check_password(&path, &pw) {
                Ok(()) => {
                    remember(&path, &pw);
                    Reply::json(json!({ "ok": true }))
                }
                Err(ArcError::Password) => Reply::err(401, ArcError::WrongPassword.to_string()),
                Err(e) => arc_reply(e),
            }
        }
        ("GET", "archive/view") => match view_entry(Path::new(arg(head, "path")), arg(head, "name")) {
            Ok(p) => Reply::json(json!({ "file": shown(&p) })),
            Err(e) => arc_reply(e),
        },
        ("POST", "archive/extract") => {
            let v = v();
            let dest = Some(bstr(&v, "dest")).filter(|s| !s.is_empty()).map(PathBuf::from);
            match start_extract(jobs, PathBuf::from(bstr(&v, "path")), str_list(&v, "names"), bstr(&v, "base"), dest) {
                Ok(v) => Reply::json(v),
                Err(r) => r,
            }
        }
        ("POST", "iso/eject") => match eject_iso(Path::new(&bstr(&v(), "path"))) {
            Ok(()) => Reply::json(json!({ "ok": true })),
            Err(m) => Reply::err(500, format!("Couldn't eject the ISO: {m}")),
        },
        _ => Reply::err(404, "Not Found"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("nx-arc-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn make_zip(path: &Path, pw: Option<&str>) {
        use zip::write::{SimpleFileOptions, ZipWriter};
        let mut w = ZipWriter::new(File::create(path).unwrap());
        let mut o = SimpleFileOptions::default().compression_method(zip::CompressionMethod::Deflated);
        if let Some(pw) = pw {
            o = o.with_aes_encryption(zip::AesMode::Aes256, pw);
        }
        w.start_file("docs/readme.txt", o).unwrap();
        w.write_all(b"hello from the zip").unwrap();
        w.start_file("docs/deep/note.md", o).unwrap();
        w.write_all(b"# Note").unwrap();
        w.start_file("top.txt", o).unwrap();
        w.write_all(b"top").unwrap();
        w.start_file("../escape.txt", o).unwrap();
        w.write_all(b"nope").unwrap();
        w.finish().unwrap();
    }

    fn make_tgz(path: &Path) {
        let gz = flate2::write::GzEncoder::new(File::create(path).unwrap(), flate2::Compression::fast());
        let mut b = tar::Builder::new(gz);
        let data = b"tar data";
        let mut h = tar::Header::new_gnu();
        h.set_size(data.len() as u64);
        h.set_mode(0o644);
        h.set_cksum();
        b.append_data(&mut h, "a/b/file.txt", &data[..]).unwrap();
        b.into_inner().unwrap().finish().unwrap();
    }

    #[test]
    fn kinds_by_name() {
        assert_eq!(kind_of(Path::new("x.ZIP")), Some(Kind::Zip));
        assert_eq!(kind_of(Path::new("x.tar.gz")), Some(Kind::TarGz));
        assert_eq!(kind_of(Path::new("x.tgz")), Some(Kind::TarGz));
        assert_eq!(kind_of(Path::new("x.7z")), Some(Kind::SevenZ));
        assert_eq!(kind_of(Path::new("x.rar")), Some(Kind::Rar));
        assert_eq!(kind_of(Path::new("x.ISO")), Some(Kind::Iso));
        assert_eq!(kind_of(Path::new("x.img")), None);
    }

    #[test]
    fn iso_opens_like_a_folder_and_extracts() {
        use crate::iso9660::test_image::*;
        let d = tmp("iso");
        let iso = d.join("disc.iso");
        let tree = vec![file("Read me.txt", b"hello"), folder("Tools", vec![file("a.bin", &[1u8; 3000])])];
        fs::write(&iso, build(&tree, true, false, None)).unwrap();
        let items = list(&iso, None).unwrap();
        assert!(items.iter().any(|e| e.name == "Tools" && e.dir));
        assert!(items.iter().any(|e| e.name == "Tools/a.bin" && e.size == 3000));
        let out = view_entry(&iso, "Read me.txt").unwrap();
        assert_eq!(fs::read_to_string(out).unwrap(), "hello");
        let dest = d.join("out");
        fs::create_dir_all(&dest).unwrap();
        let want = |n: &str, _dir: bool| Some(n.split('/').fold(dest.clone(), |p, s| p.join(s)));
        let n = extract(&iso, None, &Sink { want: &want, progress: &|_, _| {}, stop: &|| false }).unwrap();
        assert_eq!(n, 2);
        assert_eq!(fs::read(dest.join("Tools").join("a.bin")).unwrap(), vec![1u8; 3000]);
        let _ = fs::remove_dir_all(d);
    }

    #[test]
    fn zip_lists_like_folders_and_drops_unsafe_names() {
        let d = tmp("zl");
        let z = d.join("a.zip");
        make_zip(&z, None);
        let items = list(&z, None).unwrap();
        let names: Vec<_> = items.iter().map(|e| (e.name.as_str(), e.dir)).collect();
        assert!(names.contains(&("docs", true)));
        assert!(names.contains(&("docs/deep", true)));
        assert!(names.contains(&("docs/deep/note.md", false)));
        assert!(names.contains(&("top.txt", false)));
        assert!(!items.iter().any(|e| e.name.contains("escape")));
    }

    #[test]
    fn extracts_only_the_selected_folder_into_a_pane() {
        let d = tmp("zx");
        let z = d.join("a.zip");
        make_zip(&z, None);
        let dest = d.join("out");
        fs::create_dir_all(dest.join("deep")).unwrap();
        let jobs = crate::pc_files::new_jobs();
        let r = start_extract(&jobs, z.clone(), vec!["docs/deep".into()], "docs".into(), Some(dest.clone())).unwrap();
        crate::pc_files::tests_wait(&jobs, r["id"].as_str().unwrap());
        // "deep" was taken there, so it comes out as "deep (2)".
        assert_eq!(fs::read_to_string(dest.join("deep (2)").join("note.md")).unwrap(), "# Note");
        assert!(!dest.join("readme.txt").exists());
    }

    #[test]
    fn protected_zip_needs_its_password() {
        let d = tmp("zp");
        let z = d.join("secret.zip");
        make_zip(&z, Some("open sesame"));
        let items = list(&z, None).unwrap();
        assert!(items.iter().any(|e| e.encrypted));
        assert!(matches!(view_entry(&z, "top.txt"), Err(ArcError::Password)));
        assert!(matches!(check_password(&z, "wrong"), Err(ArcError::WrongPassword)));
        check_password(&z, "open sesame").unwrap();
        remember(&z, "open sesame");
        let p = view_entry(&z, "docs/readme.txt").unwrap();
        assert_eq!(fs::read_to_string(p).unwrap(), "hello from the zip");
    }

    #[test]
    fn tgz_lists_and_extracts_everything_next_to_it() {
        let d = tmp("tg");
        let t = d.join("pack.tar.gz");
        make_tgz(&t);
        let items = list(&t, None).unwrap();
        assert!(items.iter().any(|e| e.name == "a/b" && e.dir));
        let jobs = crate::pc_files::new_jobs();
        let r = start_extract(&jobs, t.clone(), vec![], String::new(), None).unwrap();
        crate::pc_files::tests_wait(&jobs, r["id"].as_str().unwrap());
        assert_eq!(fs::read_to_string(d.join("pack").join("a/b/file.txt")).unwrap(), "tar data");
    }

    #[test]
    fn seven_z_lists_and_reads() {
        let d = tmp("7z");
        let src = d.join("src");
        fs::create_dir_all(src.join("inner")).unwrap();
        fs::write(src.join("inner/one.txt"), "seven").unwrap();
        let a = d.join("x.7z");
        sevenz_rust2::compress_to_path(&src, &a).unwrap();
        let items = list(&a, None).unwrap();
        assert!(items.iter().any(|e| e.name == "inner/one.txt"));
        let p = view_entry(&a, "inner/one.txt").unwrap();
        assert_eq!(fs::read_to_string(p).unwrap(), "seven");
    }
}
