//! Which file or folder a handle or a path is, so a swap or an edit there is seen before anything is
//! published, served or removed. The file part came from usb_bridge.rs (Build 75, NX075-04); Build 79 uses
//! it for the staged copies of Save to PC and of copies on this PC, and for the test folders.

use std::fs::{self, File};
use std::io;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

/// Build 75 (NX075-04): which file an open handle is, with its size and times, so a change to the
/// file or a swap at its path is seen before the iPhone is asked to keep it.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct FileIdentity {
    pub volume: u64,
    pub index: u64,
    pub len: u64,
    pub written: u64,
    pub changed: u64,
}

#[cfg(unix)]
pub(crate) fn file_identity(f: &File) -> Option<FileIdentity> {
    use std::os::unix::fs::MetadataExt;
    let m = f.metadata().ok()?;
    let at = |s: i64, ns: i64| (s as u64).wrapping_mul(1_000_000_000).wrapping_add(ns as u64);
    Some(FileIdentity { volume: m.dev(), index: m.ino(), len: m.len(), written: at(m.mtime(), m.mtime_nsec()), changed: at(m.ctime(), m.ctime_nsec()) })
}

#[cfg(windows)]
pub(crate) fn file_identity(f: &File) -> Option<FileIdentity> {
    use std::os::windows::io::AsRawHandle;
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct FileTime { low: u32, high: u32 }
    // BY_HANDLE_FILE_INFORMATION
    #[repr(C)]
    struct HandleInfo {
        attributes: u32,
        created: FileTime,
        accessed: FileTime,
        written: FileTime,
        volume_serial: u32,
        size_high: u32,
        size_low: u32,
        links: u32,
        index_high: u32,
        index_low: u32,
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn GetFileInformationByHandle(file: *mut std::ffi::c_void, info: *mut HandleInfo) -> i32;
    }
    let mut info = std::mem::MaybeUninit::<HandleInfo>::zeroed();
    if unsafe { GetFileInformationByHandle(f.as_raw_handle() as *mut std::ffi::c_void, info.as_mut_ptr()) } == 0 {
        return None;
    }
    let i = unsafe { info.assume_init() };
    let wide = |hi: u32, lo: u32| ((hi as u64) << 32) | lo as u64;
    Some(FileIdentity {
        volume: i.volume_serial as u64,
        index: wide(i.index_high, i.index_low),
        len: wide(i.size_high, i.size_low),
        written: wide(i.written.high, i.written.low),
        changed: wide(i.created.high, i.created.low),
    })
}

#[cfg(not(any(unix, windows)))]
pub(crate) fn file_identity(f: &File) -> Option<FileIdentity> {
    let m = f.metadata().ok()?;
    let written = m.modified().ok()?.duration_since(std::time::UNIX_EPOCH).ok()?.as_nanos() as u64;
    Some(FileIdentity { volume: 0, index: 0, len: m.len(), written, changed: 0 })
}

/// The file at `path` is still the one open as `held`, unchanged.
pub(crate) fn same_file(held: &File, path: &Path, first: &FileIdentity) -> bool {
    file_identity(held).as_ref() == Some(first) && is_at(path, first)
}

/// Build 79 (NX079-06): the file at `path` is the one `first` describes, with the same size and time. A link
/// put there in its place is another file.
pub(crate) fn is_at(path: &Path, first: &FileIdentity) -> bool {
    fs::symlink_metadata(path).is_ok_and(|m| m.is_file() && !is_link(&m))
        && File::open(path).ok().and_then(|f| file_identity(&f)).as_ref() == Some(first)
}

/// A symbolic link, or on Windows any reparse point (a junction too).
fn is_link(m: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if m.file_attributes() & 0x400 != 0 {
            return true;
        }
    }
    m.file_type().is_symlink()
}

/// Build 79 (NX079-08): which folder is at `path` (its drive and its number there). None for a link, a
/// junction, a file or nothing, so a folder replaced by any of them is never taken for the first one.
#[cfg(test)]
pub(crate) fn folder_identity(path: &Path) -> Option<(u64, u64)> {
    let m = fs::symlink_metadata(path).ok()?;
    if is_link(&m) || !m.is_dir() {
        return None;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Some((m.dev(), m.ino()))
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // FILE_FLAG_BACKUP_SEMANTICS opens a folder; FILE_FLAG_OPEN_REPARSE_POINT never goes through a link.
        let f = fs::OpenOptions::new().access_mode(0).custom_flags(0x0200_0000 | 0x0020_0000).open(path).ok()?;
        file_identity(&f).map(|i| (i.volume, i.index))
    }
    #[cfg(not(any(unix, windows)))]
    {
        Some((0, 0))
    }
}

/// Build 79 (NX079-06): a staged copy that is complete, as it was when it was closed. It lies in a folder other
/// programs can write to, so it is looked at again right before it is given its name: only this very file,
/// untouched, is ever published.
#[derive(Debug)]
pub(crate) struct Finished {
    path: PathBuf,
    id: Option<FileIdentity>,
    len: u64,
    modified: Option<SystemTime>,
}

impl Finished {
    /// Writes `out` through to the disk, closes it and notes which file it is. `path` is where it was made.
    pub fn close(path: &Path, out: File) -> io::Result<Finished> {
        out.sync_all()?;
        let made = file_identity(&out);
        let len = out.metadata()?.len();
        drop(out);
        // Windows may set the time once more when a file is closed, so it is read after that.
        let f = match File::open(path) {
            Ok(f) => f,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Err(e),
            // A virus scanner holds it at this moment. `intact` tells once it is let go.
            Err(_) => return Ok(Finished { path: path.to_path_buf(), id: made, len, modified: None }),
        };
        let id = file_identity(&f);
        let same = |a: &FileIdentity, b: &FileIdentity| (a.volume, a.index, a.len) == (b.volume, b.index, b.len);
        if let (Some(made), Some(now)) = (&made, &id) {
            if !same(made, now) {
                return Err(io::Error::other("The copy was changed before it was finished."));
            }
        }
        Finished::of(path, &f, id)
    }

    /// The file at `path` as it is now; the caller knows that its bytes are the right ones.
    pub fn now(path: &Path) -> io::Result<Finished> {
        let f = File::open(path)?;
        Finished::of(path, &f, file_identity(&f))
    }

    /// The file open as `f`, noted before its bytes are read and compared. `intact` then sees every later change.
    pub fn read(path: &Path, f: &File) -> io::Result<Finished> {
        Finished::of(path, f, file_identity(f))
    }

    fn of(path: &Path, f: &File, id: Option<FileIdentity>) -> io::Result<Finished> {
        let m = f.metadata()?;
        Ok(Finished { path: path.to_path_buf(), id, len: m.len(), modified: m.modified().ok() })
    }

    /// The same file is still there with the same size and time. A drive that doesn't number its files is
    /// judged by size and time.
    pub fn intact(&self) -> bool {
        match &self.id {
            Some(id) => is_at(&self.path, id),
            None => fs::symlink_metadata(&self.path)
                .is_ok_and(|m| m.is_file() && !is_link(&m) && m.len() == self.len && m.modified().ok() == self.modified),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn b79_a_swapped_or_edited_file_and_a_replaced_folder_are_seen() {
        let dir = std::env::temp_dir().join(format!("nx-id-{}", crate::crypto::generate_hex_id().unwrap()));
        fs::create_dir_all(dir.join("a")).unwrap();
        let file = dir.join("f.bin");
        fs::write(&file, b"one").unwrap();
        let first = file_identity(&File::open(&file).unwrap()).unwrap();
        assert!(is_at(&file, &first));
        // Another file under the same name, with the same bytes.
        fs::rename(&file, dir.join("old.bin")).unwrap();
        fs::write(&file, b"one").unwrap();
        assert!(!is_at(&file, &first));
        // The first file, longer now.
        fs::write(dir.join("old.bin"), b"one more").unwrap();
        assert!(!is_at(&dir.join("old.bin"), &first));

        // A finished copy: replaced, edited or gone, it isn't the one that was finished.
        let stage = dir.join(".NX-x.part");
        let finish = || {
            use std::io::Write;
            let _ = fs::remove_file(&stage);
            let mut out = File::create_new(&stage).unwrap();
            out.write_all(b"copied").unwrap();
            Finished::close(&stage, out).unwrap()
        };
        assert!(finish().intact());
        let done = finish();
        fs::write(&stage, b"copied and changed").unwrap();
        assert!(!done.intact());
        let done = finish();
        fs::rename(&stage, dir.join("away")).unwrap();
        assert!(!done.intact());
        fs::write(&stage, b"copied").unwrap();
        assert!(!done.intact(), "the same bytes in another file");

        let folder = folder_identity(&dir.join("a")).unwrap();
        assert_eq!(folder_identity(&dir.join("a")), Some(folder));
        assert_eq!(folder_identity(&file), None);
        assert_eq!(folder_identity(&dir.join("none")), None);
        fs::rename(dir.join("a"), dir.join("b")).unwrap();
        fs::create_dir(dir.join("a")).unwrap();
        assert_ne!(folder_identity(&dir.join("a")), Some(folder));
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(dir.join("b"), dir.join("c")).unwrap();
            assert_eq!(folder_identity(&dir.join("c")), None, "a link is never the folder it points to");
            std::os::unix::fs::symlink(&file, dir.join("l.bin")).unwrap();
            let now = file_identity(&File::open(&file).unwrap()).unwrap();
            assert!(is_at(&file, &now) && !is_at(&dir.join("l.bin"), &now));
        }
        let _ = fs::remove_dir_all(&dir);
    }
}
