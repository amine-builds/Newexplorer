//! Build 84: Delete in the Companion's window. Into the Recycle Bin, or nothing: what the bin doesn't take stays at
//! its place, and every thing gets an answer of its own. Windows' part stands behind `Bin`, so the tests never touch
//! a real bin. `Deletions` keeps the engine from ending in the middle of one.

use std::fs::{self, File};
use std::io::Read;
use std::path::Path;
use std::sync::{Condvar, Mutex};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

/// Why a thing is still at its place.
#[cfg_attr(not(windows), allow(dead_code))]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    /// A drive of this PC whose bin can't take it.
    TooLargeOrOff,
    /// A network drive or another one without a bin.
    NoBin,
    InUse,
    PathTooLong,
    /// A duplicate: the copy that was to stay isn't there any more as the search saw it.
    TwinGone,
    /// Quit or an update has begun.
    Closing,
    Other,
}

impl Reason {
    fn word(self) -> &'static str {
        match self {
            Reason::TooLargeOrOff => "too_large_or_off",
            Reason::NoBin => "no_bin",
            Reason::InUse => "in_use",
            Reason::PathTooLong => "path_too_long",
            Reason::TwinGone => "twin_gone",
            Reason::Closing => "closing",
            Reason::Other => "other",
        }
    }
}

#[cfg_attr(not(windows), allow(dead_code))]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Outcome {
    InBin,
    /// Only when it was to be deleted for good.
    Deleted,
    Stayed(Reason),
    /// Nobody can say what has happened: the window reads the folder again. A reason stands here only when a folder
    /// was to be deleted for good and a part of it may be gone.
    Unclear(Option<Reason>),
}

impl Outcome {
    fn json(self, path: &str) -> Value {
        let (result, reason) = match self {
            Outcome::InBin => ("in_bin", None),
            Outcome::Deleted => ("deleted", None),
            Outcome::Stayed(why) => ("stayed", Some(why)),
            Outcome::Unclear(why) => ("unclear", why),
        };
        let mut item = json!({ "path": path, "result": result });
        if let Some(why) = reason {
            item["reason"] = json!(why.word());
        }
        item
    }
}

/// What Windows does. `System` is the real one.
pub trait Bin: Sync {
    /// Into the Recycle Bin, or nothing.
    fn recycle(&self, path: &Path) -> Outcome;
    /// Deletes it for good.
    fn for_good(&self, path: &Path) -> Outcome;
    /// Windows wants a thread of its own for this.
    fn on_its_thread(&self, work: &mut (dyn FnMut() + Send)) {
        work();
    }
}

// MARK: - The engine doesn't end during a deletion

#[derive(Debug)]
struct Going {
    running: usize,
    /// How many ends have begun: Quit and an update can come together.
    closing: usize,
    ended: Option<Instant>,
}

/// The deletions that are running. After each one Windows looks at every drive in a thread of its own, and a program
/// that ends in that moment can hang for good, so the engine rests a little before it ends.
#[derive(Debug)]
pub struct Deletions {
    going: Mutex<Going>,
    changed: Condvar,
}

pub static DELETIONS: Deletions = Deletions::new();
/// How long the engine rests after the last deletion before it ends.
pub const REST: Duration = Duration::from_secs(3);

struct Running<'a>(&'a Deletions);

impl Drop for Running<'_> {
    fn drop(&mut self) {
        let mut going = self.0.going();
        going.running -= 1;
        going.ended = Some(Instant::now());
        drop(going);
        self.0.changed.notify_all();
    }
}

impl Deletions {
    pub const fn new() -> Deletions {
        Deletions { going: Mutex::new(Going { running: 0, closing: 0, ended: None }), changed: Condvar::new() }
    }

    fn going(&self) -> std::sync::MutexGuard<'_, Going> {
        self.going.lock().unwrap_or_else(|e| e.into_inner())
    }

    fn closed(&self) -> bool {
        self.going().closing > 0
    }

    fn begin(&self) -> Option<Running<'_>> {
        let mut going = self.going();
        if going.closing > 0 {
            return None;
        }
        going.running += 1;
        Some(Running(self))
    }

    /// From now on no new deletion starts.
    pub fn close(&self) {
        self.going().closing += 1;
    }

    /// The engine goes on after all.
    pub fn open_again(&self) {
        let mut going = self.going();
        going.closing = going.closing.saturating_sub(1);
    }

    /// Waits for the running ones, and `rest` after the last of them.
    pub fn settle(&self, rest: Duration) {
        let mut going = self.going();
        while going.running > 0 {
            going = self.changed.wait(going).unwrap_or_else(|e| e.into_inner());
        }
        let left = going.ended.and_then(|at| rest.checked_sub(at.elapsed()));
        drop(going);
        if let Some(left) = left {
            std::thread::sleep(left);
        }
    }
}

// MARK: - One answer for each thing

/// Deletes `paths` one after the other. `twins` comes only from the page with the duplicates: for each path the copies
/// of its set that stay, as the search saw them.
pub fn delete(paths: &[String], permanent: bool, twins: Option<&Value>, bin: &dyn Bin, deletions: &Deletions) -> Value {
    let mut outcomes: Vec<Outcome> = Vec::with_capacity(paths.len());
    bin.on_its_thread(&mut || {
        for path in paths {
            let outcome = one(path, paths, permanent, twins, bin, deletions);
            outcomes.push(outcome);
        }
    });
    outcomes.resize(paths.len(), Outcome::Unclear(None));
    let gone = outcomes.iter().filter(|o| matches!(o, Outcome::InBin | Outcome::Deleted)).count();
    let unclear = outcomes.iter().filter(|o| matches!(o, Outcome::Unclear(_))).count();
    crate::nxlog::log(&format!(
        "Delete in the window{}: {gone} of {} done, {unclear} not clear",
        if permanent { ", for good" } else { "" },
        paths.len()
    ));
    json!({ "ok": true, "deleted": gone, "items": outcomes.iter().zip(paths).map(|(o, p)| o.json(p)).collect::<Vec<_>>() })
}

fn one(path: &str, all: &[String], permanent: bool, twins: Option<&Value>, bin: &dyn Bin, deletions: &Deletions) -> Outcome {
    if deletions.closed() {
        return Outcome::Stayed(Reason::Closing);
    }
    let at = Path::new(path);
    if let Some(twins) = twins {
        let copies = twins.get(path).and_then(Value::as_array).map(Vec::as_slice).unwrap_or(&[]);
        if !copies.iter().any(|twin| twin_stays(at, twin, all)) {
            return Outcome::Stayed(Reason::TwinGone);
        }
    }
    let Some(_running) = deletions.begin() else {
        return Outcome::Stayed(Reason::Closing);
    };
    if permanent { bin.for_good(at) } else { bin.recycle(at) }
}

/// The copy that stays is a file of its own, still as the search saw it. `mtime` 0 means that its date can't show it:
/// then the bytes are compared again.
fn twin_stays(path: &Path, twin: &Value, all: &[String]) -> bool {
    let (Some(name), Some(size)) = (twin.get("path").and_then(Value::as_str), twin.get("size").and_then(Value::as_u64)) else {
        return false;
    };
    let mtime = twin.get("mtime").and_then(Value::as_u64).unwrap_or(0);
    if all.iter().any(|p| p.to_lowercase() == name.to_lowercase()) {
        return false;
    }
    // A link has no bytes of its own, so it is no copy that stays.
    let plain = |p: &Path| fs::symlink_metadata(p).ok().filter(|m| m.is_file() && m.len() == size);
    let (Some(_), Some(now)) = (plain(path), plain(Path::new(name))) else {
        return false;
    };
    (mtime != 0 && crate::tools::secs(&now) == mtime) || same_bytes(path, Path::new(name)).unwrap_or(false)
}

fn same_bytes(a: &Path, b: &Path) -> std::io::Result<bool> {
    let (mut a, mut b) = (File::open(a)?, File::open(b)?);
    let (mut x, mut y) = (vec![0u8; 256 * 1024], vec![0u8; 256 * 1024]);
    loop {
        let n = fill(&mut a, &mut x)?;
        if fill(&mut b, &mut y)? != n || x[..n] != y[..n] {
            return Ok(false);
        }
        if n == 0 {
            return Ok(true);
        }
    }
}

fn fill(from: &mut File, buf: &mut [u8]) -> std::io::Result<usize> {
    let mut have = 0;
    while have < buf.len() {
        match from.read(&mut buf[have..])? {
            0 => break,
            n => have += n,
        }
    }
    Ok(have)
}

// MARK: - What Windows' answer means

/// What is known after Windows was asked to put a thing into the bin.
#[cfg(any(windows, test))]
#[derive(Clone, Copy, Debug)]
struct Told {
    /// Windows reports success for this thing.
    success: bool,
    /// It names the new place, and what lies there is this very thing.
    found_in_bin: bool,
    still_there: bool,
}

/// "In the bin" only when Windows says so and the thing is really there. What is still at its place has stayed.
/// Everything else isn't clear.
#[cfg(any(windows, test))]
fn judge(told: Told, why: impl FnOnce() -> Reason) -> Outcome {
    if told.success && told.found_in_bin {
        Outcome::InBin
    } else if told.still_there {
        Outcome::Stayed(why())
    } else {
        Outcome::Unclear(None)
    }
}

/// The reason that Windows' error number names by itself.
#[cfg(any(windows, test))]
fn named(code: u32) -> Option<Reason> {
    match code {
        // COPYENGINE_E_SHARING_VIOLATION_SRC and _DEST, ERROR_SHARING_VIOLATION, ERROR_LOCK_VIOLATION.
        0x8027_0027 | 0x8027_0028 | 0x8007_0020 | 0x8007_0021 => Some(Reason::InUse),
        // COPYENGINE_E_PATH_TOO_DEEP_SRC and _DEST, COPYENGINE_E_RECYCLE_PATH_TOO_LONG, ERROR_FILENAME_EXCED_RANGE.
        0x8027_001D | 0x8027_001E | 0x8027_0038 | 0x8007_00CE => Some(Reason::PathTooLong),
        // COPYENGINE_E_RECYCLE_FORCE_NUKE and _SIZE_TOO_BIG.
        0x8027_0036 | 0x8027_0037 => Some(Reason::TooLargeOrOff),
        // COPYENGINE_E_RECYCLE_BIN_NOT_FOUND.
        0x8027_003A => Some(Reason::NoBin),
        _ => None,
    }
}

/// The old function for deleting for good has numbers of its own.
#[cfg(any(windows, test))]
fn named_for_good(code: u32) -> Option<Reason> {
    match code {
        0x20 | 0x21 => Some(Reason::InUse),
        // DE_PATHTOODEEP, ERROR_FILENAME_EXCED_RANGE.
        0x79 | 0xCE => Some(Reason::PathTooLong),
        _ => named(code),
    }
}

// MARK: - The real one

pub struct System;

#[cfg(not(windows))]
impl Bin for System {
    fn recycle(&self, _path: &Path) -> Outcome {
        Outcome::Stayed(Reason::NoBin)
    }

    fn for_good(&self, path: &Path) -> Outcome {
        let folder = fs::symlink_metadata(path).is_ok_and(|m| m.is_dir());
        let done = if folder { fs::remove_dir_all(path) } else { fs::remove_file(path) };
        match done {
            Ok(()) => Outcome::Deleted,
            Err(_) => after_for_good(path, folder, || Reason::Other),
        }
    }
}

/// A folder that couldn't be deleted for good may have lost a part, so nobody says that it has stayed.
fn after_for_good(path: &Path, folder: bool, why: impl FnOnce() -> Reason) -> Outcome {
    match fs::symlink_metadata(path) {
        Ok(_) if folder => Outcome::Unclear(Some(why())),
        Ok(_) => Outcome::Stayed(why()),
        Err(_) => Outcome::Unclear(None),
    }
}

/// Everything in and below `path`, links not followed, until `look` says stop. None when the time was too short.
#[cfg(any(windows, test))]
fn look_through(path: &Path, time: Duration, look: &mut dyn FnMut(&Path, &fs::Metadata) -> bool) -> Option<bool> {
    let until = Instant::now() + time;
    let mut todo = vec![path.to_path_buf()];
    while let Some(p) = todo.pop() {
        if Instant::now() > until {
            return None;
        }
        let Ok(meta) = fs::symlink_metadata(&p) else { continue };
        if look(&p, &meta) {
            return Some(true);
        }
        if meta.is_dir() {
            if let Ok(entries) = fs::read_dir(&p) {
                todo.extend(entries.flatten().map(|e| e.path()));
            }
        }
    }
    Some(false)
}

#[cfg(windows)]
mod shell {
    use super::{after_for_good, judge, look_through, named, named_for_good, Bin, Outcome, Reason, System, Told};
    use std::cell::{Cell, RefCell};
    use std::fs::{self, File, OpenOptions};
    use std::os::windows::ffi::OsStrExt;
    use std::os::windows::fs::OpenOptionsExt;
    use std::path::{Path, PathBuf};
    use std::rc::Rc;
    use std::time::Duration;
    use windows::core::{implement, Result, HRESULT, HSTRING, PCWSTR};
    use windows::Win32::Foundation::E_ABORT;
    use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, CLSCTX_ALL, COINIT_APARTMENTTHREADED};
    use windows::Win32::UI::Shell::{
        FileOperation, IFileOperation, IFileOperationProgressSink, IFileOperationProgressSink_Impl, IShellItem, SHCreateItemFromParsingName,
        FOFX_EARLYFAILURE, FOFX_RECYCLEONDELETE, FOF_NO_UI, SIGDN_FILESYSPATH, TSF_DELETE_RECYCLE_IF_POSSIBLE,
    };

    #[link(name = "kernel32")]
    extern "system" {
        fn GetVolumePathNameW(path: *const u16, root: *mut u16, len: u32) -> i32;
        fn GetDriveTypeW(root: *const u16) -> u32;
        fn GetVolumeInformationW(root: *const u16, name: *mut u16, name_len: u32, serial: *mut u32, max_comp: *mut u32, flags: *mut u32, fs: *mut u16, fs_len: u32) -> i32;
    }

    const DRIVE_FIXED: u32 = 3;
    const ATTRIBUTES_ONLY: u32 = 0x80;
    const DELETE: u32 = 0x0001_0000;

    /// Opens a file, a folder or a link itself, and keeps nobody out.
    fn open(path: &Path, access: u32) -> std::io::Result<File> {
        // FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT
        OpenOptions::new().access_mode(access).share_mode(7).custom_flags(0x0220_0000).open(path)
    }

    /// The drive's number and the number that the drive gives this thing. A move into the bin doesn't change it.
    fn number(path: &Path) -> Option<(u64, u64)> {
        crate::file_id::file_identity(&open(path, ATTRIBUTES_ONLY).ok()?).map(|i| (i.volume, i.index))
    }

    /// The root of the drive that holds `path`: "D:\", or "\\server\share\".
    fn root(path: &Path) -> Option<Vec<u16>> {
        let wide = crate::pc_files::wide(path.as_os_str());
        let mut root = vec![0u16; wide.len().max(300)];
        (unsafe { GetVolumePathNameW(wide.as_ptr(), root.as_mut_ptr(), root.len() as u32) } != 0).then_some(root)
    }

    /// Only NTFS promises that a thing keeps its number.
    fn numbers_last(root: &[u16]) -> bool {
        use std::ptr::null_mut;
        let mut kind = [0u16; 32];
        let ok = unsafe { GetVolumeInformationW(root.as_ptr(), null_mut(), 0, null_mut(), null_mut(), null_mut(), kind.as_mut_ptr(), 32) } != 0;
        ok && String::from_utf16_lossy(&kind).trim_end_matches('\0') == "NTFS"
    }

    #[derive(Default)]
    struct Seen {
        vetoed: Cell<bool>,
        status: Cell<i32>,
        new: RefCell<Option<PathBuf>>,
    }

    #[implement(IFileOperationProgressSink)]
    struct Sink(Rc<Seen>);

    #[allow(non_snake_case)]
    impl IFileOperationProgressSink_Impl for Sink_Impl {
        /// Windows says here whether the thing goes into the bin. If not, it would be deleted for good, so it is stopped.
        fn PreDeleteItem(&self, flags: u32, _: Option<&IShellItem>) -> Result<()> {
            if flags & TSF_DELETE_RECYCLE_IF_POSSIBLE.0 as u32 == 0 {
                self.0.vetoed.set(true);
                return Err(E_ABORT.into());
            }
            Ok(())
        }
        fn PostDeleteItem(&self, _: u32, _: Option<&IShellItem>, status: HRESULT, new: Option<&IShellItem>) -> Result<()> {
            self.0.status.set(status.0);
            if let Some(new) = new {
                unsafe {
                    if let Ok(name) = new.GetDisplayName(SIGDN_FILESYSPATH) {
                        *self.0.new.borrow_mut() = name.to_string().ok().map(PathBuf::from);
                        CoTaskMemFree(Some(name.0 as _));
                    }
                }
            }
            Ok(())
        }
        fn StartOperations(&self) -> Result<()> { Ok(()) }
        fn FinishOperations(&self, _: HRESULT) -> Result<()> { Ok(()) }
        fn PreRenameItem(&self, _: u32, _: Option<&IShellItem>, _: &PCWSTR) -> Result<()> { Ok(()) }
        fn PostRenameItem(&self, _: u32, _: Option<&IShellItem>, _: &PCWSTR, _: HRESULT, _: Option<&IShellItem>) -> Result<()> { Ok(()) }
        fn PreMoveItem(&self, _: u32, _: Option<&IShellItem>, _: Option<&IShellItem>, _: &PCWSTR) -> Result<()> { Ok(()) }
        fn PostMoveItem(&self, _: u32, _: Option<&IShellItem>, _: Option<&IShellItem>, _: &PCWSTR, _: HRESULT, _: Option<&IShellItem>) -> Result<()> { Ok(()) }
        fn PreCopyItem(&self, _: u32, _: Option<&IShellItem>, _: Option<&IShellItem>, _: &PCWSTR) -> Result<()> { Ok(()) }
        fn PostCopyItem(&self, _: u32, _: Option<&IShellItem>, _: Option<&IShellItem>, _: &PCWSTR, _: HRESULT, _: Option<&IShellItem>) -> Result<()> { Ok(()) }
        fn PreNewItem(&self, _: u32, _: Option<&IShellItem>, _: &PCWSTR) -> Result<()> { Ok(()) }
        fn PostNewItem(&self, _: u32, _: Option<&IShellItem>, _: &PCWSTR, _: &PCWSTR, _: u32, _: HRESULT, _: Option<&IShellItem>) -> Result<()> { Ok(()) }
        fn UpdateProgress(&self, _: u32, _: u32) -> Result<()> { Ok(()) }
        fn ResetTimer(&self) -> Result<()> { Ok(()) }
        fn PauseTimer(&self) -> Result<()> { Ok(()) }
        fn ResumeTimer(&self) -> Result<()> { Ok(()) }
    }

    fn ask_windows(path: &Path, seen: &Rc<Seen>) -> Result<()> {
        // The shell reads only paths with backslashes and without the \\?\ in front.
        let name = crate::config::strip_verbatim_prefix(path).replace('/', "\\");
        unsafe {
            let work: IFileOperation = CoCreateInstance(&FileOperation, None, CLSCTX_ALL)?;
            work.SetOperationFlags(FOF_NO_UI | FOFX_RECYCLEONDELETE | FOFX_EARLYFAILURE)?;
            let item: IShellItem = SHCreateItemFromParsingName(&HSTRING::from(name), None)?;
            let sink: IFileOperationProgressSink = Sink(seen.clone()).into();
            work.DeleteItem(&item, &sink)?;
            work.PerformOperations()?;
            if work.GetAnyOperationsAborted()?.as_bool() {
                return Err(E_ABORT.into());
            }
        }
        Ok(())
    }

    /// Some path in it is longer than Windows' shell can take.
    fn too_long(path: &Path) -> Option<bool> {
        look_through(path, Duration::from_secs(30), &mut |p, m| p.as_os_str().encode_wide().count() >= if m.is_dir() { 248 } else { 260 })
    }

    /// Another program has a file in it open.
    fn held(path: &Path) -> bool {
        let busy = |p: &Path| open(p, DELETE).is_err_and(|e| matches!(e.raw_os_error(), Some(32 | 33)));
        look_through(path, Duration::from_secs(10), &mut |p, _| busy(p)) == Some(true)
    }

    fn unnamed(path: &Path) -> Reason {
        if too_long(path) == Some(true) {
            Reason::PathTooLong
        } else if held(path) {
            Reason::InUse
        } else {
            Reason::Other
        }
    }

    /// Windows would have deleted it for good.
    fn why_not(path: &Path, root: Option<&[u16]>) -> Reason {
        match too_long(path) {
            Some(true) => Reason::PathTooLong,
            None => Reason::Other,
            Some(false) if root.is_some_and(|r| unsafe { GetDriveTypeW(r.as_ptr()) } == DRIVE_FIXED) => Reason::TooLargeOrOff,
            Some(false) => Reason::NoBin,
        }
    }

    struct Com(bool);

    impl Com {
        fn start() -> Com {
            Com(unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) }.is_ok())
        }
    }

    impl Drop for Com {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }

    impl Bin for System {
        fn recycle(&self, path: &Path) -> Outcome {
            let root = root(path);
            let before = number(path);
            let seen = Rc::new(Seen::default());
            let done = ask_windows(path, &seen);
            let status = seen.status.get();
            let code = match &done {
                Err(e) => e.code().0,
                Ok(()) => status.min(0),
            };
            let new = seen.new.take();
            let lasting = root.as_deref().is_some_and(numbers_last);
            let told = Told {
                success: !seen.vetoed.get() && code == 0,
                found_in_bin: new.is_some_and(|p| if lasting { before.is_some() && number(&p) == before } else { fs::symlink_metadata(p).is_ok() }),
                still_there: if lasting && before.is_some() { number(path) == before } else { fs::symlink_metadata(path).is_ok() },
            };
            let outcome = judge(told, || {
                if seen.vetoed.get() {
                    why_not(path, root.as_deref())
                } else {
                    // The number of the thing itself says more than the one of the whole operation.
                    named(status as u32).or_else(|| named(code as u32)).unwrap_or_else(|| unnamed(path))
                }
            });
            if outcome != Outcome::InBin {
                crate::nxlog::log(&format!("Not in the Recycle Bin: {outcome:?} (Windows says {code:#x}, {status:#x}, stopped: {})", seen.vetoed.get()));
            }
            outcome
        }

        fn for_good(&self, path: &Path) -> Outcome {
            let folder = fs::symlink_metadata(path).is_ok_and(|m| m.is_dir());
            match crate::pc_files::delete_for_good(path) {
                Ok(()) if fs::symlink_metadata(path).is_err() => Outcome::Deleted,
                done => {
                    let code = done.err().unwrap_or(0);
                    let outcome = after_for_good(path, folder, || named_for_good(code).unwrap_or_else(|| unnamed(path)));
                    crate::nxlog::log(&format!("Not deleted for good: {outcome:?} (Windows says {code:#x})"));
                    outcome
                }
            }
        }

        fn on_its_thread(&self, work: &mut (dyn FnMut() + Send)) {
            let ended = std::thread::scope(|s| {
                s.spawn(|| {
                    let _com = Com::start();
                    work();
                })
                .join()
            });
            if ended.is_err() {
                crate::nxlog::log("Delete in the window: its thread ended early");
            }
        }
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use std::collections::HashMap;
    use std::path::PathBuf;
    use std::sync::mpsc;

    /// A bin of the tests' own: a folder beside the things. What `answers` names gets that answer instead.
    pub(crate) struct TestBin {
        pub bin: PathBuf,
        pub answers: HashMap<String, Outcome>,
        pub asked: Mutex<Vec<(String, bool)>>,
        pub during: Box<dyn Fn(&Path) + Sync + Send>,
    }

    impl TestBin {
        pub(crate) fn new(bin: PathBuf) -> TestBin {
            let _ = fs::create_dir_all(&bin);
            TestBin { bin, answers: HashMap::new(), asked: Mutex::new(Vec::new()), during: Box::new(|_| {}) }
        }

        fn answer(&self, path: &Path, permanent: bool) -> Outcome {
            let name = path.file_name().unwrap().to_string_lossy().into_owned();
            self.asked.lock().unwrap().push((name.clone(), permanent));
            (self.during)(path);
            if let Some(o) = self.answers.get(&name).filter(|o| !permanent || !matches!(o, Outcome::Stayed(Reason::TooLargeOrOff | Reason::NoBin))) {
                return *o;
            }
            fs::rename(path, self.bin.join(&name)).unwrap();
            if permanent { Outcome::Deleted } else { Outcome::InBin }
        }
    }

    impl Bin for TestBin {
        fn recycle(&self, path: &Path) -> Outcome {
            self.answer(path, false)
        }
        fn for_good(&self, path: &Path) -> Outcome {
            self.answer(path, true)
        }
    }

    fn tmp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("nx-del84-{tag}-{}", crate::crypto::generate_hex_id().unwrap()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    fn things(d: &Path, names: &[&str]) -> Vec<String> {
        names.iter().map(|n| { fs::write(d.join(n), n).unwrap(); d.join(n).to_str().unwrap().to_string() }).collect()
    }

    fn words(v: &Value) -> Vec<String> {
        v["items"].as_array().unwrap().iter().map(|i| match i["reason"].as_str() {
            Some(why) => format!("{} {why}", i["result"].as_str().unwrap()),
            None => i["result"].as_str().unwrap().to_string(),
        }).collect()
    }

    #[test]
    fn b84_each_thing_gets_its_own_answer_in_the_order_of_the_request() {
        let d = tmp("mixed");
        let paths = things(&d, &["a", "busy", "large", "nobin", "long", "odd", "z"]);
        let mut bin = TestBin::new(d.join("bin"));
        for (n, o) in [
            ("busy", Outcome::Stayed(Reason::InUse)),
            ("large", Outcome::Stayed(Reason::TooLargeOrOff)),
            ("nobin", Outcome::Stayed(Reason::NoBin)),
            ("long", Outcome::Stayed(Reason::PathTooLong)),
            ("odd", Outcome::Unclear(None)),
        ] {
            bin.answers.insert(n.into(), o);
        }
        let v = delete(&paths, false, None, &bin, &Deletions::new());
        assert_eq!(words(&v), ["in_bin", "stayed in_use", "stayed too_large_or_off", "stayed no_bin", "stayed path_too_long", "unclear", "in_bin"]);
        assert_eq!(v["ok"], true);
        assert_eq!(v["deleted"], 2);
        let back: Vec<&str> = v["items"].as_array().unwrap().iter().map(|i| i["path"].as_str().unwrap()).collect();
        assert_eq!(back, paths);
        assert!(!d.join("a").exists() && d.join("busy").exists() && d.join("large").exists() && !d.join("z").exists());

        // After a Yes exactly the refused ones come again, to be deleted for good.
        let v = delete(&[paths[2].clone(), paths[3].clone()], true, None, &bin, &Deletions::new());
        assert_eq!(words(&v), ["deleted", "deleted"]);
        assert_eq!(v["deleted"], 2);
        assert!(d.join("busy").exists() && d.join("long").exists());
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn b84_quit_in_the_middle_stops_the_next_ones_and_waits_for_the_running_one() {
        let d = tmp("quit");
        let paths = things(&d, &["one", "two", "three"]);
        let deletions = Deletions::new();
        let (at, reached) = mpsc::sync_channel::<()>(0);
        let (go, on) = mpsc::sync_channel::<()>(0);
        let on = Mutex::new(on);
        let mut bin = TestBin::new(d.join("bin"));
        bin.during = Box::new(move |p| {
            if p.ends_with("two") {
                at.send(()).unwrap();
                on.lock().unwrap().recv().unwrap();
            }
        });
        std::thread::scope(|s| {
            let work = s.spawn(|| delete(&paths, false, None, &bin, &deletions));
            reached.recv().unwrap();
            deletions.close();
            let end = s.spawn(|| { deletions.settle(Duration::from_millis(300)); Instant::now() });
            std::thread::sleep(Duration::from_millis(100));
            assert!(!end.is_finished(), "the end waits for the running deletion");
            go.send(()).unwrap();
            let v = work.join().unwrap();
            let answered = Instant::now();
            assert_eq!(words(&v), ["in_bin", "in_bin", "stayed closing"]);
            assert!(end.join().unwrap() + Duration::from_millis(50) >= answered + Duration::from_millis(300), "and rests after it");
        });
        assert!(d.join("three").exists());

        // A deletion that comes after Quit has begun.
        let late = things(&d, &["late"]);
        for permanent in [false, true] {
            assert_eq!(words(&delete(&late, permanent, None, &bin, &deletions)), ["stayed closing"]);
        }
        assert!(d.join("late").exists());
        // The end didn't come after all, for example because the new Companion couldn't start.
        deletions.open_again();
        assert_eq!(words(&delete(&late, false, None, &bin, &deletions)), ["in_bin"]);
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn b84_without_a_deletion_the_end_waits_for_nothing() {
        let deletions = Deletions::new();
        deletions.close();
        let t = Instant::now();
        deletions.settle(Duration::from_secs(60));
        assert!(t.elapsed() < Duration::from_secs(5));
    }

    #[test]
    fn b84_a_duplicate_goes_only_while_its_twin_stays() {
        let d = tmp("twin");
        let paths: Vec<String> = ["a", "b", "c", "e", "f", "g", "h"].iter().map(|n| d.join(n).to_str().unwrap().to_string()).collect();
        for p in &paths {
            fs::write(p, "same bytes").unwrap();
        }
        let twin = |name: &str, mtime: Option<u64>| {
            let p = d.join(name);
            let now = fs::metadata(&p).map(|m| crate::tools::secs(&m)).unwrap_or(1);
            json!([{ "path": p.to_str().unwrap(), "size": 10, "mtime": mtime.unwrap_or(now) }])
        };
        fs::write(d.join("stays"), "same bytes").unwrap();
        fs::write(d.join("changed"), "SAME bytes").unwrap();
        fs::write(d.join("longer"), "same bytes, and more").unwrap();
        let bin = TestBin::new(d.join("bin"));
        let twins = json!({
            paths[0].as_str(): twin("stays", None),
            // The date can't show it, the bytes can.
            paths[1].as_str(): twin("stays", Some(0)),
            paths[2].as_str(): twin("changed", Some(1)),
            paths[3].as_str(): twin("longer", None),
            paths[4].as_str(): twin("none", None),
            // The only twin is itself on the way out.
            paths[5].as_str(): twin("a", None),
        });
        let v = delete(&paths, false, Some(&twins), &bin, &Deletions::new());
        assert_eq!(words(&v), ["in_bin", "in_bin", "stayed twin_gone", "stayed twin_gone", "stayed twin_gone", "stayed twin_gone", "stayed twin_gone"]);
        assert_eq!(bin.asked.lock().unwrap().len(), 2, "Windows is never asked about the others");

        // The twin goes in the middle, right before the second one.
        let two = things(&d, &["x1", "x2"]);
        for p in &two {
            fs::write(p, "same bytes").unwrap();
        }
        let mut bin = TestBin::new(d.join("bin"));
        let stays = d.join("stays");
        bin.during = Box::new(move |_| { let _ = fs::remove_file(&stays); });
        let twins = json!({ two[0].as_str(): twin("stays", None), two[1].as_str(): twin("stays", None) });
        assert_eq!(words(&delete(&two, false, Some(&twins), &bin, &Deletions::new())), ["in_bin", "stayed twin_gone"]);

        // A link to the duplicate is no copy of it.
        #[cfg(unix)]
        {
            let p = things(&d, &["real"]);
            std::os::unix::fs::symlink(d.join("real"), d.join("link")).unwrap();
            let twins = json!({ p[0].as_str(): [{ "path": d.join("link").to_str().unwrap(), "size": 4, "mtime": crate::tools::secs(&fs::metadata(d.join("real")).unwrap()) }] });
            assert_eq!(words(&delete(&p, false, Some(&twins), &bin, &Deletions::new())), ["stayed twin_gone"]);
        }
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn b84_in_the_bin_only_when_windows_says_so_and_it_is_there() {
        let told = |success, found_in_bin, still_there| judge(Told { success, found_in_bin, still_there }, || Reason::InUse);
        assert_eq!(told(true, true, false), Outcome::InBin);
        // Success without a place, or with something else there.
        assert_eq!(told(true, false, false), Outcome::Unclear(None));
        assert_eq!(told(true, false, true), Outcome::Stayed(Reason::InUse));
        assert_eq!(told(false, false, true), Outcome::Stayed(Reason::InUse));
        assert_eq!(told(false, true, false), Outcome::Unclear(None));
        assert_eq!(told(false, false, false), Outcome::Unclear(None));

        for (code, why) in [
            (0x8027_0027, Some(Reason::InUse)),
            (0x8007_0020, Some(Reason::InUse)),
            (0x8027_0038, Some(Reason::PathTooLong)),
            (0x8027_0037, Some(Reason::TooLargeOrOff)),
            (0x8027_003A, Some(Reason::NoBin)),
            (0x8027_0021, None),
            (0, None),
        ] {
            assert_eq!(named(code), why, "{code:#x}");
        }
        assert_eq!(named_for_good(0x20), Some(Reason::InUse));
        assert_eq!(named_for_good(0x79), Some(Reason::PathTooLong));
    }

    #[test]
    fn b84_a_look_through_a_folder_stops_at_links_and_in_time() {
        let d = tmp("look");
        fs::create_dir_all(d.join("a/b")).unwrap();
        fs::write(d.join("a/b/c"), "1").unwrap();
        let mut seen = 0;
        assert_eq!(look_through(&d, Duration::from_secs(30), &mut |_, _| { seen += 1; false }), Some(false));
        assert_eq!(seen, 4);
        assert_eq!(look_through(&d, Duration::from_secs(30), &mut |p, _| p.ends_with("c")), Some(true));
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&d, d.join("a/round")).unwrap();
            let mut seen = 0;
            assert_eq!(look_through(&d, Duration::from_secs(30), &mut |_, _| { seen += 1; false }), Some(false));
            assert_eq!(seen, 5, "the link itself, not what it leads to");
        }
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn b84_a_folder_that_was_not_deleted_for_good_may_have_lost_a_part() {
        let d = tmp("part");
        fs::write(d.join("f"), "1").unwrap();
        assert_eq!(after_for_good(&d, true, || Reason::InUse), Outcome::Unclear(Some(Reason::InUse)));
        assert_eq!(after_for_good(&d.join("f"), false, || Reason::InUse), Outcome::Stayed(Reason::InUse));
        assert_eq!(after_for_good(&d.join("none"), false, || Reason::InUse), Outcome::Unclear(None));
        fs::remove_dir_all(&d).unwrap();
    }
}
