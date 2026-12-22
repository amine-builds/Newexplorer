//! Build 76 (NX076-05): the transfer settings the Testing tab can change, and the rules that keep them
//! safe.
//!
//! Nothing here changes a copy unless **Advanced** is switched on in Settings → Testing and a profile
//! was applied for that exact scope: the paired iPhone, the route (cable or Wi-Fi), the direction, the
//! engine and the workload (one file or a batch). With Advanced off — the state on install and on
//! upgrade — every copy uses the Build 75 values (4 MiB pieces on 4 connections).
//!
//! The Companion owns only the engines it starts: "Send to iPhone" in pieces (`pc_upload_v2`). "Save to
//! PC" (`pc_save_stream`) reads one stream per file and has nothing to tune. The copies the iPhone
//! starts are tuned on the iPhone.
//!
//! A job takes a [`Snapshot`] when it starts. Apply and Restore change the next job, never a running one.
//!
//! Memory: every piece read for a transfer is counted in one [`ByteBudget`] for the whole process
//! before it is read. A default job (Build 75 values) is counted but never waits, so its behaviour is
//! unchanged. A tuned job waits for room, so tuning can't push the process past the budget, however
//! many jobs run at once.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::{Condvar, Mutex, OnceLock};
use std::time::Duration;

use serde_json::{json, Value};

pub const MIB: u64 = 1 << 20;

/// The engine that sends files from this PC to the iPhone in pieces (Build 75).
pub const ENGINE_PC_UPLOAD_V2: &str = "pc_upload_v2";
/// The Build 74 single-stream upload, for an iPhone without pieces. Nothing to tune.
pub const ENGINE_PC_UPLOAD_V1: &str = "pc_upload_v1";
/// "Save to PC": one sequential stream per file. Nothing to tune.
pub const ENGINE_PC_SAVE_STREAM: &str = "pc_save_stream";

/// Build 75's piece size and connection count for `pc_upload_v2`.
pub const DEFAULT_PIECE: u64 = 4 * MIB;
pub const DEFAULT_LANES: u32 = 4;

/// The memory all transfer pieces may hold at once, counting queued, in-flight and pending pieces of
/// every job. A Build 75 job holds at most 9 pieces of 4 MiB (4 queued, 4 sending, 1 being read).
pub const BUDGET_BYTES: u64 = 192 * MIB;

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Route {
    Usb,
    Wifi,
}

impl Route {
    pub fn word(self) -> &'static str {
        match self { Route::Usb => "usb", Route::Wifi => "wifi" }
    }
    pub fn parse(s: &str) -> Option<Route> {
        match s { "usb" => Some(Route::Usb), "wifi" => Some(Route::Wifi), _ => None }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum Workload {
    /// A job of one file.
    One,
    /// A job of two files or more.
    Batch,
}

impl Workload {
    pub fn word(self) -> &'static str {
        match self { Workload::One => "one", Workload::Batch => "batch" }
    }
    pub fn parse(s: &str) -> Option<Workload> {
        match s { "one" => Some(Workload::One), "batch" => Some(Workload::Batch), _ => None }
    }
    pub fn of(files: usize) -> Workload {
        if files > 1 { Workload::Batch } else { Workload::One }
    }
}

/// Which copies a profile is for.
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct Scope {
    /// The paired iPhone's id (from its `/caps`). Only letters, digits and `-`.
    pub peer: String,
    pub route: Route,
    /// `send` (from this PC) or `receive`.
    pub direction: &'static str,
    pub engine: &'static str,
    pub workload: Workload,
}

impl Scope {
    pub fn key(&self) -> String {
        format!("{}|{}|{}|{}|{}", self.peer, self.route.word(), self.direction, self.engine, self.workload.word())
    }

    pub fn parse(key: &str) -> Option<Scope> {
        let parts: Vec<&str> = key.split('|').collect();
        if parts.len() != 5 || !valid_peer(parts[0]) {
            return None;
        }
        let direction = match parts[2] { "send" => "send", "receive" => "receive", _ => return None };
        let engine = match parts[3] {
            ENGINE_PC_UPLOAD_V2 => ENGINE_PC_UPLOAD_V2,
            _ => return None,
        };
        Some(Scope {
            peer: parts[0].to_string(),
            route: Route::parse(parts[1])?,
            direction,
            engine,
            workload: Workload::parse(parts[4])?,
        })
    }
}

/// A peer id that may be stored and shown: an opaque id, never a path or a name.
pub fn valid_peer(s: &str) -> bool {
    !s.is_empty() && s.len() <= 64 && s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ChunkChoice {
    Default,
    /// A fixed piece size in bytes.
    Fixed(u64),
    /// Chosen between files from how the last files went (see [`Adaptive`]).
    Adaptive,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WorkerChoice {
    Default,
    Fixed(u32),
}

/// The settings for one scope. `Default`/`Default` is Build 75.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Profile {
    pub chunk: ChunkChoice,
    pub workers: WorkerChoice,
}

impl Profile {
    pub const DEFAULT: Profile = Profile { chunk: ChunkChoice::Default, workers: WorkerChoice::Default };

    pub fn is_default(&self) -> bool {
        *self == Profile::DEFAULT
    }

    pub fn to_json(self) -> Value {
        let chunk = match self.chunk {
            ChunkChoice::Default => json!("default"),
            ChunkChoice::Adaptive => json!("adaptive"),
            ChunkChoice::Fixed(n) => json!(n),
        };
        let workers = match self.workers {
            WorkerChoice::Default => json!("default"),
            WorkerChoice::Fixed(n) => json!(n),
        };
        json!({"chunk": chunk, "workers": workers})
    }

    /// Reads a profile; anything it doesn't know makes the whole profile unreadable (None).
    pub fn from_json(v: &Value) -> Option<Profile> {
        let chunk = match &v["chunk"] {
            Value::String(s) if s == "default" => ChunkChoice::Default,
            Value::String(s) if s == "adaptive" => ChunkChoice::Adaptive,
            Value::Number(n) => ChunkChoice::Fixed(n.as_u64()?),
            _ => return None,
        };
        let workers = match &v["workers"] {
            Value::String(s) if s == "default" => WorkerChoice::Default,
            Value::Number(n) => WorkerChoice::Fixed(u32::try_from(n.as_u64()?).ok()?),
            _ => return None,
        };
        Some(Profile { chunk, workers })
    }
}

/// What an engine can take with this peer, worked out from what the peer said about itself.
#[derive(Clone, Debug, PartialEq)]
pub struct Limits {
    pub engine: &'static str,
    pub default_chunk: u64,
    pub default_workers: u32,
    /// Piece sizes both sides take, smallest first. Empty: nothing to choose.
    pub chunks: Vec<u64>,
    /// Connection counts both sides take, smallest first. Empty: nothing to choose.
    pub workers: Vec<u32>,
    pub adaptive: bool,
    /// Choices not offered, each with the reason shown beside it.
    pub not_offered: Vec<(String, &'static str)>,
    /// Why this engine has no settings at all, when it has none.
    pub fixed_reason: Option<&'static str>,
}

impl Limits {
    pub fn tunable(&self) -> bool {
        self.fixed_reason.is_none()
    }

    /// The most memory one job of this engine can hold with these values: pieces queued for the
    /// connections, pieces on the connections and the one being read.
    pub fn peak(chunk: u64, workers: u32) -> u64 {
        chunk.saturating_mul(2 * workers as u64 + 1)
    }

    pub fn to_json(&self) -> Value {
        json!({
            "engine": self.engine,
            "default_chunk": self.default_chunk,
            "default_workers": self.default_workers,
            "chunks": self.chunks,
            "workers": self.workers,
            "adaptive": self.adaptive,
            "not_offered": self.not_offered.iter().map(|(what, why)| json!({"what": what, "why": why})).collect::<Vec<_>>(),
            "fixed_reason": self.fixed_reason,
            "budget": BUDGET_BYTES,
            "default_peak": Self::peak(self.default_chunk, self.default_workers),
        })
    }
}

/// Why 8 MiB pieces and 6 connections are not offered in Build 76.
pub const HEADROOM_REASON: &str = "Not offered yet: needs a receiver-limit and memory test on both devices first.";

/// What `engine` takes with an iPhone that advertised `features`.
pub fn limits_for(engine: &'static str, features: &dyn Fn(&str) -> bool) -> Limits {
    let fixed = |why: &'static str| Limits {
        engine,
        default_chunk: if engine == ENGINE_PC_UPLOAD_V2 { DEFAULT_PIECE } else { 0 },
        default_workers: 1,
        chunks: Vec::new(),
        workers: Vec::new(),
        adaptive: false,
        not_offered: Vec::new(),
        fixed_reason: Some(why),
    };
    match engine {
        ENGINE_PC_UPLOAD_V2 if features("upload-v2") => Limits {
            engine,
            default_chunk: DEFAULT_PIECE,
            default_workers: DEFAULT_LANES,
            // The iPhone writes each piece as it arrives, whatever its length (USBBridge resumableWrite),
            // so any of these is taken; none is above Build 75's.
            chunks: vec![MIB, 2 * MIB, 4 * MIB],
            workers: vec![2, 4],
            adaptive: true,
            not_offered: vec![("8 MiB pieces".into(), HEADROOM_REASON), ("6 connections".into(), HEADROOM_REASON)],
            fixed_reason: None,
        },
        ENGINE_PC_UPLOAD_V2 => fixed("This iPhone's NewExplorer doesn't take files in pieces, so it uses the single-stream copy."),
        ENGINE_PC_UPLOAD_V1 => fixed("Single-stream copy for an older iPhone app: nothing to tune."),
        ENGINE_PC_SAVE_STREAM => fixed("Save to PC reads one stream per file: nothing to tune here."),
        _ => fixed("This engine has no settings."),
    }
}

/// The values a job uses, fixed when it starts.
#[derive(Clone, Debug, PartialEq)]
pub struct Snapshot {
    pub engine: &'static str,
    /// The piece size of the first file (and every file unless adaptive).
    pub chunk: u64,
    pub workers: u32,
    pub chunk_req: ChunkChoice,
    pub workers_req: WorkerChoice,
    /// `default`, `manual`, `optimized` or `trial`.
    pub profile: &'static str,
    /// Piece sizes the job may move between, between files.
    pub adaptive: Option<Vec<u64>>,
    /// Pieces wait for room in the budget (true unless this is the Build 75 default).
    pub budgeted: bool,
    /// A setting was dropped because this peer can't take it.
    pub revalidated: bool,
}

impl Snapshot {
    /// Build 75 values for `limits`.
    pub fn defaults(limits: &Limits) -> Snapshot {
        Snapshot {
            engine: limits.engine,
            chunk: limits.default_chunk,
            workers: limits.default_workers,
            chunk_req: ChunkChoice::Default,
            workers_req: WorkerChoice::Default,
            profile: "default",
            adaptive: None,
            budgeted: false,
            revalidated: false,
        }
    }

    /// The values `profile` asks for, checked against `limits`. A value this peer can't take falls back
    /// to the default for that control, and the whole profile to the defaults when its peak memory is
    /// above the budget.
    pub fn resolve(limits: &Limits, profile: Profile, source: &'static str) -> Snapshot {
        let mut s = Snapshot::defaults(limits);
        if !limits.tunable() || profile.is_default() {
            s.revalidated = !limits.tunable() && !profile.is_default();
            return s;
        }
        s.chunk_req = profile.chunk;
        s.workers_req = profile.workers;
        match profile.workers {
            WorkerChoice::Default => {}
            WorkerChoice::Fixed(n) if limits.workers.contains(&n) => s.workers = n,
            WorkerChoice::Fixed(_) => s.revalidated = true,
        }
        match profile.chunk {
            ChunkChoice::Default => {}
            ChunkChoice::Fixed(n) if limits.chunks.contains(&n) => s.chunk = n,
            ChunkChoice::Fixed(_) => s.revalidated = true,
            ChunkChoice::Adaptive if limits.adaptive && !limits.chunks.is_empty() => {
                s.adaptive = Some(limits.chunks.clone());
            }
            ChunkChoice::Adaptive => s.revalidated = true,
        }
        let largest = s.adaptive.as_ref().and_then(|v| v.last().copied()).unwrap_or(s.chunk);
        if Limits::peak(largest, s.workers) > BUDGET_BYTES {
            let mut d = Snapshot::defaults(limits);
            d.revalidated = true;
            return d;
        }
        if s.chunk == limits.default_chunk && s.workers == limits.default_workers && s.adaptive.is_none() {
            // Same values as Build 75: run exactly as Build 75 does.
            s.profile = "default";
            s.budgeted = false;
            return s;
        }
        s.profile = source;
        s.budgeted = true;
        s
    }

    pub fn tuned(&self) -> bool {
        self.profile != "default"
    }

    /// The setting in use, as a profile: Build 75's when it runs as Build 75, else its effective values.
    pub fn as_profile(&self) -> Profile {
        if !self.tuned() {
            return Profile::DEFAULT;
        }
        Profile {
            chunk: if self.adaptive.is_some() { ChunkChoice::Adaptive } else { ChunkChoice::Fixed(self.chunk) },
            workers: WorkerChoice::Fixed(self.workers),
        }
    }
}

// MARK: - Adaptive piece size between files

/// Chooses the piece size of the next file of a batch from how the last ones went. It never changes a
/// file that is being sent: the size is fixed when a file starts, so its pieces, length, version,
/// receipt and resend offsets stay as they were.
///
/// Rules: slow to go up (three good files in a row), quick to come down (one stall, retry, wait for
/// memory, or a file 25% slower than the recent average), with a pause of a few files after each change.
#[derive(Clone, Debug)]
pub struct Adaptive {
    sizes: Vec<u64>,
    at: usize,
    recent: Option<f64>,
    good: u32,
    cooldown: u32,
    /// How many times the size changed (shown, and needed before Adaptive can be recommended).
    pub changes: u32,
}

pub const ADAPT_UP_AFTER: u32 = 3;
pub const ADAPT_COOLDOWN: u32 = 2;
pub const ADAPT_SLOWER: f64 = 0.75;

impl Adaptive {
    /// Build 76 (B76-08): where an adaptive job starts. The middle size, never the largest when there
    /// are two or more, so a healthy batch can step up as well as down (1, 2, 4 MiB starts at 2 MiB).
    pub fn start_for(sizes: &[u64]) -> u64 {
        let mut s = sizes.to_vec();
        s.sort_unstable();
        s.dedup();
        match s.len() {
            0 => 0,
            n => s[(n - 1) / 2],
        }
    }

    /// Starts at `start` (or the closest size below it).
    pub fn new(mut sizes: Vec<u64>, start: u64) -> Adaptive {
        sizes.sort_unstable();
        sizes.dedup();
        if sizes.is_empty() {
            sizes.push(start.max(1));
        }
        let at = sizes.iter().rposition(|&s| s <= start).unwrap_or(0);
        Adaptive { sizes, at, recent: None, good: 0, cooldown: 0, changes: 0 }
    }

    pub fn current(&self) -> u64 {
        self.sizes[self.at]
    }

    /// A file of `len` bytes counts only when it spans at least two pieces at the size it was sent with;
    /// shorter files say nothing about the piece size.
    pub fn eligible(&self, len: u64) -> bool {
        len >= 2 * self.current()
    }

    /// After a file: its bytes and seconds, whether it stalled or had pieces sent again, and whether a
    /// piece had to wait for memory. Returns the new size when it changed.
    pub fn observe(&mut self, bytes: u64, seconds: f64, trouble: bool, pressure: bool) -> Option<u64> {
        if trouble || pressure {
            self.recent = None;
            self.good = 0;
            self.cooldown = ADAPT_COOLDOWN;
            return self.step(-1);
        }
        if !self.eligible(bytes) || seconds <= 0.0 {
            return None;
        }
        let rate = bytes as f64 / seconds;
        let Some(recent) = self.recent else {
            self.recent = Some(rate);
            return None;
        };
        self.recent = Some(recent * 0.7 + rate * 0.3);
        if self.cooldown > 0 {
            self.cooldown -= 1;
            return None;
        }
        if rate < recent * ADAPT_SLOWER {
            self.good = 0;
            self.cooldown = ADAPT_COOLDOWN;
            self.recent = None;
            return self.step(-1);
        }
        self.good += 1;
        if self.good >= ADAPT_UP_AFTER {
            self.good = 0;
            self.cooldown = ADAPT_COOLDOWN;
            self.recent = None;
            return self.step(1);
        }
        None
    }

    fn step(&mut self, by: i32) -> Option<u64> {
        let to = (self.at as i32 + by).clamp(0, self.sizes.len() as i32 - 1) as usize;
        if to == self.at {
            return None;
        }
        self.at = to;
        self.changes += 1;
        Some(self.current())
    }
}

// MARK: - One memory budget for every transfer

/// Counts the bytes every transfer holds in memory. See the module comment.
pub struct ByteBudget {
    cap: u64,
    state: Mutex<BudgetState>,
    room: Condvar,
}

#[derive(Default)]
struct BudgetState {
    used: u64,
    high: u64,
    waits: u64,
}

/// Bytes held until dropped.
pub struct Charge<'a> {
    budget: &'a ByteBudget,
    bytes: u64,
    aside: bool,
}

impl Charge<'_> {
    /// Build 79 (NX079-06): lends these bytes to other copies while the one that holds them is paused, so a
    /// paused copy never keeps another waiting for memory. Taking them back never waits.
    pub fn set_aside(&mut self, aside: bool) {
        if aside == self.aside {
            return;
        }
        self.aside = aside;
        let mut s = self.budget.state.lock().unwrap_or_else(|p| p.into_inner());
        if aside {
            s.used = s.used.saturating_sub(self.bytes);
        } else {
            s.used += self.bytes;
            s.high = s.high.max(s.used);
        }
        drop(s);
        self.budget.room.notify_all();
    }
}

impl Drop for Charge<'_> {
    fn drop(&mut self) {
        if !self.aside {
            let mut s = self.budget.state.lock().unwrap_or_else(|p| p.into_inner());
            s.used = s.used.saturating_sub(self.bytes);
        }
        self.budget.room.notify_all();
    }
}

impl ByteBudget {
    pub const fn new(cap: u64) -> ByteBudget {
        ByteBudget {
            cap,
            state: Mutex::new(BudgetState { used: 0, high: 0, waits: 0 }),
            room: Condvar::new(),
        }
    }

    /// Counts `bytes` without waiting (a Build 75 default job, whose behaviour stays the same).
    pub fn charge(&self, bytes: u64) -> Charge<'_> {
        let mut s = self.state.lock().unwrap_or_else(|p| p.into_inner());
        s.used += bytes;
        s.high = s.high.max(s.used);
        Charge { budget: self, bytes, aside: false }
    }

    /// Waits until `bytes` fit, then counts them. A request bigger than the whole budget waits until
    /// nothing else is held, so it always gets its turn. Returns None when `stop` says so while waiting.
    /// The bool says whether it had to wait (memory pressure, for the adaptive size and the record).
    pub fn acquire(&self, bytes: u64, stop: &dyn Fn() -> bool) -> Option<(Charge<'_>, bool)> {
        let mut s = self.state.lock().unwrap_or_else(|p| p.into_inner());
        let mut waited = false;
        while s.used > 0 && s.used + bytes > self.cap {
            if stop() {
                return None;
            }
            if !waited {
                waited = true;
                s.waits += 1;
            }
            s = self.room.wait_timeout(s, Duration::from_millis(100)).unwrap_or_else(|p| p.into_inner()).0;
        }
        if stop() {
            return None;
        }
        s.used += bytes;
        s.high = s.high.max(s.used);
        Some((Charge { budget: self, bytes, aside: false }, waited))
    }

    /// Bytes held now, the most held at once and how many times a tuned piece waited.
    pub fn stats(&self) -> (u64, u64, u64) {
        let s = self.state.lock().unwrap_or_else(|p| p.into_inner());
        (s.used, s.high, s.waits)
    }
}

/// The memory budget shared by every job in this process.
pub static BUDGET: ByteBudget = ByteBudget::new(BUDGET_BYTES);

/// The budget for this process.
pub fn budget() -> &'static ByteBudget {
    &BUDGET
}

// MARK: - Saved profiles

/// This Companion's version. A profile saved by another version is not used (B76-07).
pub const APP_VERSION: &str = env!("CARGO_PKG_VERSION");

/// One saved profile, with the iPhone build and Companion version it was saved with (B76-07). It is
/// used only while both are the same; after either side is updated the copy runs with the Build 75
/// values until the setting is tested and applied again.
#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    pub profile: Profile,
    pub source: &'static str,
    pub peer_build: Option<u64>,
    pub app_version: String,
}

impl Entry {
    pub fn current_for(&self, peer_build: Option<u64>) -> bool {
        peer_build.is_some() && self.peer_build == peer_build && self.app_version == APP_VERSION
    }
}

/// The saved settings: Advanced on or off and one profile per scope.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Saved {
    pub advanced: bool,
    pub profiles: BTreeMap<String, Entry>,
}

impl Saved {
    pub fn to_json(&self) -> Value {
        let profiles: serde_json::Map<String, Value> = self
            .profiles
            .iter()
            .map(|(k, e)| {
                let mut v = e.profile.to_json();
                v["source"] = json!(e.source);
                v["peer_build"] = json!(e.peer_build);
                v["app_version"] = json!(e.app_version);
                (k.clone(), v)
            })
            .collect();
        json!({"v": 2, "advanced": self.advanced, "profiles": profiles})
    }

    /// Reads the file; a profile that can't be read or whose scope isn't valid is left out.
    pub fn from_json(v: &Value) -> Saved {
        let mut out = Saved { advanced: v["advanced"].as_bool() == Some(true), profiles: BTreeMap::new() };
        if let Some(map) = v["profiles"].as_object() {
            for (k, p) in map {
                let source = match p["source"].as_str() { Some("optimized") => "optimized", _ => "manual" };
                if let (Some(_), Some(profile)) = (Scope::parse(k), Profile::from_json(p)) {
                    if !profile.is_default() {
                        // A Build 76 file before B76-07 has no versions: kept, but never used as is.
                        let entry = Entry {
                            profile,
                            source,
                            peer_build: p["peer_build"].as_u64(),
                            app_version: p["app_version"].as_str().filter(|v| v.len() <= 32 && v.chars().all(|c| c.is_ascii_digit() || c == '.')).unwrap_or("").to_string(),
                        };
                        out.profiles.insert(k.clone(), entry);
                    }
                }
            }
        }
        out
    }
}

/// The settings file beside the Companion's settings, read once and written whole on every change.
pub struct Store {
    path: Option<PathBuf>,
    saved: Mutex<Saved>,
}

pub const FILE_NAME: &str = "transfer-tuning.json";

impl Store {
    pub fn in_memory() -> Store {
        Store { path: None, saved: Mutex::new(Saved::default()) }
    }

    pub fn open(dir: &Path) -> Store {
        let path = dir.join(FILE_NAME);
        let saved = std::fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .map(|v| Saved::from_json(&v))
            .unwrap_or_default();
        Store { path: Some(path), saved: Mutex::new(saved) }
    }

    pub fn saved(&self) -> Saved {
        self.saved.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }

    /// The values a job in `scope` starts with, for an iPhone running `peer_build`.
    pub fn snapshot(&self, scope: &Scope, limits: &Limits, peer_build: Option<u64>) -> Snapshot {
        Self::snapshot_of(&self.saved(), scope, limits, peer_build)
    }

    fn snapshot_of(saved: &Saved, scope: &Scope, limits: &Limits, peer_build: Option<u64>) -> Snapshot {
        if !saved.advanced {
            return Snapshot::defaults(limits);
        }
        match saved.profiles.get(&scope.key()) {
            // B76-07: saved for another iPhone build or Companion version: Build 75 until tested again.
            Some(e) if !e.current_for(peer_build) => {
                let mut d = Snapshot::defaults(limits);
                d.revalidated = true;
                d
            }
            Some(e) => Snapshot::resolve(limits, e.profile, e.source),
            None => Snapshot::defaults(limits),
        }
    }

    /// Changes the saved settings with `change` and writes them; nothing changes when `change` refuses
    /// or writing fails.
    fn update(&self, change: impl FnOnce(&mut Saved) -> Result<(), String>) -> Result<Saved, String> {
        let mut saved = self.saved.lock().unwrap_or_else(|p| p.into_inner());
        let mut next = saved.clone();
        change(&mut next)?;
        if let Some(path) = &self.path {
            let body = serde_json::to_vec_pretty(&next.to_json()).map_err(|e| e.to_string())?;
            write_atomically(path, &body).map_err(|_| "The settings couldn't be saved.".to_string())?;
        }
        *saved = next.clone();
        Ok(next)
    }

    /// Turning Advanced off keeps the saved profiles (copies use Build 75 while it is off); only
    /// Restore Build 75 defaults removes them.
    pub fn set_advanced(&self, on: bool) -> Result<Saved, String> {
        self.update(|s| {
            s.advanced = on;
            Ok(())
        })
    }

    fn checked_entry(scope: &Scope, limits: &Limits, peer_build: Option<u64>, profile: Profile, source: &'static str) -> Result<Entry, String> {
        if !valid_peer(&scope.peer) {
            return Err("This iPhone has no id to keep settings for.".into());
        }
        check_profile(limits, profile, scope.workload)?;
        if !profile.is_default() && peer_build.is_none() {
            return Err("Update NewExplorer on the iPhone to keep settings for it.".into());
        }
        Ok(Entry { profile, source, peer_build, app_version: APP_VERSION.to_string() })
    }

    /// Saves `profile` for `scope` after checking it against `limits`. A default profile removes it.
    pub fn apply(&self, scope: &Scope, limits: &Limits, peer_build: Option<u64>, profile: Profile, source: &'static str) -> Result<Saved, String> {
        let entry = Self::checked_entry(scope, limits, peer_build, profile, source)?;
        let key = scope.key();
        self.update(|s| {
            if profile.is_default() {
                s.profiles.remove(&key);
            } else {
                s.profiles.insert(key, entry);
            }
            Ok(())
        })
    }

    /// B76-06: applies a recommendation in one write, or not at all. Checked under the same lock as the
    /// write: the setting in use for `scope` must still be `baseline` (with Advanced as it is now).
    /// Then the profile is saved and Advanced turned on together.
    pub fn apply_and_enable(&self, scope: &Scope, limits: &Limits, peer_build: Option<u64>, baseline: Profile, profile: Profile, source: &'static str) -> Result<Saved, String> {
        let entry = Self::checked_entry(scope, limits, peer_build, profile, source)?;
        let key = scope.key();
        self.update(|s| {
            if Self::snapshot_of(s, scope, limits, peer_build).as_profile() != baseline {
                return Err("The settings changed since the test. Run Auto optimize again.".into());
            }
            if profile.is_default() {
                s.profiles.remove(&key);
            } else {
                s.profiles.insert(key, entry);
            }
            s.advanced = true;
            Ok(())
        })
    }

    /// Restore Build 75 defaults: Advanced off and every profile removed. Works with no iPhone connected.
    pub fn restore_defaults(&self) -> Result<Saved, String> {
        self.update(|s| {
            *s = Saved::default();
            Ok(())
        })
    }
}

/// A profile `limits` can't take for `workload` is refused with the reason.
pub fn check_profile(limits: &Limits, profile: Profile, workload: Workload) -> Result<(), String> {
    if profile.is_default() {
        return Ok(());
    }
    // B76-08: Adaptive changes size only between files, so one file can't use it.
    if profile.chunk == ChunkChoice::Adaptive && workload == Workload::One {
        return Err("Adaptive changes the piece size between files, so it isn't a choice for one file.".into());
    }
    if let Some(why) = limits.fixed_reason {
        return Err(why.to_string());
    }
    if let WorkerChoice::Fixed(n) = profile.workers {
        if !limits.workers.contains(&n) {
            return Err(format!("{n} connections isn't a choice for this iPhone."));
        }
    }
    match profile.chunk {
        ChunkChoice::Fixed(n) if !limits.chunks.contains(&n) => {
            return Err("That piece size isn't a choice for this iPhone.".into());
        }
        ChunkChoice::Adaptive if !limits.adaptive => return Err("Adaptive isn't available for this engine.".into()),
        _ => {}
    }
    let s = Snapshot::resolve(limits, profile, "manual");
    if s.revalidated {
        return Err("These settings need more memory than transfers may use.".into());
    }
    Ok(())
}

fn write_atomically(path: &Path, body: &[u8]) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension("json.tmp");
    {
        use std::io::Write;
        let mut f = std::fs::File::create(&tmp)?;
        f.write_all(body)?;
        f.sync_all()?;
    }
    std::fs::rename(&tmp, path)
}

/// The store for this process, set once at start (an in-memory one when it wasn't).
static STORE: OnceLock<Store> = OnceLock::new();

pub fn init(dir: &Path) {
    let _ = STORE.set(Store::open(dir));
}

pub fn store() -> &'static Store {
    STORE.get_or_init(Store::in_memory)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;

    fn v2() -> Limits {
        limits_for(ENGINE_PC_UPLOAD_V2, &|f| f == "upload-v2")
    }

    fn scope() -> Scope {
        Scope { peer: "PHONE-1".into(), route: Route::Usb, direction: "send", engine: ENGINE_PC_UPLOAD_V2, workload: Workload::Batch }
    }

    #[test]
    fn advanced_off_is_build_75_whatever_is_saved() {
        let store = Store::in_memory();
        let p = Profile { chunk: ChunkChoice::Fixed(MIB), workers: WorkerChoice::Fixed(2) };
        store.apply(&scope(), &v2(), Some(76), p, "manual").unwrap();
        let s = store.snapshot(&scope(), &v2(), Some(76));
        assert_eq!((s.chunk, s.workers, s.profile, s.budgeted), (4 * MIB, 4, "default", false));
        store.set_advanced(true).unwrap();
        let s = store.snapshot(&scope(), &v2(), Some(76));
        assert_eq!((s.chunk, s.workers, s.profile, s.budgeted), (MIB, 2, "manual", true));
        // Another route, workload or iPhone keeps the defaults.
        let mut other = scope();
        other.route = Route::Wifi;
        assert_eq!(store.snapshot(&other, &v2(), Some(76)).profile, "default");
        other = scope();
        other.workload = Workload::One;
        assert_eq!(store.snapshot(&other, &v2(), Some(76)).profile, "default");
        other = scope();
        other.peer = "PHONE-2".into();
        assert_eq!(store.snapshot(&other, &v2(), Some(76)).profile, "default");
        // Turning Advanced off restores the defaults without losing the profile.
        store.set_advanced(false).unwrap();
        assert_eq!(store.snapshot(&scope(), &v2(), Some(76)).profile, "default");
    }

    #[test]
    fn only_supported_values_are_accepted_and_offered() {
        let l = v2();
        assert_eq!(l.chunks, vec![MIB, 2 * MIB, 4 * MIB]);
        assert_eq!(l.workers, vec![2, 4]);
        assert!(l.not_offered.iter().any(|(w, _)| w.contains("8 MiB")));
        let bad = Profile { chunk: ChunkChoice::Fixed(8 * MIB), workers: WorkerChoice::Default };
        assert!(check_profile(&l, bad, Workload::Batch).is_err());
        let bad = Profile { chunk: ChunkChoice::Default, workers: WorkerChoice::Fixed(6) };
        assert!(check_profile(&l, bad, Workload::Batch).is_err());
        let bad = Profile { chunk: ChunkChoice::Fixed(3 * MIB), workers: WorkerChoice::Default };
        assert!(Store::in_memory().apply(&scope(), &l, Some(76), bad, "manual").is_err());
        // An older iPhone without pieces has nothing to tune.
        let old = limits_for(ENGINE_PC_UPLOAD_V2, &|_| false);
        assert!(!old.tunable() && old.chunks.is_empty() && old.workers.is_empty());
        assert!(check_profile(&old, Profile { chunk: ChunkChoice::Fixed(MIB), workers: WorkerChoice::Default }, Workload::Batch).is_err());
        assert!(!limits_for(ENGINE_PC_SAVE_STREAM, &|_| true).tunable());
    }

    #[test]
    fn a_saved_profile_is_checked_again_against_the_peer_it_meets() {
        // Saved while the iPhone took pieces; it was then replaced by an older app.
        let p = Profile { chunk: ChunkChoice::Fixed(MIB), workers: WorkerChoice::Fixed(2) };
        let old = limits_for(ENGINE_PC_UPLOAD_V2, &|_| false);
        let s = Snapshot::resolve(&old, p, "manual");
        assert_eq!((s.profile, s.revalidated, s.budgeted), ("default", true, false));
        // A value that was valid before but isn't now falls back for that control only.
        let mut l = v2();
        l.chunks = vec![2 * MIB, 4 * MIB];
        let s = Snapshot::resolve(&l, p, "manual");
        assert_eq!((s.chunk, s.workers, s.revalidated), (4 * MIB, 2, true));
    }

    #[test]
    fn the_build_75_values_chosen_by_hand_run_as_build_75() {
        let p = Profile { chunk: ChunkChoice::Fixed(4 * MIB), workers: WorkerChoice::Fixed(4) };
        let s = Snapshot::resolve(&v2(), p, "manual");
        assert_eq!((s.profile, s.budgeted), ("default", false));
    }

    #[test]
    fn saved_settings_survive_a_restart_and_restore_works_offline() {
        let dir = std::env::temp_dir().join(format!("nx-tuning-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        let store = Store::open(&dir);
        store.set_advanced(true).unwrap();
        let p = Profile { chunk: ChunkChoice::Adaptive, workers: WorkerChoice::Fixed(2) };
        store.apply(&scope(), &v2(), Some(76), p, "optimized").unwrap();
        let again = Store::open(&dir);
        assert_eq!(again.saved(), store.saved());
        let s = again.snapshot(&scope(), &v2(), Some(76));
        assert_eq!((s.profile, s.workers, s.adaptive.clone()), ("optimized", 2, Some(vec![MIB, 2 * MIB, 4 * MIB])));
        again.restore_defaults().unwrap();
        let fresh = Store::open(&dir);
        assert_eq!(fresh.saved(), Saved::default());
        // A damaged or foreign file is read as nothing saved.
        std::fs::write(dir.join(FILE_NAME), br#"{"advanced":true,"profiles":{"../x|usb|send|pc_upload_v2|one":{"chunk":1048576,"workers":2},"P|usb|send|pc_upload_v2|one":{"chunk":"huge","workers":2}}}"#).unwrap();
        let read = Store::open(&dir).saved();
        assert!(read.advanced && read.profiles.is_empty(), "{read:?}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn adaptive_goes_up_slowly_and_down_quickly_between_files_only() {
        let mut a = Adaptive::new(vec![MIB, 2 * MIB, 4 * MIB], MIB);
        assert_eq!(a.current(), MIB);
        let file = 64 * MIB;
        // A file shorter than two pieces says nothing.
        assert_eq!(a.observe(MIB, 0.01, false, false), None);
        // First eligible file sets the reference; then three good files go up one step.
        assert_eq!(a.observe(file, 1.0, false, false), None);
        assert_eq!(a.observe(file, 1.0, false, false), None);
        assert_eq!(a.observe(file, 1.0, false, false), None);
        assert_eq!(a.observe(file, 1.0, false, false), Some(2 * MIB));
        // A stall comes down at once, whatever the cooldown.
        assert_eq!(a.observe(file, 1.0, true, false), Some(MIB));
        // At the smallest size, more trouble changes nothing.
        assert_eq!(a.observe(file, 1.0, false, true), None);
        assert_eq!(a.changes, 2);
        // A much slower file comes down.
        let mut b = Adaptive::new(vec![MIB, 2 * MIB, 4 * MIB], 4 * MIB);
        assert_eq!(b.current(), 4 * MIB);
        assert_eq!(b.observe(file, 1.0, false, false), None);
        assert_eq!(b.observe(file, 2.0, false, false), Some(2 * MIB));
        // Bounded: never above the largest offered size.
        let mut c = Adaptive::new(vec![MIB, 2 * MIB], 8 * MIB);
        assert_eq!(c.current(), 2 * MIB);
        for _ in 0..10 {
            assert_ne!(c.observe(file, 1.0, false, false), Some(4 * MIB));
        }
    }

    #[test]
    fn a_default_job_never_waits_and_a_tuned_one_waits_for_room() {
        let b = ByteBudget::new(10 * MIB);
        let big = b.charge(9 * MIB);
        let over = b.charge(4 * MIB);
        assert_eq!(b.stats().0, 13 * MIB, "a default job is counted even past the budget");
        let stop = AtomicBool::new(false);
        let stopper = || stop.load(Ordering::Relaxed);
        // A tuned piece waits while the budget is full and goes once room is made.
        std::thread::scope(|s| {
            let h = s.spawn(|| b.acquire(2 * MIB, &stopper).map(|(_, waited)| waited));
            std::thread::sleep(Duration::from_millis(150));
            assert!(!h.is_finished());
            drop(over);
            drop(big);
            assert_eq!(h.join().unwrap(), Some(true));
        });
        assert_eq!(b.stats().0, 0);
        assert!(b.stats().1 >= 13 * MIB && b.stats().2 == 1);
        // A wait ends at once on cancel, holding nothing.
        let held = b.charge(10 * MIB);
        std::thread::scope(|s| {
            let h = s.spawn(|| b.acquire(MIB, &stopper).is_none());
            std::thread::sleep(Duration::from_millis(120));
            stop.store(true, Ordering::Relaxed);
            assert!(h.join().unwrap());
        });
        drop(held);
        assert_eq!(b.stats().0, 0);
        // A request bigger than the budget still gets its turn when nothing else is held.
        stop.store(false, Ordering::Relaxed);
        assert!(b.acquire(20 * MIB, &stopper).is_some());
    }

    #[test]
    fn many_tuned_jobs_together_stay_inside_the_budget() {
        let b = Arc::new(ByteBudget::new(8 * MIB));
        let peak = Arc::new(Mutex::new(0u64));
        std::thread::scope(|s| {
            for _ in 0..6 {
                let (b, peak) = (b.clone(), peak.clone());
                s.spawn(move || {
                    for _ in 0..20 {
                        let (c, _) = b.acquire(2 * MIB, &|| false).unwrap();
                        let used = b.stats().0;
                        let mut p = peak.lock().unwrap();
                        *p = (*p).max(used);
                        drop(p);
                        std::thread::sleep(Duration::from_millis(1));
                        drop(c);
                    }
                });
            }
        });
        assert!(*peak.lock().unwrap() <= 8 * MIB);
        assert_eq!(b.stats().0, 0);
    }

    #[test]
    fn profiles_above_the_budget_fall_back() {
        let mut l = v2();
        l.chunks.push(64 * MIB);
        l.workers.push(16);
        let p = Profile { chunk: ChunkChoice::Fixed(64 * MIB), workers: WorkerChoice::Fixed(16) };
        assert!(check_profile(&l, p, Workload::Batch).is_err());
        let s = Snapshot::resolve(&l, p, "manual");
        assert_eq!((s.chunk, s.workers, s.revalidated), (4 * MIB, 4, true));
    }

    #[test]
    fn b76_07_a_profile_is_used_only_with_the_builds_it_was_saved_with() {
        let store = Store::in_memory();
        let p = Profile { chunk: ChunkChoice::Fixed(MIB), workers: WorkerChoice::Fixed(2) };
        store.apply(&scope(), &v2(), Some(76), p, "manual").unwrap();
        store.set_advanced(true).unwrap();
        assert_eq!(store.snapshot(&scope(), &v2(), Some(76)).profile, "manual");
        // The iPhone was updated: Build 75 values, marked as checked again, the profile kept.
        let s = store.snapshot(&scope(), &v2(), Some(77));
        assert_eq!((s.chunk, s.workers, s.profile, s.revalidated), (4 * MIB, 4, "default", true));
        assert!(store.snapshot(&scope(), &v2(), None).revalidated);
        assert_eq!(store.saved().profiles.len(), 1);
        // A profile saved by another Companion version is not used either.
        let mut saved = store.saved();
        saved.profiles.values_mut().for_each(|e| e.app_version = "2.0.75".into());
        let read = Saved::from_json(&saved.to_json());
        assert_eq!(Store::snapshot_of(&read, &scope(), &v2(), Some(76)).profile, "default");
        // A Build 76 file written before versions were kept reads, but is not used.
        let old = json!({"advanced": true, "profiles": {scope().key(): {"chunk": MIB, "workers": 2, "source": "manual"}}});
        let read = Saved::from_json(&old);
        assert_eq!(read.profiles.len(), 1);
        assert!(Store::snapshot_of(&read, &scope(), &v2(), Some(76)).revalidated);
        // A tuned profile can't be saved for an iPhone that didn't say its build.
        assert!(store.apply(&scope(), &v2(), None, p, "manual").is_err());
    }

    #[test]
    fn b76_06_apply_and_enable_is_one_checked_write() {
        let store = Store::in_memory();
        let old = Profile { chunk: ChunkChoice::Fixed(2 * MIB), workers: WorkerChoice::Fixed(2) };
        let rec = Profile { chunk: ChunkChoice::Fixed(MIB), workers: WorkerChoice::Fixed(4) };
        // A manual profile saved, then Advanced turned off: the test ran against Build 75.
        store.set_advanced(true).unwrap();
        store.apply(&scope(), &v2(), Some(76), old, "manual").unwrap();
        store.set_advanced(false).unwrap();
        store.apply_and_enable(&scope(), &v2(), Some(76), Profile::DEFAULT, rec, "optimized").unwrap();
        let saved = store.saved();
        assert!(saved.advanced);
        assert_eq!(store.snapshot(&scope(), &v2(), Some(76)).as_profile(), rec);
        // A stale baseline changes nothing at all, Advanced included.
        let store = Store::in_memory();
        store.set_advanced(true).unwrap();
        store.apply(&scope(), &v2(), Some(76), old, "manual").unwrap();
        store.set_advanced(false).unwrap();
        let before = store.saved();
        assert!(store.apply_and_enable(&scope(), &v2(), Some(76), old, rec, "optimized").is_err());
        assert_eq!(store.saved(), before);
        assert!(!store.saved().advanced);
        // An invalid profile changes nothing either.
        let bad = Profile { chunk: ChunkChoice::Fixed(8 * MIB), workers: WorkerChoice::Default };
        assert!(store.apply_and_enable(&scope(), &v2(), Some(76), Profile::DEFAULT, bad, "optimized").is_err());
        assert_eq!(store.saved(), before);
    }

    #[test]
    fn b76_08_adaptive_starts_below_the_top_and_is_refused_for_one_file() {
        assert_eq!(Adaptive::start_for(&[MIB, 2 * MIB, 4 * MIB]), 2 * MIB);
        assert_eq!(Adaptive::start_for(&[4 * MIB, MIB]), MIB);
        let sizes = v2().chunks;
        let mut a = Adaptive::new(sizes.clone(), Adaptive::start_for(&sizes));
        assert!(a.current() < *sizes.last().unwrap());
        // Six healthy, eligible files: it steps up once and never changes during a file.
        let file = 64 * MIB;
        let mut seen = Vec::new();
        for _ in 0..6 {
            seen.push(a.current());
            a.observe(file, 1.0, false, false);
        }
        assert_eq!(a.changes, 1, "{seen:?}");
        assert_eq!(a.current(), 4 * MIB);
        let adaptive = Profile { chunk: ChunkChoice::Adaptive, workers: WorkerChoice::Fixed(2) };
        assert!(check_profile(&v2(), adaptive, Workload::One).is_err());
        assert!(check_profile(&v2(), adaptive, Workload::Batch).is_ok());
        let mut one = scope();
        one.workload = Workload::One;
        assert!(Store::in_memory().apply(&one, &v2(), Some(76), adaptive, "manual").is_err());
    }
}
