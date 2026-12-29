//! Build 79 (NX079-06): the unfinished copies Save to PC is writing, noted beside the Companion's settings.
//!
//! A save writes to a hidden `.NX-usb-save-…` file in the shared folder and gives it its name at the end. If
//! the PC is shut down in between (a paused save can wait for hours), that file stays, and NewExplorer's own
//! lists hide it. At the next start the Companion finds it from this note and asks whether to remove it.
//!
//! Only a file that is still the very one that was noted (its drive and number there) is ever offered or
//! removed, never one that merely has such a name.

use std::fs::{self, File};
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::file_id::file_identity;

pub const FILE_NAME: &str = "unfinished-saves.json";
/// How a staged copy of Save to PC is called.
pub const PREFIX: &str = ".NX-usb-save-";
/// Build 83: how a staged PC-side copy is called.
pub const COPY_PREFIX: &str = ".NX-copy-";
/// Most notes kept.
const MOST: usize = 64;

#[derive(Clone, Debug, PartialEq)]
struct Note {
    id: String,
    /// The start of the Companion it was made in; the ones of this start are still being written.
    run: String,
    path: PathBuf,
    volume: u64,
    index: u64,
    at: u64,
}

impl Note {
    fn to_json(&self) -> Value {
        json!({"id": self.id, "run": self.run, "path": self.path.to_string_lossy(), "volume": self.volume, "index": self.index, "at": self.at})
    }

    fn from_json(v: &Value) -> Option<Note> {
        let word = |k: &str| v[k].as_str().filter(|s| !s.is_empty()).map(str::to_string);
        Some(Note { id: word("id")?, run: word("run")?, path: PathBuf::from(word("path")?),
                    volume: v["volume"].as_u64()?, index: v["index"].as_u64()?, at: v["at"].as_u64()? })
    }

    /// The size of the noted file, while it is still that file.
    fn there(&self) -> Option<u64> {
        let name = self.path.file_name()?.to_string_lossy().into_owned();
        let m = fs::symlink_metadata(&self.path).ok()?;
        if !(name.starts_with(PREFIX) || name.starts_with(COPY_PREFIX)) || !m.is_file() || m.file_type().is_symlink() {
            return None;
        }
        let now = file_identity(&File::open(&self.path).ok()?)?;
        ((now.volume, now.index) == (self.volume, self.index)).then_some(now.len)
    }
}

/// An unfinished copy left by an earlier start.
#[derive(Clone, Debug, PartialEq)]
pub struct Left {
    pub id: String,
    pub size: u64,
    pub at: u64,
}

pub struct Stages {
    file: Option<PathBuf>,
    run: String,
    notes: Mutex<Vec<Note>>,
}

impl Stages {
    pub fn open(dir: Option<&Path>) -> Stages {
        let file = dir.map(|d| d.join(FILE_NAME));
        let notes = file.as_ref().and_then(|f| fs::read(f).ok())
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .and_then(|v| v.as_array().map(|a| a.iter().filter_map(Note::from_json).take(MOST).collect()))
            .unwrap_or_default();
        Stages { file, run: crate::crypto::generate_hex_id().unwrap_or_else(|_| "0".into()), notes: Mutex::new(notes) }
    }

    fn save(&self, notes: &[Note]) {
        let Some(file) = &self.file else { return };
        if notes.is_empty() {
            let _ = fs::remove_file(file);
            return;
        }
        let body = Value::Array(notes.iter().map(Note::to_json).collect()).to_string();
        let tmp = file.with_extension("json.tmp");
        if fs::write(&tmp, body).is_ok() {
            let _ = fs::rename(&tmp, file);
        }
    }

    /// Notes a staged copy that was just made. Without an identity it isn't noted: it could never be told
    /// from another file later.
    pub fn began(&self, path: &Path, made: &File) -> Option<String> {
        let id = file_identity(made)?;
        let note = Note {
            id: crate::crypto::generate_hex_id().ok()?, run: self.run.clone(), path: path.to_path_buf(),
            volume: id.volume, index: id.index,
            at: SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0),
        };
        let name = note.id.clone();
        let mut notes = self.notes.lock().unwrap_or_else(|p| p.into_inner());
        notes.push(note);
        if notes.len() > MOST {
            notes.remove(0);
        }
        self.save(&notes);
        Some(name)
    }

    /// The staged copy got its name, or was removed.
    pub fn over(&self, id: &str) {
        let mut notes = self.notes.lock().unwrap_or_else(|p| p.into_inner());
        notes.retain(|n| n.id != id);
        self.save(&notes);
    }

    /// The copies earlier starts left behind. Notes of files that are gone are dropped.
    pub fn left(&self) -> Vec<Left> {
        let mut notes = self.notes.lock().unwrap_or_else(|p| p.into_inner());
        let before = notes.len();
        // A drive that isn't plugged in now may come back, so only a folder that is there can say "gone".
        notes.retain(|n| n.run == self.run || n.there().is_some() || n.path.parent().is_some_and(|d| !d.is_dir()));
        if notes.len() != before {
            self.save(&notes);
        }
        notes.iter().filter(|n| n.run != self.run)
            .filter_map(|n| n.there().map(|size| Left { id: n.id.clone(), size, at: n.at })).collect()
    }

    /// Removes the copies with these ids that earlier starts left; how many are gone. Each is looked at again
    /// first, so only the noted file itself is deleted.
    pub fn remove(&self, ids: &[String]) -> usize {
        let mut notes = self.notes.lock().unwrap_or_else(|p| p.into_inner());
        let mut gone = 0;
        notes.retain(|n| {
            if n.run == self.run || !ids.contains(&n.id) || n.there().is_none() {
                return true;
            }
            let removed = fs::remove_file(&n.path).is_ok();
            gone += usize::from(removed);
            !removed
        });
        self.save(&notes);
        gone
    }

}

static STAGES: OnceLock<Stages> = OnceLock::new();

/// Set once at start; until then (and in tests) nothing is written.
pub fn init(dir: &Path) {
    let _ = STAGES.set(Stages::open(Some(dir)));
}

pub fn stages() -> &'static Stages {
    STAGES.get_or_init(|| Stages::open(None))
}


// MARK: - Build 83 (section 6, rules 1-2): one-time cleanup of old saved tuning & test folders

const OLD_TUNING_FILE: &str = "transfer-tuning.json";
const OLD_BENCH_HISTORY_FILE: &str = "bench-history.json";
const OLD_BENCH_DIR_NAME: &str = "bench";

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

#[cfg(windows)]
fn link_to_folder(meta: &fs::Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
    meta.file_attributes() & FILE_ATTRIBUTE_DIRECTORY != 0
}

#[cfg(not(windows))]
fn link_to_folder(_meta: &fs::Metadata) -> bool {
    false
}

/// Removes a link or junction itself, never what it points to (B76-12).
fn remove_link(path: &Path, meta: &fs::Metadata) -> std::io::Result<()> {
    if cfg!(windows) && link_to_folder(meta) {
        fs::remove_dir(path)
    } else {
        fs::remove_file(path)
    }
}

/// Removes one old bench session entry directly inside `base` whose name is a 32-hex session id.
pub fn remove_old_bench_entry(base: &Path, id: &str) -> std::io::Result<()> {
    if !crate::fs_ops::valid_id(id) {
        return Err(std::io::Error::new(std::io::ErrorKind::InvalidInput, "not a session"));
    }
    let dir = base.join(id);
    match fs::symlink_metadata(&dir) {
        Ok(m) if is_link(&m) => remove_link(&dir, &m),
        Ok(m) if m.is_dir() => fs::remove_dir_all(&dir),
        Ok(_) => fs::remove_file(&dir),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(e) => Err(e),
    }
}

/// Build 83 (section 6, rule 1): removes saved manual transfer-tuning settings once on startup.
pub fn clear_saved_tuning(dir: &Path) {
    for name in [OLD_TUNING_FILE, OLD_BENCH_HISTORY_FILE] {
        let p = dir.join(name);
        if fs::symlink_metadata(&p).is_ok() {
            let _ = fs::remove_file(&p);
        }
    }
}

/// Build 83 (section 6, rule 2): removes old test folders under `dir/bench` using the exact same
/// 32-hex id check and link/junction-safe removal as `bench::init` did.
pub fn sweep_old_bench_dirs(dir: &Path) {
    let base = dir.join(OLD_BENCH_DIR_NAME);
    // A link or a junction in its place leads to somebody's files.
    if !fs::symlink_metadata(&base).is_ok_and(|m| m.is_dir() && !is_link(&m)) {
        return;
    }
    if let Ok(list) = fs::read_dir(&base) {
        for e in list.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if crate::fs_ops::valid_id(&name) {
                let _ = remove_old_bench_entry(&base, &name);
            }
        }
        // Remove the empty `bench` directory itself if nothing else remains.
        let _ = fs::remove_dir(&base);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    /// NX079-06: a copy left by an earlier start is found and removed; the one being written now, a finished
    /// one, another file under the same name and a file nobody noted are never touched.
    #[test]
    fn b79_only_the_noted_leftover_is_offered_and_removed() {
        let dir = std::env::temp_dir().join(format!("nx-stages-{}", crate::crypto::generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let make = |name: &str| {
            let path = dir.join(format!("{PREFIX}{name}"));
            let mut f = File::create_new(&path).unwrap();
            f.write_all(b"part").unwrap();
            (path, f)
        };
        let first = Stages::open(Some(&dir));
        let (left, f) = make("left");
        first.began(&left, &f).unwrap();
        let (swapped, f2) = make("swapped");
        first.began(&swapped, &f2).unwrap();
        let (done, f3) = make("done");
        let id = first.began(&done, &f3).unwrap();
        first.over(&id);
        let (stranger, _) = make("stranger");
        assert!(first.left().is_empty(), "this start is still writing them");
        drop((f, f2, f3));

        // The next start.
        fs::rename(&swapped, dir.join("mine.bin")).unwrap();
        fs::write(&swapped, b"another file").unwrap();
        let next = Stages::open(Some(&dir));
        let (now, f4) = make("now");
        next.began(&now, &f4).unwrap();
        let found = next.left();
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].size, 4);
        assert_eq!(next.remove(&["other".into()]), 0);
        assert_eq!(next.remove(&[found[0].id.clone()]), 1);
        assert!(!left.exists() && next.left().is_empty());
        for kept in [&swapped, &dir.join("mine.bin"), &done, &stranger, &now] {
            assert!(kept.exists(), "{kept:?}");
        }

        // Not removed: it is there to be asked about at the start after that. Gone by itself: forgotten.
        drop(f4);
        assert_eq!(Stages::open(Some(&dir)).left().len(), 1);
        fs::remove_file(&now).unwrap();
        assert!(Stages::open(Some(&dir)).left().is_empty());
        assert!(!dir.join(FILE_NAME).exists(), "nothing noted, no file");
        let _ = fs::remove_dir_all(&dir);
    }

    /// Build 83 (section 2, rule 11): a PC-side copy part left by a crash is found by its note, never by name alone.
    #[test]
    fn b83_copy_stage_leftover_is_found_by_note_only() {
        let dir = std::env::temp_dir().join(format!("nx-copy-stages-{}", crate::crypto::generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let make = |name: &str| {
            let path = dir.join(format!(".NX-copy-{name}"));
            let mut f = File::create_new(&path).unwrap();
            f.write_all(b"copy-part").unwrap();
            (path, f)
        };
        let first = Stages::open(Some(&dir));
        let (left, f1) = make("left");
        first.began(&left, &f1).unwrap();
        let (swapped, f2) = make("swapped");
        first.began(&swapped, &f2).unwrap();
        let (stranger, _) = make("stranger");
        drop((f1, f2));

        fs::rename(&swapped, dir.join("kept.bin")).unwrap();
        fs::write(&swapped, b"different-file").unwrap();

        let next = Stages::open(Some(&dir));
        let found = next.left();
        assert_eq!(found.len(), 1, "only the noted copy part with matching file identity");
        assert_eq!(found[0].size, 9);
        assert_eq!(next.remove(&[found[0].id.clone()]), 1);
        assert!(!left.exists() && next.left().is_empty());
        assert!(swapped.exists() && dir.join("kept.bin").exists() && stranger.exists());
        let _ = fs::remove_dir_all(&dir);
    }

    /// B76-12 (kept from removed bench.rs): removing a link-named session deletes only the link, never its target.
    #[test]
    fn b76_12_a_session_folder_that_is_a_link_is_removed_as_a_link() {
        let root = std::env::temp_dir().join(format!("nx-b83-s6-link-{}", crate::crypto::generate_hex_id().unwrap()));
        let base = root.join("bench");
        let outside = root.join("user-files");
        fs::create_dir_all(&base).unwrap();
        fs::create_dir_all(&outside).unwrap();
        fs::write(outside.join("keep.txt"), b"mine").unwrap();
        let id = "0123456789abcdef0123456789abcdef";
        let link = base.join(id);
        #[cfg(unix)]
        std::os::unix::fs::symlink(&outside, &link).unwrap();
        #[cfg(windows)]
        let linked = std::os::windows::fs::symlink_dir(&outside, &link).is_ok();
        #[cfg(unix)]
        let linked = true;
        if linked {
            sweep_old_bench_dirs(&root);
            assert!(fs::symlink_metadata(&link).is_err(), "link should be removed");
            assert_eq!(fs::read(outside.join("keep.txt")).unwrap(), b"mine", "target must stay untouched");
        }
        let _ = fs::remove_dir_all(&root);
    }

    #[cfg(windows)]
    #[test]
    fn b76_12_a_junction_is_removed_as_a_link_on_windows() {
        let root = std::env::temp_dir().join(format!("nx-b83-s6-junc-{}", crate::crypto::generate_hex_id().unwrap()));
        let base = root.join("bench");
        let outside = root.join("user-files");
        fs::create_dir_all(&base).unwrap();
        fs::create_dir_all(&outside).unwrap();
        fs::write(outside.join("keep.txt"), b"mine").unwrap();
        let id = "fedcba9876543210fedcba9876543210";
        let link = base.join(id);
        let ok = std::process::Command::new("cmd")
            .args(["/C", "mklink", "/J"])
            .arg(&link)
            .arg(&outside)
            .output()
            .is_ok_and(|o| o.status.success());
        assert!(ok, "mklink /J failed");
        sweep_old_bench_dirs(&root);
        assert!(fs::symlink_metadata(&link).is_err(), "junction should be removed");
        assert_eq!(fs::read(outside.join("keep.txt")).unwrap(), b"mine", "junction target must stay untouched");
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn b83_clear_saved_tuning_and_sweep_old_bench_dirs() {
        let root = std::env::temp_dir().join(format!("nx-b83-s6-clean-{}", crate::crypto::generate_hex_id().unwrap()));
        let bench_dir = root.join("bench");
        let old_id = "0123456789abcdef0123456789abcdef";
        fs::create_dir_all(bench_dir.join(old_id)).unwrap();
        fs::write(bench_dir.join(old_id).join("payload.bin"), b"test").unwrap();
        fs::write(bench_dir.join("not-a-session-id.txt"), b"keep").unwrap();
        fs::write(root.join("transfer-tuning.json"), br#"{"advanced":true}"#).unwrap();
        fs::write(root.join("bench-history.json"), b"[]").unwrap();

        clear_saved_tuning(&root);
        sweep_old_bench_dirs(&root);

        assert!(!root.join("transfer-tuning.json").exists(), "saved tuning file must be removed once");
        assert!(!root.join("bench-history.json").exists(), "old bench history must be removed once");
        assert!(!bench_dir.join(old_id).exists(), "old 32-hex bench session dir must be removed");
        assert!(bench_dir.join("not-a-session-id.txt").exists(), "non-session file must never be removed");

        // Report facts report no saved tuning.
        let facts = crate::report::pc_facts("none");
        assert!(!facts.advanced);
        assert_eq!(facts.saved_settings, 0);

        let _ = fs::remove_dir_all(&root);
    }

    /// Build 83 (review, 5): an old test folder that is itself a link or a junction leads to somebody's files.
    #[test]
    fn b83_review_an_old_test_folder_that_is_a_link_is_left_alone() {
        let root = std::env::temp_dir().join(format!("nx-b83-r5-{}", crate::crypto::generate_hex_id().unwrap()));
        let mine = root.join("user-files").join("0123456789abcdef0123456789abcdef");
        fs::create_dir_all(&mine).unwrap();
        fs::write(mine.join("keep.txt"), b"mine").unwrap();
        let bench = root.join("bench");
        #[cfg(unix)]
        std::os::unix::fs::symlink(root.join("user-files"), &bench).unwrap();
        #[cfg(windows)]
        assert!(std::process::Command::new("cmd").args(["/C", "mklink", "/J"]).arg(&bench).arg(root.join("user-files"))
            .stdout(std::process::Stdio::null()).stderr(std::process::Stdio::null()).status().unwrap().success());
        sweep_old_bench_dirs(&root);
        assert_eq!(fs::read(mine.join("keep.txt")).unwrap(), b"mine");
        #[cfg(windows)]
        let _ = fs::remove_dir(&bench);
        let _ = fs::remove_dir_all(&root);
    }
}
