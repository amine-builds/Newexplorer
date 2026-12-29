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
}
