//! Build 87: what a trusted device may do with the files of this PC. It has places, each one a folder with one of three levels, and the
//! level is never more from outside than at home. Who may send which request at all stands in `road.rs`, which asks for the level of the
//! place. What depends on the request itself (a name that is taken, the app's own unfinished file) is asked again in `server.rs`, right
//! before the change.
//!
//! A device that was trusted before Build 87 has no rules of its own: the shared folder, with everything.

use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::crypto::Sha256;
use crate::road::Road;

/// Most places of one device.
pub const MAX_PLACES: usize = 12;

/// What may be done in a place. Each one holds the ones before it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Level {
    /// Closed.
    Nothing,
    /// List, read, search, size, checksum.
    Look,
    /// And new files and folders, with a name that is free.
    Add,
    /// And replace, rename, move and delete. Cut needs it, because it deletes at the end.
    All,
}

impl Level {
    pub fn word(self) -> &'static str {
        match self {
            Level::Nothing => "nothing",
            Level::Look => "look",
            Level::Add => "add",
            Level::All => "all",
        }
    }

    /// One that can be chosen.
    pub fn parse(s: &str) -> Option<Level> {
        [Level::Look, Level::Add, Level::All].into_iter().find(|l| l.word() == s)
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Place {
    /// As Windows itself wrote the path when it was chosen (`fs::canonicalize`). None: the shared folder of this PC, whichever it is.
    pub folder: Option<String>,
    pub level: Level,
}

/// The name of the shared folder in `X-NX-Place`.
pub const SHARED: &str = "shared";

impl Place {
    /// How a request names it. Nothing of the path can be read from it.
    pub fn id(&self) -> String {
        let Some(folder) = &self.folder else { return SHARED.into() };
        let mut h = Sha256::new();
        h.update(b"nx-place-v1\0");
        h.update(folder.as_bytes());
        h.finalize_hex()[..16].to_string()
    }

    fn path<'a>(&'a self, shared: &'a Path) -> &'a Path { self.folder.as_deref().map_or(shared, Path::new) }

    /// The folder as it is now. Nothing when it isn't there, when it is a file, or when another folder stands behind this path today, such
    /// as a link that was put in its place.
    fn open(&self, shared: &Path) -> Option<PathBuf> {
        let Some(folder) = &self.folder else { return Some(shared.to_path_buf()) };
        std::fs::canonicalize(folder).ok().filter(|now| now.as_path() == Path::new(folder) && now.is_dir())
    }

    /// Whether it can be opened now, for the window, which asks every few seconds. A drive in the network that doesn't answer can take half a
    /// minute to say so. So the look runs beside it, and until there is an answer the last one counts.
    pub fn is_there(&self, shared: &Path) -> bool {
        type Seen = std::collections::HashMap<PathBuf, (bool, Option<Instant>)>;
        static SEEN: OnceLock<Arc<Mutex<Seen>>> = OnceLock::new();
        let seen = SEEN.get_or_init(Default::default).clone();
        let (path, place, root) = (self.path(shared).to_path_buf(), self.clone(), shared.to_path_buf());
        let held = |s: &Arc<Mutex<Seen>>| s.lock().unwrap_or_else(|p| p.into_inner()).get(&path).copied();
        if let Some((there, at)) = held(&seen) {
            if at.is_none_or(|t| t.elapsed() < Duration::from_secs(8)) { return there; }
        }
        let before = held(&seen).is_none_or(|(there, _)| there);
        // Asked now. None: no second look begins meanwhile.
        seen.lock().unwrap_or_else(|p| p.into_inner()).insert(path.clone(), (before, None));
        let (say, hear) = std::sync::mpsc::channel();
        let (book, name) = (seen.clone(), path.clone());
        std::thread::spawn(move || {
            let there = place.open(&root).is_some_and(|p| p.is_dir());
            book.lock().unwrap_or_else(|p| p.into_inner()).insert(name, (there, Some(Instant::now())));
            let _ = say.send(there);
        });
        hear.recv_timeout(Duration::from_millis(300)).unwrap_or(before)
    }
}

/// One lies in the other, or they are the same.
fn overlap(a: &Path, b: &Path) -> bool {
    // Windows itself wrote both, so the capitals agree. A folder that tells capitals apart is the exception, and there this is the safe side.
    let parts = |p: &Path| p.components().map(|c| c.as_os_str().to_string_lossy().to_lowercase()).collect::<Vec<_>>();
    let (a, b) = (parts(a), parts(b));
    let n = a.len().min(b.len());
    a[..n] == b[..n]
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Rules {
    pub places: Vec<Place>,
    /// Replace, rename, move and delete from outside too, where the place has them at home. Off at first.
    pub outside: bool,
}

/// Why a folder can't be a place.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoPlace { NotThere, Overlaps, TooMany }

impl NoPlace {
    pub fn words(self) -> &'static str {
        match self {
            NoPlace::NotThere => "This folder can't be opened.",
            NoPlace::Overlaps => "This device already has this folder, one inside it, or one around it.",
            NoPlace::TooMany => "A device can have 12 folders.",
        }
    }
}

impl Default for Rules {
    /// What a device had before there were rules.
    fn default() -> Self { Rules::shared(Level::All) }
}

impl Rules {
    /// The shared folder alone.
    pub fn shared(level: Level) -> Rules { Rules { places: vec![Place { folder: None, level }], outside: false } }

    /// A Companion of before Build 87 gives the shared folder with everything and knows no rules. True: that isn't more than these do.
    pub fn hold_in_an_older_companion(&self) -> bool {
        // Of two that overlap the lower level counts, and where the shared folder will be then isn't known.
        self.places.iter().all(|p| p.level == Level::All) && self.places.iter().any(|p| p.folder.is_none())
    }

    /// These let nothing through that `other` doesn't. Not in a folder either that only a place lying in it, or around it, kept lower: when that
    /// one goes, more counts there.
    pub fn no_wider_than(&self, other: &Rules, shared: &Path) -> bool {
        (!self.outside || other.outside) && self.places.iter().all(|p| {
            other.places.iter().any(|o| o.folder == p.folder && o.level >= p.level) && self.at_home(&p.id(), shared) <= other.at_home(&p.id(), shared)
        })
    }

    /// Of a file that was saved. What can't be read opens nothing.
    pub fn read(v: &Value) -> Rules {
        let places = v["places"].as_array().cloned().unwrap_or_default().iter().filter_map(|p| {
            let folder = match &p["folder"] {
                Value::Null if p.get("folder").is_some() => None,
                Value::String(s) if Path::new(s).is_absolute() => Some(s.clone()),
                _ => return None,
            };
            Some(Place { folder, level: Level::parse(p["level"].as_str()?)? })
        }).take(MAX_PLACES).collect();
        Rules { places, outside: v["outside"] == json!(true) }
    }

    pub fn saved(&self) -> Value {
        json!({ "places": self.places.iter().map(|p| json!({ "folder": p.folder, "level": p.level.word() })).collect::<Vec<_>>(), "outside": self.outside })
    }

    /// One folder more. `folder` None: the shared one.
    pub fn add(&mut self, folder: Option<&Path>, level: Level, shared: &Path) -> Result<(), NoPlace> {
        let folder = match folder {
            None => None,
            Some(f) => Some(std::fs::canonicalize(f).ok().filter(|p| p.is_dir()).and_then(|p| p.to_str().map(str::to_string)).ok_or(NoPlace::NotThere)?),
        };
        let place = Place { folder, level };
        if self.places.iter().any(|p| overlap(p.path(shared), place.path(shared))) { return Err(NoPlace::Overlaps); }
        if self.places.len() >= MAX_PLACES { return Err(NoPlace::TooMany); }
        self.places.push(place);
        Ok(())
    }

    /// The window chose another level.
    pub fn set_level(&mut self, id: &str, level: Level) {
        if let Some(p) = self.places.iter_mut().find(|p| p.id() == id) { p.level = level; }
    }

    pub fn remove(&mut self, id: &str) { self.places.retain(|p| p.id() != id); }

    /// What counts in this place at home. Two can come to lie in each other when the shared folder changes: then the lower level counts for
    /// both, so neither opens what the other one keeps closed.
    pub fn at_home(&self, id: &str, shared: &Path) -> Level {
        let Some(place) = self.places.iter().find(|p| p.id() == id) else { return Level::Nothing };
        self.places.iter().filter(|p| overlap(p.path(shared), place.path(shared))).map(|p| p.level).min().unwrap_or(Level::Nothing)
    }

    /// The same on this way.
    pub fn level(&self, id: &str, shared: &Path, road: Road) -> Level {
        let home = self.at_home(id, shared);
        if road == Road::Away && !self.outside { home.min(Level::Add) } else { home }
    }

    /// The place that a request names. Without a name it is the first one, as for an app of before Build 87.
    pub fn open(&self, name: Option<&str>, shared: &Path, road: Road) -> Result<(Reach, PathBuf), Closed> {
        let place = match name {
            None => self.places.first(),
            Some(id) => self.places.iter().find(|p| p.id() == id),
        }.ok_or(Closed::NotYours)?;
        let (id, root) = (place.id(), place.open(shared).ok_or(Closed::NotThere)?);
        Ok((Reach { level: self.level(&id, shared, road), home: self.at_home(&id, shared), place: id, closed: None }, root))
    }

    /// The places with their names, for the app and the window: the name of the folder, and with its parent where two have the same.
    pub fn named(&self, shared: &Path) -> Vec<(String, String, Level)> {
        let names: Vec<String> = self.places.iter().map(|p| folder_name(p.path(shared))).collect();
        self.places.iter().zip(&names).map(|(p, name)| {
            let twice = names.iter().filter(|n| n.to_lowercase() == name.to_lowercase()).count() > 1;
            let parent = p.path(shared).parent().filter(|_| twice).map(folder_name);
            (p.id(), parent.map_or(name.clone(), |up| format!("{name} ({up})")), p.level)
        }).collect()
    }
}

/// For the window: every place with its folder, what was chosen, what counts, and whether it is there now.
pub fn for_window(rules: &Rules, shared: &Path) -> Value {
    let places = rules.places.iter().zip(rules.named(shared)).map(|(p, (id, name, level))| json!({
        "counts": rules.at_home(&id, shared).word(), "id": id, "name": name, "level": level.word(), "shared": p.folder.is_none(),
        "path": crate::config::strip_verbatim_prefix(p.path(shared)), "there": p.is_there(shared),
    })).collect::<Vec<_>>();
    json!({ "places": places, "outside": rules.outside })
}

/// "Photos", and "D:" for a whole drive.
pub fn folder_name(path: &Path) -> String {
    if let Some(name) = path.file_name().and_then(|n| n.to_str()).filter(|n| !n.is_empty()) { return name.to_string(); }
    let raw = path.to_string_lossy();
    let plain = raw.trim_start_matches(r"\\?\").trim_end_matches(['\\', '/']);
    if plain.is_empty() { "Shared".to_string() } else { plain.to_string() }
}

/// Why a request has no place.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Closed {
    /// None of this device's places: taken away, or never given.
    NotYours,
    /// On a drive that isn't connected, moved, deleted, or a link stands there now.
    NotThere,
}

/// The place of the request that is being served, and what may be done there on this way.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Reach {
    /// The name of the place. Empty for everybody who has no rules.
    pub place: String,
    pub level: Level,
    /// The level at home.
    pub home: Level,
    pub closed: Option<Closed>,
}

impl Default for Reach {
    /// The shared folder with everything: the shared password, the cable with the PIN, and no password at all.
    fn default() -> Self { Reach { place: String::new(), level: Level::All, home: Level::All, closed: None } }
}

impl Reach {
    pub fn closed(why: Closed) -> Reach { Reach { place: String::new(), level: Level::Nothing, home: Level::Nothing, closed: Some(why) } }

    /// What is there already stays as it is.
    pub fn only_adds(&self) -> bool { self.level < Level::All }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn folder(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("nx-rules-{tag}-{}", crate::crypto::generate_hex_id().unwrap()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::canonicalize(dir).unwrap()
    }
    const ROADS: [Road; 4] = [Road::Cable, Road::Network, Road::ThisPc, Road::Away];
    const LEVELS: [Level; 3] = [Level::Look, Level::Add, Level::All];

    #[test]
    fn b87_from_outside_never_more_than_at_home() {
        let shared = folder("roads");
        for level in LEVELS {
            for outside in [false, true] {
                let rules = Rules { places: vec![Place { folder: None, level }], outside };
                for road in ROADS {
                    let now = rules.level(SHARED, &shared, road);
                    assert!(now <= level, "{road:?}");
                    let expected = if road == Road::Away && !outside { level.min(Level::Add) } else { level };
                    assert_eq!(now, expected, "{road:?} {level:?} {outside}");
                }
            }
        }
        assert_eq!(Rules::default().level("no such place", &shared, Road::Cable), Level::Nothing);
        std::fs::remove_dir_all(shared).unwrap();
    }

    #[test]
    fn b87_a_place_that_is_gone_or_was_swapped_opens_nothing() {
        let dir = folder("gone");
        let (shared, other) = (dir.join("shared"), dir.join("Other"));
        for d in [&shared, &other, &dir.join("secret")] { std::fs::create_dir_all(d).unwrap(); }
        let mut rules = Rules::shared(Level::Look);
        rules.add(Some(&other), Level::All, &shared).unwrap();
        let id = rules.places[1].id();
        let (reach, root) = rules.open(Some(&id), &shared, Road::Cable).unwrap();
        assert_eq!((reach.level, root), (Level::All, other.clone()));
        // Without a name it is the first one. A name that isn't its own opens nothing, also not the first one.
        assert_eq!(rules.open(None, &shared, Road::Cable).unwrap().1, shared);
        assert_eq!(rules.open(Some("0123456789abcdef"), &shared, Road::Cable), Err(Closed::NotYours));
        std::fs::rename(&other, dir.join("Moved")).unwrap();
        assert_eq!(rules.open(Some(&id), &shared, Road::Cable), Err(Closed::NotThere));
        // A file with this name, and a link to somewhere else.
        std::fs::write(&other, b"x").unwrap();
        assert_eq!(rules.open(Some(&id), &shared, Road::Cable), Err(Closed::NotThere));
        #[cfg(unix)]
        {
            std::fs::remove_file(&other).unwrap();
            std::os::unix::fs::symlink(dir.join("secret"), &other).unwrap();
            assert_eq!(rules.open(Some(&id), &shared, Road::Cable), Err(Closed::NotThere));
        }
        // The shared folder goes: what is left is the first one now, and with none left nothing is open.
        rules.remove(SHARED);
        assert_eq!(rules.open(Some(SHARED), &shared, Road::Cable), Err(Closed::NotYours));
        rules.remove(&id);
        assert_eq!(rules.open(None, &shared, Road::Cable), Err(Closed::NotYours));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn b87_places_dont_lie_in_each_other() {
        let dir = folder("overlap");
        let (shared, inside, beside) = (dir.join("shared"), dir.join("shared/inside"), dir.join("shared 2"));
        for d in [&inside, &beside] { std::fs::create_dir_all(d).unwrap(); }
        let mut rules = Rules::shared(Level::All);
        assert_eq!(rules.add(Some(&inside), Level::Look, &shared), Err(NoPlace::Overlaps));
        assert_eq!(rules.add(Some(&dir), Level::Look, &shared), Err(NoPlace::Overlaps));
        assert_eq!(rules.add(Some(&shared), Level::Look, &shared), Err(NoPlace::Overlaps), "the same once more");
        assert_eq!(rules.add(None, Level::Look, &shared), Err(NoPlace::Overlaps));
        assert_eq!(rules.add(Some(&dir.join("not there")), Level::Look, &shared), Err(NoPlace::NotThere));
        // A name that begins with the same letters is another folder.
        rules.add(Some(&beside), Level::Look, &shared).unwrap();
        #[cfg(unix)]
        {
            // By a link it is still the same folder.
            std::os::unix::fs::symlink(&inside, dir.join("link")).unwrap();
            assert_eq!(rules.add(Some(&dir.join("link")), Level::All, &shared), Err(NoPlace::Overlaps));
        }
        // The shared folder is changed to one around the other place: the lower level counts for both.
        assert_eq!((rules.at_home(SHARED, &shared), rules.at_home(&rules.places[1].id(), &shared)), (Level::All, Level::Look));
        assert_eq!((rules.at_home(SHARED, &dir), rules.at_home(&rules.places[1].id(), &dir)), (Level::Look, Level::Look));
        let mut full = Rules { places: vec![], outside: false };
        for n in 0..MAX_PLACES {
            let one = beside.join(n.to_string());
            std::fs::create_dir(&one).unwrap();
            full.add(Some(&one), Level::Look, &shared).unwrap();
        }
        assert_eq!(full.add(Some(&inside), Level::Look, &shared), Err(NoPlace::TooMany));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn b87_two_folders_with_one_name_are_told_apart() {
        let shared = Path::new("/home/me/Photos");
        let rules = Rules { places: vec![Place { folder: None, level: Level::All }, Place { folder: Some("/work/photos".into()), level: Level::Look },
            Place { folder: Some("/work/Plans".into()), level: Level::Look }], outside: false };
        let names: Vec<String> = rules.named(shared).into_iter().map(|n| n.1).collect();
        assert_eq!(names, ["Photos (me)", "photos (work)", "Plans"]);
        assert_eq!(folder_name(Path::new("/")), "Shared");
        #[cfg(windows)]
        assert_eq!(folder_name(Path::new(r"\\?\D:\")), "D:");
        // Nothing of the path can be read from the name in a request.
        assert!(rules.places.iter().all(|p| !p.id().contains("work") && p.id().len() <= 16));
    }

    #[test]
    fn b87_what_cant_be_read_opens_nothing() {
        let whole = if cfg!(windows) { r"C:\Work" } else { "/Work" };
        let rules = Rules { places: vec![Place { folder: None, level: Level::Add }, Place { folder: Some(whole.into()), level: Level::All }], outside: true };
        assert_eq!(Rules::read(&rules.saved()), rules);
        for v in [json!(null), json!({}), json!("all"), json!({ "places": "all" }), json!({ "places": [{ "level": "all" }] }), json!({ "places": [{ "folder": null }] }),
                  json!({ "places": [{ "folder": null, "level": "more" }] }), json!({ "places": [{ "folder": 7, "level": "all" }] }),
                  json!({ "places": [{ "folder": "Work", "level": "all" }], "outside": "yes" })] {
            assert_eq!(Rules::read(&v), Rules { places: vec![], outside: false }, "{v}");
        }
        let shared = Path::new("/Shared");
        assert!(rules.no_wider_than(&rules, shared) && !rules.no_wider_than(&Rules::default(), shared) && Rules::shared(Level::Look).no_wider_than(&Rules::default(), shared));
    }
}
