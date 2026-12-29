//! Private spool for bounded, read-only iPhone document previews. No user-controlled path.
use crate::crypto::{generate_hex_id, Sha256};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub const LIMIT: u64 = 8 << 20;
const MAX_ITEMS: usize = 8;

fn plain(meta: &fs::Metadata) -> bool {
    #[cfg(windows)]
    {
        use std::os::windows::fs::MetadataExt;
        if meta.file_attributes() & 0x400 != 0 { return false; }
    }
    !meta.file_type().is_symlink()
}

fn folder(base: &Path, share: &Path) -> io::Result<PathBuf> {
    let base = base.canonicalize()?;
    let dir = base.join("NewExplorer-PrivatePreviews-v1");
    let shared = share.canonicalize()?;
    if dir.starts_with(&shared) || shared.starts_with(&dir) {
        return Err(io::Error::other("Preview storage overlaps the shared folder"));
    }
    let builder = &mut fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    if let Err(e) = builder.create(&dir) {
        if e.kind() != io::ErrorKind::AlreadyExists { return Err(e); }
    }
    let meta = dir.symlink_metadata()?;
    if !meta.is_dir() || !plain(&meta) || dir.canonicalize()? != dir {
        return Err(io::Error::other("Invalid preview directory"));
    }
    Ok(dir)
}

fn cleanup(dir: &Path) -> io::Result<()> {
    for item in fs::read_dir(dir)? {
        let path = item?.path();
        let Some(key) = path.file_name().and_then(|n| n.to_str()).and_then(|s| s.strip_suffix(".nxpreview")) else { continue };
        if key.len() != 64 || !key.bytes().all(|b| b.is_ascii_hexdigit()) { continue; }
        // A live handle or a scanner may lock this file. Continue with the rest
        // and let the next launch retry any abandoned, still locked entries.
        if let Ok(m) = path.symlink_metadata() {
            if plain(&m) && m.is_file() { let _ = fs::remove_file(path); }
        }
    }
    Ok(())
}

#[cfg(test)]
fn local() -> io::Result<PathBuf> {
    // Loopback UI tests must never sweep a real user's previews.
    static BASE: std::sync::OnceLock<PathBuf> = std::sync::OnceLock::new();
    let path = BASE.get_or_init(|| std::env::temp_dir().join(generate_hex_id().unwrap()));
    fs::create_dir_all(path)?;
    Ok(path.clone())
}

#[cfg(not(test))]
fn local() -> io::Result<PathBuf> {
    std::env::var_os("LOCALAPPDATA").map(PathBuf::from).filter(|p| p.is_absolute())
        .ok_or_else(|| io::Error::other("Private storage unavailable"))
}

pub fn sweep(share: &Path) {
    if let Ok(base) = local() { sweep_at(&base, share); }
}

fn sweep_at(base: &Path, share: &Path) {
    if base.join("NewExplorer-PrivatePreviews-v1").exists() {
        if let Ok(checked) = folder(base, share) { let _ = cleanup(&checked); }
    }
}

fn spool(dir: &Path, identity: &[&str], source: &mut impl Read, len: u64) -> io::Result<File> {
    if len > LIMIT || !crate::fs_ops::room_for(dir, len) { return Err(io::Error::other("Preview too large")); }
    let mut hash = Sha256::new();
    for part in identity {
        hash.update(&(part.len() as u64).to_le_bytes());
        hash.update(part.as_bytes());
    }
    hash.update(generate_hex_id()?.as_bytes());
    let path = dir.join(format!("{}.nxpreview", hash.finalize_hex()));
    let mut options = OpenOptions::new();
    options.create_new(true).read(true).write(true);
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // FILE_FLAG_DELETE_ON_CLOSE. No other process may open or replace this file.
        options.share_mode(0).custom_flags(0x0400_0000);
    }
    let mut file = options.open(&path)?;
    #[cfg(unix)]
    fs::remove_file(path)?;
    if io::copy(&mut source.take(len), &mut file)? != len {
        return Err(io::ErrorKind::UnexpectedEof.into());
    }
    file.flush()?;
    file.rewind()?;
    Ok(file)
}

// Each session holds only exclusive, delete-on-close (Unix unlinked) files.
// Keep the original aggregate disk limit even while staging a miss.
struct Entry {
    key: String,
    file: File,
    len: u64,
}
#[derive(Default)]
struct State {
    generation: u64,
    entries: std::collections::VecDeque<Entry>,
}
#[derive(Default)]
pub struct Session {
    slot: Mutex<()>,
    state: Mutex<State>,
}

impl Session {
    pub fn clear(&self) {
        let mut state = self.state.lock().unwrap();
        state.generation = state.generation.wrapping_add(1);
        state.entries.clear();
    }

    // Revocation never waits on network I/O. A detached handle cannot return
    // to the session, or be served, after the generation changes.
    pub fn read<R: Read>(
        &self, share: &Path, identity: [&str; 5], valid: impl Fn() -> bool,
        verify: impl FnOnce(u64) -> bool, fetch: impl FnOnce() -> Option<(R, u64)>,
    ) -> io::Result<Vec<u8>> {
        let _slot = self.slot.try_lock().map_err(|_| io::Error::other("Preview busy"))?;
        let refused = || io::Error::other("Preview changed");
        let mut hash = Sha256::new();
        for part in identity {
            hash.update(&(part.len() as u64).to_le_bytes());
            hash.update(part.as_bytes());
        }
        let key = hash.finalize_hex();
        let (generation, cached) = {
            let mut state = self.state.lock().unwrap();
            let index = state.entries.iter().position(|e| e.key == key);
            (state.generation, index.and_then(|i| state.entries.remove(i)))
        };
        if !valid() { return Err(refused()); }
        let dir = folder(&local()?, share)?;
        let mut entry = if let Some(entry) = cached {
            if !verify(entry.len) { return Err(refused()); }
            entry
        } else {
            let (mut stream, len) = fetch().filter(|(_, n)| *n <= LIMIT).ok_or_else(refused)?;
            {
                let mut state = self.state.lock().unwrap();
                if generation != state.generation { return Err(refused()); }
                while state.entries.len() >= MAX_ITEMS || state.entries.iter().map(|e| e.len).sum::<u64>() + len > LIMIT {
                    state.entries.pop_front();
                }
            }
            Entry { key, file: spool(&dir, &identity, &mut stream, len)?, len }
        };
        entry.file.rewind()?;
        let mut bytes = vec![0; entry.len as usize];
        entry.file.read_exact(&mut bytes)?;
        if !valid() { return Err(refused()); }
        let mut state = self.state.lock().unwrap();
        if generation != state.generation { return Err(refused()); }
        state.entries.push_back(entry);
        Ok(bytes)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn preview_rechecks_scope_grant_and_generation_and_evicts_oldest() {
        let share = std::env::temp_dir().join(generate_hex_id().unwrap());
        fs::create_dir_all(&share).unwrap();
        let session = Session::default();
        let id = ["grant-A", "root", "scope", "/same.txt", "version"];
        let fetch = || Some((&b"one"[..], 3));
        let miss = |_| panic!("unexpected hit");
        let hit = || -> Option<(&[u8], u64)> { panic!("unexpected download") };
        assert_eq!(session.read(&share, id, || true, miss, fetch).unwrap(), b"one");
        assert_eq!(session.read(&share, id, || true, |n| n == 3, hit).unwrap(), b"one");
        for index in 0..5 {
            let mut other = id;
            other[index] = "different";
            assert_eq!(session.read(&share, other, || true, miss, || Some((&b"two"[..], 3))).unwrap(), b"two");
        }
        assert!(session.read(&share, id, || true, |_| { session.clear(); true }, hit).is_err());
        assert!(session.state.lock().unwrap().entries.is_empty());
        assert!(session.read(&share, id, || true, miss, || { session.clear(); fetch() }).is_err());
        assert!(session.read(&share, id, || false, miss, hit).is_err());
        assert!(session.read(&share, id, || true, miss, || Some((&b"x"[..], 2))).is_err());
        assert!(session.read(&share, id, || true, miss, || Some((&b"x"[..], LIMIT+1))).is_err());
        assert!(session.state.lock().unwrap().entries.is_empty());
        for i in 0..=MAX_ITEMS {
            let name = i.to_string();
            session.read(&share, ["a","b","c",&name,"v"], || true, miss, fetch).unwrap();
        }
        assert_eq!(session.state.lock().unwrap().entries.len(), MAX_ITEMS);
        session.read(&share, ["a","b","c","0","v"], || true, miss, fetch).unwrap();
        session.read(&share, id, || true, miss, || Some((io::repeat(0), LIMIT))).unwrap();
        assert_eq!(session.state.lock().unwrap().entries.len(), 1);
        session.clear();
        fs::remove_dir(share).unwrap();
    }

    #[test]
    fn interrupted_exit_and_startup_sweep_preserve_the_saved_copy() {
        // Exit a child test process without running Rust destructors. One live
        // handle and a simulated stale spool exercise both cleanup paths.
        const CHILD: &str = "NX_TEST_PREVIEW_CHILD";
        if let Some(base) = std::env::var_os(CHILD) {
            let base = PathBuf::from(base);
            let dir = folder(&base, &base.join("share")).unwrap();
            let _live = spool(&dir, &["preview"], &mut &b"live"[..], 4).unwrap();
            let stale = dir.join(format!("{}.nxpreview", "e".repeat(64)));
            File::create_new(stale).unwrap().write_all(b"abandoned").unwrap();
            std::process::exit(77);
        }
        let base = std::env::temp_dir().join(generate_hex_id().unwrap());
        let share = base.join("share");
        fs::create_dir_all(&share).unwrap();
        let saved = share.join("save.txt");
        fs::write(&saved, b"live").unwrap();
        let dir = folder(&base, &share).unwrap();
        let mut child = std::process::Command::new(std::env::current_exe().unwrap());
        #[cfg(windows)]
        {
            use std::os::windows::process::CommandExt;
            child.creation_flags(0x0800_0000);
        }
        let status = child.env(CHILD, &base).arg("--exact")
            .arg("preview_spool::tests::interrupted_exit_and_startup_sweep_preserve_the_saved_copy")
            .status().unwrap();
        assert_eq!(status.code(), Some(77));
        assert!(dir.join(format!("{}.nxpreview", "e".repeat(64))).exists());
        sweep_at(&base, &share);
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 0);
        assert_eq!(fs::read(saved).unwrap(), b"live");
        fs::remove_dir_all(base).unwrap();
    }

    #[cfg(windows)]
    #[test]
    fn locked_abandoned_file_is_retried_without_blocking_other_cleanup() {
        use std::os::windows::fs::OpenOptionsExt;
        let base = std::env::temp_dir().join(generate_hex_id().unwrap());
        let share = base.join("share");
        fs::create_dir_all(&share).unwrap();
        let dir = folder(&base, &share).unwrap();
        let locked = dir.join(format!("{}.nxpreview", "a".repeat(64)));
        let other = dir.join(format!("{}.nxpreview", "b".repeat(64)));
        let handle = OpenOptions::new().share_mode(0).create_new(true).write(true).open(&locked).unwrap();
        fs::write(&other, b"old").unwrap();
        sweep_at(&base, &share);
        assert!(locked.exists() && !other.exists());
        drop(handle);
        sweep_at(&base, &share);
        assert!(!locked.exists());
        fs::remove_dir_all(base).unwrap();
    }

    #[test]
    fn preview_is_bounded_and_only_owned_spools_are_removed() {
        let base = std::env::temp_dir().join(generate_hex_id().unwrap());
        let share = base.join("share");
        fs::create_dir_all(&share).unwrap();
        assert!(folder(&base, &base).is_err());
        let dir = folder(&base, &share).unwrap();
        fs::write(dir.join(format!("{}.nxpreview", "a".repeat(64))), b"old").unwrap();
        fs::write(share.join("explicit.txt"), b"saved").unwrap();
        fs::write(dir.join("unrelated.txt"), b"untouched").unwrap();
        let names = ["peer", "revision", "../../explicit.txt"];
        for data in [b"one", b"two"] {
            let mut file = spool(&dir, &names, &mut data.as_slice(), 3).unwrap();
            let mut out = Vec::new();
            file.read_to_end(&mut out).unwrap();
            assert_eq!(out, data);
        }
        assert!(spool(&dir, &names, &mut &b"x"[..], LIMIT + 1).is_err());
        assert!(spool(&dir, &names, &mut &b"x"[..], 2).is_err());
        // Abandoned after an interrupted exit. A new launch sweeps only our files.
        cleanup(&dir).unwrap();
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 1);
        assert_eq!(fs::read(share.join("explicit.txt")).unwrap(), b"saved");
        #[cfg(unix)]
        {
            let link = dir.join(format!("{}.nxpreview", "f".repeat(64)));
            std::os::unix::fs::symlink(share.join("explicit.txt"), &link).unwrap();
            cleanup(&dir).unwrap();
            assert!(link.is_symlink());
        }
        fs::remove_dir_all(base).unwrap();
    }
}
