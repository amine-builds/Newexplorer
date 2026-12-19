//! Private spool for bounded, read-only iPhone document previews. No user-controlled path.
use crate::crypto::{generate_hex_id, Sha256};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Seek, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;

pub const LIMIT: u64 = 8 << 20;
static SLOT: Mutex<()> = Mutex::new(());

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
        let m = path.symlink_metadata()?;
        if plain(&m) && m.is_file() { fs::remove_file(path)?; }
    }
    Ok(())
}

fn local() -> io::Result<PathBuf> {
    std::env::var_os("LOCALAPPDATA").map(PathBuf::from).filter(|p| p.is_absolute())
        .ok_or_else(|| io::Error::other("Private storage unavailable"))
}

pub fn sweep(share: &Path) {
    if let Ok(base) = local() {
        let dir = base.join("NewExplorer-PrivatePreviews-v1");
        if dir.exists() {
            if let Ok(checked) = folder(&base, share) { let _ = cleanup(&checked); }
        }
    }
}

fn spool(dir: &Path, identity: &[&str], source: &mut impl Read, len: u64) -> io::Result<File> {
    if len > LIMIT || !crate::bench::room_for(dir, len) { return Err(io::Error::other("Preview too large")); }
    cleanup(dir)?;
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

pub fn read(share: &Path, identity: &[&str], source: &mut impl Read, len: u64) -> io::Result<Vec<u8>> {
    // Only one bounded spool at a time. Consume the same handle, never reopen by pathname.
    let _slot = SLOT.try_lock().map_err(|_| io::Error::other("Preview busy"))?;
    let dir = folder(&local()?, share)?;
    let mut file = spool(&dir, identity, source, len)?;
    let mut bytes = Vec::with_capacity(len as usize);
    file.read_to_end(&mut bytes)?;
    if bytes.len() != len as usize { return Err(io::ErrorKind::UnexpectedEof.into()); }
    Ok(bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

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
