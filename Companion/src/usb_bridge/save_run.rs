//! Build 79 (NX079-02, 04, 06): copies the items of one Save to PC. Who may stop, pause or finish it is
//! decided in save_job.rs; this file moves the bytes and proves them.
//!
//! - One item is written to a hidden file in the shared folder while its SHA-256 is computed. It gets its name
//!   only after the iPhone confirmed it: a photo by the digest its version carries, a file by its version, and
//!   by its whole SHA-256 when the bytes came in more than one answer.
//! - A copy that broke goes on from the byte where it stopped. Only breaks in a row without real progress
//!   count; then it stands still and keeps what it has.
//! - Over Wi-Fi it goes back to the cable once the cable is steady: asked first on the side, while Wi-Fi goes
//!   on, then moved within two seconds or not at all.
//! - While it stands still nothing is open on the iPhone. A finished copy that couldn't be checked is kept
//!   until it can be; only Cancel, lost access or a real difference removes it.

use std::sync::mpsc::{Receiver, RecvTimeoutError};

use super::*;
use crate::file_id::{file_identity, is_at, FileIdentity, Finished};
use crate::save_job::{why, CablePlan, SaveJob, Step, Tries, Woken, SAVE_CONTROL};

/// How long the copy waits for bytes before it looks at Cancel, Pause and the cable again.
#[cfg(not(test))]
const LOOK: Duration = Duration::from_millis(250);
#[cfg(test)]
const LOOK: Duration = Duration::from_millis(50);

/// What a save needs to know about the window and the iPhone it started with. Tests give their own.
pub(super) trait SaveWorld: Sync {
    /// The save may not go on: the pairing was revoked or disconnected, or the Companion is closing.
    fn ended(&self) -> bool;
    /// The window was locked or unlocked since the save started. A running save ends with it; a paused one
    /// goes on only by a new Resume.
    fn locked(&self) -> bool;
    /// What this save's iPhone says about itself, while it is connected.
    fn phone(&self) -> Option<PhoneCaps>;
    fn pin(&self) -> String;
    /// Resume was pressed in the window, which is unlocked with `pin` now.
    fn resumed(&self, pin: Option<String>);
}

/// How a save that didn't keep every item ended.
#[derive(Debug, PartialEq)]
pub(super) enum Halt {
    Cancelled,
    /// The access to the iPhone ended (see `SaveWorld`), or an old iPhone app started again.
    Ended,
    Failed(u16, String),
}

/// What arrives of one answer, read on its own thread.
enum Part {
    Head(AnswerMeta),
    Bytes(Vec<u8>),
    /// The connection was closed, or everything that was announced is here.
    End,
    Refused(u16),
    Broken(String),
}

/// Reads one answer on its own thread, so a silent connection never holds up Cancel, Pause or the cable, and
/// the socket keeps one long time limit (Windows may lose bytes when a short one runs out). Dropping the
/// receiver ends the thread and closes the connection.
fn read_answer(s: UsbStream, method: &'static str, pin: &str, target: &str, headers: &str, wait: Duration) -> Receiver<Part> {
    let (tx, rx) = std::sync::mpsc::sync_channel(2);
    let (pin, target, headers) = (pin.to_string(), target.to_string(), headers.to_string());
    thread::spawn(move || {
        let (mut body, meta) = match ask_over(s, method, &pin, &target, &headers, wait) {
            Ok(v) => v,
            Err(AskFail::Status(code)) => { let _ = tx.send(Part::Refused(code)); return }
            Err(AskFail::Broken(e)) => { let _ = tx.send(Part::Broken(e)); return }
        };
        let mut left = meta.content_length;
        if tx.send(Part::Head(meta)).is_err() || method == "HEAD" { return; }
        let mut buf = vec![0u8; SPLICE_BUF];
        loop {
            let want = left.map_or(buf.len(), |l| l.min(buf.len() as u64) as usize);
            let part = if want == 0 { Part::End } else {
                match body.read(&mut buf[..want]) {
                    Ok(0) => Part::End,
                    Ok(n) => { left = left.map(|l| l - n as u64); Part::Bytes(buf[..n].to_vec()) }
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(e) => Part::Broken(format!("{:?}", e.kind())),
                }
            };
            let last = !matches!(part, Part::Bytes(_));
            if tx.send(part).is_err() || last { return; }
        }
    });
    rx
}

/// Build 80 (R1-02): a new hidden file. On Windows other programs may only read it while the copy holds it
/// (`FILE_SHARE_READ`): Rust's own default would let them write to it, rename it and delete it, and the SHA-256 is made
/// from the bytes that arrive, not from the disk.
fn open_stage(path: &Path) -> io::Result<File> {
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        fs::OpenOptions::new().read(true).write(true).create_new(true).share_mode(1).open(path)
    }
    #[cfg(not(windows))]
    {
        File::create_new(path)
    }
}

/// The hidden file one item is written to. Dropped before it got its name, it is removed.
struct Stage {
    path: PathBuf,
    file: Option<File>,
    note: Option<String>,
    id: Option<FileIdentity>,
    /// What it looked like when the save stood still.
    rested: Option<FileIdentity>,
    published: bool,
}

impl Stage {
    fn create(dir: &Path) -> io::Result<Stage> {
        let path = dir.join(format!("{}{}", crate::stages::PREFIX, generate_hex_id()?));
        let file = open_stage(&path)?;
        let note = crate::stages::stages().began(&path, &file);
        let id = file_identity(&file);
        Ok(Stage { path, file: Some(file), note, id, rested: None, published: false })
    }

    fn write(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.file.as_mut().ok_or_else(|| io::Error::other("closed"))?.write_all(bytes)
    }

    /// Back to `len` bytes: after a restart, or after a write that failed halfway.
    fn cut(&mut self, len: u64) -> io::Result<()> {
        use std::io::Seek;
        let f = self.file.as_mut().ok_or_else(|| io::Error::other("closed"))?;
        f.set_len(len)?;
        f.seek(io::SeekFrom::Start(len)).map(|_| ())
    }

    /// Before the save stands still: everything is on the disk, and how the file looks is noted.
    fn rest(&mut self) {
        if let Some(f) = &self.file {
            let _ = f.sync_all();
            self.rested = file_identity(f);
        }
    }

    /// Nobody touched the file since `rest`.
    fn untouched(&self) -> bool {
        match (&self.file, &self.rested) {
            (Some(f), Some(then)) => file_identity(f).as_ref() == Some(then) && is_at(&self.path, then),
            _ => true,
        }
    }

    fn finish(&mut self) -> io::Result<Finished> {
        let f = self.file.take().ok_or_else(|| io::Error::other("closed"))?;
        Finished::close(&self.path, f)
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        self.file = None; // Windows removes only a closed file.
        let mut over = self.published;
        if !over {
            // Only the file this save made: another one put in its place is not ours to delete.
            let now = File::open(&self.path).ok().and_then(|f| file_identity(&f));
            let ours = match (&self.id, &now) {
                (Some(a), Some(b)) => (a.volume, a.index) == (b.volume, b.index),
                _ => true,
            };
            over = !ours || fs::remove_file(&self.path).is_ok() || !self.path.exists();
        }
        if let Some(note) = self.note.as_deref().filter(|_| over) {
            crate::stages::stages().over(note);
        }
    }
}

/// What is here of one item.
struct Got {
    bytes: u64,
    total: Option<u64>,
    version: Option<String>,
    hash: Sha256,
    /// How many answers the bytes came from.
    answers: u32,
    /// The iPhone's app was started again in between, so its versions can't be compared: only the digest of
    /// the whole file proves it.
    by_digest: bool,
}

impl Got {
    fn nothing() -> Got {
        Got { bytes: 0, total: None, version: None, hash: Sha256::new(), answers: 0, by_digest: false }
    }

    fn complete(&self) -> bool {
        self.answers > 0 && self.total == Some(self.bytes)
    }

    fn left(&self) -> u64 {
        self.total.unwrap_or(0).saturating_sub(self.bytes)
    }
}

/// What the iPhone says about a file now (`/_nx_usb/files/check`).
struct Look {
    version: String,
    size: u64,
    folder: bool,
    sha256: Option<String>,
}

/// Whether a finished copy is what the iPhone has.
#[derive(Debug, PartialEq)]
enum Proof {
    /// `hashed`: by its SHA-256, not only by the version.
    Good { hashed: bool },
    /// A photo whose bytes aren't the export the iPhone named.
    Damaged,
    /// The file on the iPhone is another one now.
    Changed,
    /// The iPhone couldn't be asked; why.
    NotNow(&'static str),
    Ended,
}

/// How long the iPhone may take to read a file of `size` bytes for its digest, beyond the usual wait.
fn digest_limit(size: u64) -> Duration {
    Duration::from_secs(60 + size / (20 << 20))
}

/// Why the copy stopped taking bytes.
enum Stopped {
    /// Every byte is here, or Cancel, Pause or the end of the access came.
    Look,
    Broke(&'static str),
    /// This PC couldn't write.
    Disk,
}

/// The copy of one Save to PC.
pub(super) struct SaveCopy<'a> {
    pub cfg: &'a UsbBridgeConfig,
    /// Also held by looks on the side, which may outlast this copy: they never hold up Cancel or Pause.
    pub env: Arc<dyn RouteEnv + Send + Sync>,
    pub world: &'a dyn SaveWorld,
    pub save: &'a SaveJob,
    pub router: IphoneLinkRouter<'a>,
    pub dest: &'a Path,
    /// The link in use, for the reports to the iPhone.
    pub link: SharedLink,
    pub op: String,
    /// The start of the iPhone's app this save talks to.
    pub epoch: Option<String>,
    pub clock: PhaseClock,
    /// Every kept item was proven by its SHA-256.
    pub hashed: bool,
    pub bytes: u64,
    pub cable: CablePlan,
    /// How far a copy has to get for its breaks to be forgotten.
    pub real_progress: u64,
    /// How often a finished copy looks for its iPhone by itself.
    pub recheck: Duration,
    /// The bytes that were here when the copy last moved to the cable.
    pub moved_at: u64,
    /// The person chose to start this item again, whatever version it is now, and nothing of it is here yet.
    pub anew: bool,
}

impl SaveCopy<'_> {
    pub fn run(&mut self, items: &[PullItem]) -> Result<(), Halt> {
        for (i, item) in items.iter().enumerate() {
            if self.save.step() == Step::Cancel { return Err(Halt::Cancelled); }
            self.save.next_item(item.safe_filename(), i + 1);
            self.item(item, i + 1)?;
        }
        Ok(())
    }

    fn log(&self, stage: &'static str, fields: serde_json::Value) {
        crate::nxlog::event(stage, &self.op, fields);
    }

    fn with_epoch(&self, mut target: String) -> String {
        if let Some(epoch) = &self.epoch {
            target.push_str("&server_epoch=");
            target.push_str(&encode_query_component(epoch));
        }
        target
    }

    fn headers(&self, from: u64) -> String {
        let range = if from > 0 { format!("Range: bytes={from}-\r\n") } else { String::new() };
        format!("X-NX-Operation: {}\r\nX-NX-Want-Version: 1\r\n{range}", self.op)
    }

    fn on_link(&self) {
        *self.link.lock().unwrap_or_else(|p| p.into_inner()) = (self.router.link(), self.router.phone_id().map(str::to_string));
    }

    /// What this save's iPhone says about itself now: asked over the link in use, since what the window knows
    /// can be older; else what the window knows. None: not there, or another iPhone.
    fn phone_now(&self) -> Option<PhoneCaps> {
        let bound = self.router.phone.phone_id.clone();
        let stop = || self.save.step() == Step::Cancel || self.world.ended();
        probe_route(&*self.env, self.router.link(), self.router.phone_id(), &self.world.pin(), &stop)
            .filter(|p| p.server_epoch.is_some() && p.phone_id == bound)
            .or_else(|| self.world.phone())
    }

    /// The app on the iPhone was started again since this save last talked to it.
    fn restarted(&self) -> bool {
        self.phone_now().is_some_and(|p| p.server_epoch != self.epoch)
    }

    /// The first part of an answer, or why there is none. Cancel and Pause end the wait.
    fn first(&self, rx: &Receiver<Part>, wait: Duration) -> Option<Part> {
        let until = Instant::now() + wait;
        loop {
            if self.save.step() != Step::Go || self.world.ended() { return None; }
            match rx.recv_timeout(LOOK.min(until.saturating_duration_since(Instant::now()))) {
                Ok(part) => return Some(part),
                Err(RecvTimeoutError::Disconnected) => return Some(Part::Broken(IPHONE_NO_ANSWER.into())),
                Err(RecvTimeoutError::Timeout) if Instant::now() >= until => return Some(Part::Broken(IPHONE_NO_ANSWER.into())),
                Err(RecvTimeoutError::Timeout) => {}
            }
        }
    }

    fn item(&mut self, item: &PullItem, index: usize) -> Result<(), Halt> {
        self.log("save_open", serde_json::json!({"item": index}));
        let cant = |e: io::Error| Halt::Failed(500, format!("Could not create file in PC folder: {e}"));
        let mut target = self.with_epoch(item.iphone_download_target());
        let mut tries = Tries::new(self.real_progress);
        // The save stood still in this item: the person was told it goes on, so it neither starts over
        // without asking nor ends because the iPhone isn't there yet.
        let mut promised = false;
        (self.moved_at, self.anew) = (0, false);
        loop {
            let mut stage = Stage::create(self.dest).map_err(cant)?;
            let mut got = Got::nothing();
            self.copy(item, &mut target, &mut stage, &mut got, &mut tries, &mut promised)?;

            self.save.phase("finishing");
            self.log("save_sync", serde_json::json!({"bytes": got.bytes}));
            let done = stage.finish().map_err(|e| Halt::Failed(500, format!("Could not finalize saved file: {e}")))?;
            match self.settle(item, &mut target, &mut got)? {
                Settle::Keep { hashed } => {
                    self.publish(item, &mut stage, &done, &got)?;
                    self.hashed &= hashed;
                    self.log("save_committed", serde_json::json!({"bytes": got.bytes, "item": index, "verified": hashed}));
                    self.clock.kept(got.bytes);
                    self.bytes += got.bytes;
                    return Ok(());
                }
                Settle::Again => {
                    promised = true;
                    tries = Tries::new(self.real_progress);
                }
                Settle::Damaged => {
                    self.clock.retried(got.bytes);
                    self.save.lock().restart();
                    if !tries.broke(0) {
                        return Err(Halt::Failed(502, format!("“{}” arrived damaged from the iPhone, so it wasn't saved. Try again.", item.safe_filename())));
                    }
                }
            }
        }
    }

    // MARK: Bytes

    /// Reads the item until every byte is here, over as many answers as it takes.
    fn copy(&mut self, item: &PullItem, target: &mut String, stage: &mut Stage, got: &mut Got, tries: &mut Tries, promised: &mut bool) -> Result<(), Halt> {
        let mut opened_once = false;
        let mut sampled = Instant::now();
        while !got.complete() {
            if self.world.ended() || self.world.locked() { return Err(Halt::Ended); }
            match self.save.step() {
                Step::Cancel => return Err(Halt::Cancelled),
                Step::Pause => { *promised = true; self.stand(why::ASKED, item, target, stage, got, tries)?; continue }
                Step::Go => {}
            }
            // Ask for the rest.
            let headers = self.headers(got.bytes);
            let opened = self.router.open();
            let first = match opened {
                Ok(s) => {
                    self.on_link();
                    let rx = read_answer(s, "GET", &self.world.pin(), target, &headers, IPHONE_ANSWER_WAIT);
                    self.first(&rx, IPHONE_ANSWER_WAIT + Duration::from_secs(5)).map(|part| (part, Some(rx)))
                }
                Err(e) if e == SEND_CANCELLED => None,
                Err(e) => Some((Part::Broken(e), None)),
            };
            // Cancel, Pause or the end of the access: the top of the loop deals with it.
            let Some((part, rx)) = first else { continue };
            let (meta, mut rx) = match (part, rx) {
                (Part::Head(meta), Some(rx)) => (meta, rx),
                (Part::Refused(code), _) => {
                    if code == 401 { forget_turned_down_key(self.cfg, &self.world.pin()); }
                    self.log("save_refused", serde_json::json!({"status": code, "bytes": got.bytes, "transport": transport_token(self.router.link())}));
                    if !opened_once && !*promised {
                        let (code, message) = download_error(&format!("iPhone returned HTTP {code}"));
                        return Err(Halt::Failed(code, message.into()));
                    }
                    // Started again while the iPhone was away: now it can say which version there is.
                    if code == 409 && self.anew && tries.broke(0) && self.meet_again(item, target, got).is_ok() { continue; }
                    let reason = match code {
                        401 | 403 => why::DENIED,
                        409 if self.restarted() => why::RESTARTED,
                        404 | 409 | 416 => why::CHANGED,
                        _ => { self.broke(got, tries, "refused", item, target, stage, promised)?; continue }
                    };
                    *promised = true;
                    self.stand(reason, item, target, stage, got, tries)?;
                    continue;
                }
                (part, _) => {
                    let why_text = match part { Part::Broken(e) => e, _ => IPHONE_NO_ANSWER.into() };
                    if !opened_once && !*promised {
                        let (code, message) = download_error(&why_text);
                        return Err(Halt::Failed(code, message.into()));
                    }
                    self.broke(got, tries, "no_answer", item, target, stage, promised)?;
                    continue;
                }
            };
            if opened_once {
                // Build 76 (NX076-01): asked again after a break. Bytes thrown away are added below.
                self.clock.retried(0);
            }
            opened_once = true;
            match plan_resume(got.bytes, got.total, got.version.as_deref(), &meta) {
                ResumePlan::Append(_) => {
                    self.log("save_resume", serde_json::json!({"offset": got.bytes, "transport": transport_token(self.router.link())}));
                }
                _ if *promised && got.bytes > 0 => {
                    // Another version, or an answer that isn't the rest: ask before gigabytes go.
                    drop(rx);
                    self.log("save_changed", serde_json::json!({"status": meta.code, "bytes": got.bytes}));
                    self.stand(why::CHANGED, item, target, stage, got, tries)?;
                    continue;
                }
                ResumePlan::Restart(total) => {
                    let Some(total) = total else {
                        // Without a length nobody could tell a whole file from half of one.
                        return Err(Halt::Failed(502, "The iPhone didn't say how long this file is, so it wasn't saved.".into()));
                    };
                    if got.bytes > 0 {
                        self.log("save_restart", serde_json::json!({"status": meta.code}));
                        self.clock.retry_bytes += got.bytes;
                        self.save.lock().restart();
                    }
                    *got = Got { total: Some(total), version: meta.version.clone(), ..Got::nothing() };
                    if stage.cut(0).is_err() {
                        drop(rx);
                        *promised = true;
                        self.stand(why::DISK, item, target, stage, got, tries)?;
                        continue;
                    }
                }
                ResumePlan::Discard => {
                    // A part that doesn't fit what was read: start over from the first byte.
                    drop(rx);
                    self.log("save_discard", serde_json::json!({"status": meta.code}));
                    self.clock.retry_bytes += got.bytes;
                    self.save.lock().restart();
                    *got = Got::nothing();
                    if stage.cut(0).is_err() {
                        *promised = true;
                        self.stand(why::DISK, item, target, stage, got, tries)?;
                    } else {
                        self.broke(got, tries, "part_did_not_fit", item, target, stage, promised)?;
                    }
                    continue;
                }
            }
            got.answers += 1;
            self.anew = false;
            {
                let mut p = self.save.lock();
                p.total = got.total;
                p.bytes = got.bytes;
                p.set_phase("copying");
            }
            self.log("save_read", serde_json::json!({"expected": got.total, "offset": got.bytes, "transport": transport_token(self.router.link())}));

            // Take what comes, and look at the cable four times a second.
            let stopped = {
                let mut asking: Option<(u32, Instant, Receiver<bool>)> = None;
                let mut looked = Instant::now();
                loop {
                    if got.complete() || self.save.step() != Step::Go || self.world.ended() || self.world.locked() { break Stopped::Look; }
                    let mut taken = None;
                    if looked.elapsed() >= LOOK {
                        looked = Instant::now();
                        if let Some((next, first)) = self.cable(item, target, got, &mut asking) {
                            rx = next;
                            got.answers += 1;
                            taken = Some(first);
                        }
                    }
                    if taken.is_none() {
                        match rx.recv_timeout(LOOK) {
                            Ok(Part::Bytes(bytes)) => taken = Some(bytes),
                            Ok(Part::End) => break Stopped::Broke("closed_early"),
                            Ok(_) | Err(RecvTimeoutError::Disconnected) => break Stopped::Broke("connection_broke"),
                            Err(RecvTimeoutError::Timeout) => {}
                        }
                    }
                    let Some(bytes) = taken else { continue };
                    if stage.write(&bytes).is_err() { break Stopped::Disk; }
                    got.hash.update(&bytes);
                    got.bytes += bytes.len() as u64;
                    crate::awake::bytes_moved();
                    self.clock.took(bytes.len() as u64);
                    self.save.lock().bytes = got.bytes;
                    if sampled.elapsed() >= Duration::from_secs(5) {
                        sampled = Instant::now();
                        self.log("save_progress", serde_json::json!({"bytes": got.bytes, "expected": got.total, "transport": transport_token(self.router.link())}));
                    }
                }
            };
            // Whatever comes next, this answer is over for the iPhone.
            drop(rx);
            match stopped {
                Stopped::Look => {}
                Stopped::Broke(reason) => self.broke(got, tries, reason, item, target, stage, promised)?,
                Stopped::Disk => {
                    self.log("save_disk", serde_json::json!({"bytes": got.bytes}));
                    *promised = true;
                    self.stand(why::DISK, item, target, stage, got, tries)?;
                }
            }
        }
        Ok(())
    }

    /// A read broke. It is tried again while it gets anywhere; after four breaks in a row without real
    /// progress the save stands still and keeps what it has.
    #[allow(clippy::too_many_arguments)]
    fn broke(&mut self, got: &mut Got, tries: &mut Tries, reason: &'static str, item: &PullItem, target: &mut String, stage: &mut Stage, promised: &mut bool) -> Result<(), Halt> {
        self.log("save_broken", serde_json::json!({"bytes": got.bytes, "expected": got.total, "reason": reason, "transport": transport_token(self.router.link())}));
        // Pulled out, or it carried the copy a good way: the next time it is there counts as new. A cable that
        // is still in and broke at once has used up one of its tries.
        if self.router.link() != IphoneLink::Wifi && (self.router.usb_back().is_none() || got.bytes >= self.moved_at.saturating_add(self.real_progress)) {
            self.cable.unplugged();
        }
        if tries.broke(got.bytes) {
            self.save.phase("reconnecting");
            thread::sleep(Duration::from_millis(400));
            return Ok(());
        }
        *promised = true;
        let reason = if self.restarted() { why::RESTARTED } else { why::AWAY };
        self.stand(reason, item, target, stage, got, tries)
    }

    // MARK: Standing still

    /// Stands still with nothing open on the iPhone until the person decides, then makes sure that what is
    /// here can go on: the same staged file, the same iPhone, and a file there that fits.
    fn stand(&mut self, reason: &'static str, item: &PullItem, target: &mut String, stage: &mut Stage, got: &mut Got, tries: &mut Tries) -> Result<(), Halt> {
        let mut reason = reason;
        loop {
            stage.rest();
            let (save, world) = (self.save, self.world);
            let woken = save.wait(reason, Duration::from_secs(1), &mut || world.ended());
            if world.ended() { return Err(Halt::Ended); }
            match woken {
                Woken::Cancel => return Err(Halt::Cancelled),
                Woken::Resume | Woken::Again => {}
            }
            world.resumed(save.take_pin());
            *tries = Tries::new(self.real_progress);
            // A sync or antivirus program may touch the file's times: then its bytes decide.
            let whole = woken == Woken::Resume && (stage.untouched() || match here(&stage.path, got.bytes, &got.hash) {
                Here::Ours => true,
                Here::Other => false,
                Here::Held => { reason = why::BUSY; continue }
            });
            if !whole {
                self.anew |= woken == Woken::Again;
                if woken != Woken::Again { self.log("save_stage_changed", serde_json::json!({"bytes": got.bytes})); }
                self.clock.retry_bytes += got.bytes;
                *got = Got::nothing();
                save.lock().restart();
                let fresh = Stage::create(self.dest).map_err(|e| Halt::Failed(500, format!("Could not create file in PC folder: {e}")))?;
                *stage = fresh;
            } else if stage.cut(got.bytes).is_err() {
                reason = why::DISK;
                continue;
            }
            match self.meet_again(item, target, got) {
                Ok(()) => return Ok(()),
                Err(next) => reason = match (save.step(), next) {
                    (Step::Cancel, _) => return Err(Halt::Cancelled),
                    (Step::Pause, _) => why::ASKED,
                    // `check` is for a copy that is complete.
                    (Step::Go, why::CHECK) => why::AWAY,
                    (Step::Go, next) => next,
                },
            }
        }
    }

    /// After a wait: the iPhone's app may have been started again. Its ids for files and folders are new then,
    /// so a file is looked up again; if it still has the same size the copy goes on, and at the end its whole
    /// SHA-256 has to agree. The error is why the save has to stand still again.
    fn meet_again(&mut self, item: &PullItem, target: &mut String, got: &mut Got) -> Result<(), &'static str> {
        let Some(phone) = self.phone_now() else {
            // Not connected at this moment: the router looks for it when the copy goes on.
            return Ok(());
        };
        let new_start = phone.server_epoch != self.epoch;
        let before = std::mem::replace(&mut self.epoch, phone.server_epoch.clone());
        self.save.lock().knows = phone.has(SAVE_CONTROL);
        self.router.rebind(phone, &self.world.pin());
        if !new_start && !self.anew { return Ok(()); }
        if item.kind == "photo" {
            *target = self.with_epoch(item.iphone_download_target());
            return Ok(());
        }
        // Without an answer it is as if nobody had looked: the next time it has to be looked up again.
        let now = self.look(item, false).inspect_err(|_| self.epoch = before)?;
        if self.anew {
            self.aim(item, target, &now.version);
            return Ok(());
        }
        self.log("save_new_start", serde_json::json!({"bytes": got.bytes}));
        if now.folder || now.version.is_empty() || got.total.is_some_and(|t| t != now.size) { return Err(why::CHANGED); }
        self.aim(item, target, &now.version);
        if got.answers > 0 {
            got.by_digest = true;
            got.version = Some(now.version);
        }
        Ok(())
    }

    /// Points the save at this version of the file.
    fn aim(&self, item: &PullItem, target: &mut String, version: &str) {
        let now = PullItem {
            version: version.to_string(), scope: String::new(), kind: item.kind.clone(), id: item.id.clone(), root: item.root.clone(),
            path: item.path.clone(), name: item.name.clone(), format: item.format.clone(),
        };
        *target = self.with_epoch(now.iphone_download_target());
    }

    // MARK: Back to the cable

    /// While the copy runs over Wi-Fi: once the cable is steady, asks the iPhone over it on the side whether the
    /// rest can be had there (a look without any effect, whose refusal ends nothing), and only then holds the
    /// copy for at most two seconds to move. Returns the new answer and its first bytes, or None to go on as
    /// before. Only files move: for a photo the iPhone would have to export and hash it again first.
    fn cable(&mut self, item: &PullItem, target: &str, got: &Got, asking: &mut Option<(u32, Instant, Receiver<bool>)>) -> Option<(Receiver<Part>, Vec<u8>)> {
        if item.kind == "photo" || got.version.is_none() || !self.router.switchable || self.router.link() != IphoneLink::Wifi {
            return None;
        }
        let id = self.router.phone_id().map(str::to_string);
        let (pin, headers) = (self.world.pin(), self.headers(got.bytes));
        let Some((device, since, answer)) = asking.take() else {
            let device = self.cable.look(Instant::now(), self.router.usb_back(), got.left())?;
            let (tx, rx) = std::sync::mpsc::channel();
            let (have, total, version, target) = (got.bytes, got.total, got.version.clone(), target.to_string());
            let env = self.env.clone();
            thread::spawn(move || {
                let fits = env.connect(IphoneLink::Usb(device), id.as_deref()).ok()
                    .and_then(|s| ask_over(s, "HEAD", &pin, &target, &headers, Duration::from_secs(3)).ok())
                    .is_some_and(|(_, meta)| matches!(plan_resume(have, total, version.as_deref(), &meta), ResumePlan::Append(_)));
                let _ = tx.send(fits);
            });
            *asking = Some((device, Instant::now(), rx));
            return None;
        };
        let report = |run: &Self, outcome: &'static str, took: Duration| run.log("cable_look", serde_json::json!({
            "preferred": "usb", "transport": transport_token(run.router.link()), "outcome": outcome,
            "bytes": got.bytes, "ms": took.as_millis() as u64, "waited_ms": since.elapsed().as_millis() as u64
        }));
        match answer.try_recv() {
            Err(std::sync::mpsc::TryRecvError::Empty) => { *asking = Some((device, since, answer)); return None }
            Ok(true) => {}
            _ => {
                self.cable.tried(Instant::now(), Duration::ZERO);
                report(self, "not_ready", Duration::ZERO);
                return None;
            }
        }
        // The iPhone has the rest for us on the cable. From here the copy is held.
        if !self.save.begin_switch() { return None; }
        let held = Instant::now();
        let until = held + self.cable.hold;
        let moved = (|| {
            let (tx, rx) = std::sync::mpsc::channel();
            let env = self.env.clone();
            thread::spawn(move || { let _ = tx.send(env.connect(IphoneLink::Usb(device), id.as_deref())); });
            let stream = loop {
                match rx.recv_timeout(Duration::from_millis(20)) {
                    Ok(s) => break s.ok()?,
                    Err(RecvTimeoutError::Disconnected) => return None,
                    Err(RecvTimeoutError::Timeout) if Instant::now() >= until || self.save.step() != Step::Go => return None,
                    Err(RecvTimeoutError::Timeout) => {}
                }
            };
            let answer = read_answer(stream, "GET", &pin, target, &headers, self.cable.hold);
            let left = |until: Instant| until.saturating_duration_since(Instant::now());
            match self.first(&answer, left(until))? {
                Part::Head(meta) if matches!(plan_resume(got.bytes, got.total, got.version.as_deref(), &meta), ResumePlan::Append(_)) => {}
                _ => return None,
            }
            match self.first(&answer, left(until))? { Part::Bytes(first) => Some((answer, first)), _ => None }
        })();
        let took = held.elapsed();
        self.cable.tried(Instant::now(), took);
        if moved.is_some() {
            self.router.move_to(IphoneLink::Usb(device));
            self.moved_at = got.bytes;
            self.on_link();
        }
        report(self, if moved.is_some() { "moved" } else { "kept" }, took);
        // The speed is measured afresh on either side of the move.
        self.save.phase("copying");
        moved
    }

    // MARK: Proof

    /// One look at the file on the iPhone, never asked twice by itself: with `digest` it reads the whole file.
    /// The error is why it couldn't be asked.
    fn look(&mut self, item: &PullItem, digest: bool) -> Result<Look, &'static str> {
        let mut target = self.with_epoch(format!("/_nx_usb/files/check?root={}&path={}", encode_query_component(&item.root), encode_query_component(&item.path)));
        if digest { target.push_str("&digest=1"); }
        let wait = if digest { digest_limit(self.save.lock().total.unwrap_or(0)) } else { Duration::from_secs(20) };
        let s = self.router.open().map_err(|_| why::CHECK)?;
        self.on_link();
        let rx = read_answer(s, "GET", &self.world.pin(), &target, &format!("X-NX-Operation: {}\r\n", self.op), wait);
        match self.first(&rx, wait) {
            Some(Part::Head(meta)) if meta.content_length.is_some_and(|l| l <= 64 << 10) => {}
            Some(Part::Refused(401 | 403)) => return Err(why::DENIED),
            Some(Part::Refused(409)) if self.restarted() => return Err(why::RESTARTED),
            _ => return Err(why::CHECK),
        }
        let mut body = Vec::new();
        loop {
            match self.first(&rx, Duration::from_secs(20)) {
                Some(Part::Bytes(b)) => body.extend_from_slice(&b),
                Some(Part::End) => break,
                _ => return Err(why::CHECK),
            }
        }
        let v: serde_json::Value = serde_json::from_slice(&body).map_err(|_| why::CHECK)?;
        Ok(Look {
            version: v["version"].as_str().ok_or(why::CHECK)?.to_string(),
            size: v["size"].as_u64().unwrap_or(0),
            folder: v["folder"].as_bool().unwrap_or(false),
            sha256: v["sha256"].as_str().map(str::to_string),
        })
    }

    fn prove(&mut self, item: &PullItem, got: &Got) -> Proof {
        let ours = got.hash.clone().finalize_hex();
        let Some(version) = &got.version else {
            // An iPhone app from before Build 75 names no version: the length is all there is to check, and it
            // must still be the same start of the app.
            return match self.world.phone() {
                Some(p) if p.server_epoch == self.epoch => Proof::Good { hashed: false },
                Some(_) => Proof::Ended,
                None => Proof::NotNow(why::CHECK),
            };
        };
        if item.kind == "photo" {
            // The version of a photo is the start of the SHA-256 of what the iPhone exported.
            return if version.len() == 32 && ours[..32].eq_ignore_ascii_case(version) { Proof::Good { hashed: true } } else { Proof::Damaged };
        }
        let whole = got.answers > 1 || got.by_digest;
        let now = match self.look(item, whole) { Ok(l) => l, Err(reason) => return Proof::NotNow(reason) };
        if now.version.is_empty() {
            // The file was removed from the iPhone after its last byte came: this may be the only copy left.
            self.log("save_source_gone", serde_json::json!({"bytes": got.bytes}));
            return Proof::Good { hashed: false };
        }
        if now.folder || (!got.by_digest && now.version != *version) { return Proof::Changed; }
        if !whole { return Proof::Good { hashed: false }; }
        if !now.sha256.as_deref().is_some_and(|sha| sha.eq_ignore_ascii_case(&ours)) {
            self.log("save_digest_mismatch", serde_json::json!({"bytes": got.bytes, "item": self.save.lock().index}));
            return Proof::Changed;
        }
        // Read while it was being changed? Then the version is another one now.
        match self.look(item, false) {
            Ok(after) if after.version == now.version => Proof::Good { hashed: true },
            Ok(_) => Proof::Changed,
            Err(reason) => Proof::NotNow(reason),
        }
    }

    /// Proves the finished copy, however long the iPhone has to be waited for. It is never thrown away because
    /// the iPhone couldn't be asked.
    fn settle(&mut self, item: &PullItem, target: &mut String, got: &mut Got) -> Result<Settle, Halt> {
        loop {
            if self.world.ended() || self.world.locked() { return Err(Halt::Ended); }
            self.save.phase("verifying");
            let started = Instant::now();
            let proof = self.prove(item, got);
            if self.save.step() == Step::Cancel { return Err(Halt::Cancelled); }
            let reason = match proof {
                Proof::Good { hashed } => {
                    self.log("save_proven", serde_json::json!({"verified": hashed, "ms": started.elapsed().as_millis() as u64, "bytes": got.bytes}));
                    return Ok(Settle::Keep { hashed });
                }
                Proof::Damaged => {
                    self.log("save_digest_mismatch", serde_json::json!({"bytes": got.bytes}));
                    return Ok(Settle::Damaged);
                }
                Proof::Ended => return Err(Halt::Ended),
                Proof::Changed => why::CHANGED,
                Proof::NotNow(reason) => reason,
            };
            self.log("save_not_proven", serde_json::json!({"reason": reason, "bytes": got.bytes}));
            // The app was started again: its ids are new, but the digest settles it without asking anyone.
            if reason == why::RESTARTED && self.meet_again(item, target, got).is_ok() && got.by_digest { continue; }
            // Looks again by itself once the iPhone is back: the check changes nothing.
            let (save, world, recheck, asks) = (self.save, self.world, self.recheck, matches!(reason, why::CHECK | why::RESTARTED));
            let looked = Instant::now();
            let mut by_itself = false;
            let woken = save.wait(if asks { why::CHECK } else { reason }, Duration::from_secs(1), &mut || {
                // While the window is locked it waits for the person.
                by_itself = asks && !world.locked() && looked.elapsed() >= recheck && world.phone().is_some();
                by_itself || world.ended()
            });
            if world.ended() { return Err(Halt::Ended); }
            if woken == Woken::Cancel { return Err(Halt::Cancelled); }
            let pin = save.take_pin();
            if !by_itself || pin.is_some() { world.resumed(pin); }
            if woken == Woken::Again {
                self.clock.retried(got.bytes);
                save.lock().restart();
                *got = Got::nothing();
                self.anew = true;
            }
            let met = self.meet_again(item, target, got);
            if woken == Woken::Again { return Ok(Settle::Again); }
            if met == Err(why::CHANGED) { self.log("save_not_proven", serde_json::json!({"reason": why::CHANGED, "bytes": got.bytes})); }
        }
    }

    // MARK: The name

    /// Gives the finished copy its name. From `begin_publish` on Cancel is too late for it.
    fn publish(&mut self, item: &PullItem, stage: &mut Stage, done: &Finished, got: &Got) -> Result<(), Halt> {
        let mut again: Option<Finished> = None;
        loop {
            if self.world.ended() { return Err(Halt::Ended); }
            if !self.save.begin_publish() { return Err(Halt::Cancelled); }
            let mut held_up = 0;
            for _ in 0..200 {
                if !again.as_ref().unwrap_or(done).intact() {
                    // Another program touched it: only the bytes that came from the iPhone may get the name.
                    let now = Finished::now(&stage.path);
                    match here(&stage.path, got.bytes, &got.hash) {
                        Here::Other => {
                            self.log("save_stage_changed", serde_json::json!({"bytes": got.bytes}));
                            return Err(Halt::Failed(500, format!("“{}” was changed on this PC before it was finished, so it wasn't kept. Save it again.", item.safe_filename())));
                        }
                        Here::Ours if now.is_ok() => again = now.ok(),
                        _ => {
                            held_up += 1;
                            if held_up >= 8 { break; }
                            thread::sleep(Duration::from_millis(250));
                        }
                    }
                    continue;
                }
                match crate::pc_files::publish_new(&stage.path, &unique_dest_path(self.dest, &item.safe_filename())) {
                    Ok(()) => {
                        stage.published = true;
                        self.save.kept();
                        return Ok(());
                    }
                    // Another file took the name in between: the next free one is used.
                    Err(e) if e.kind() == io::ErrorKind::AlreadyExists => {}
                    Err(e) => {
                        held_up += 1;
                        if held_up == 1 { self.log("save_name_failed", serde_json::json!({"os": e.raw_os_error(), "kind": format!("{:?}", e.kind())})); }
                        if held_up >= 8 { break; }
                        thread::sleep(Duration::from_millis(250));
                    }
                }
            }
            let (save, world) = (self.save, self.world);
            if save.wait(why::BUSY, Duration::from_secs(1), &mut || world.ended()) == Woken::Cancel { return Err(Halt::Cancelled); }
            world.resumed(save.take_pin());
        }
    }
}

/// What lies at a staged copy's place now.
enum Here {
    /// The `len` bytes that were hashed as they came, and nothing else.
    Ours,
    Other,
    /// It can't be read at this moment: another program holds it.
    Held,
}

fn here(path: &Path, len: u64, hash: &Sha256) -> Here {
    match crate::fs_ops::sha256_file(path) {
        Ok((sha, size)) if size == len && sha.eq_ignore_ascii_case(&hash.clone().finalize_hex()) => Here::Ours,
        Ok(_) => Here::Other,
        Err(e) if e.kind() == io::ErrorKind::NotFound => Here::Other,
        Err(_) => Here::Held,
    }
}

/// How often a finished copy looks for its iPhone by itself (`SaveCopy::recheck`).
pub(super) const RECHECK: Duration = Duration::from_secs(10);

enum Settle {
    Keep { hashed: bool },
    /// Copy the item again from its first byte: the person asked for it.
    Again,
    /// The same because the bytes weren't what the iPhone named.
    Damaged,
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::save_job::{Asked, SaveProgress};
    use crate::usb_bridge::tests::take_one;
    use std::sync::atomic::AtomicU32;

    /// One file on a stand-in iPhone, served on a "cable" port and a "Wi-Fi" port.
    struct Phone {
        data: Mutex<Vec<u8>>,
        version: Mutex<String>,
        epoch: Mutex<String>,
        cable: AtomicBool,
        wifi: AtomicBool,
        /// Each download answer waits this long before every 256 KB: over Wi-Fi, over the cable.
        slow: Mutex<(Duration, Duration)>,
        /// The next download answers stop after this many bytes each.
        cuts: Mutex<Vec<u64>>,
        /// What a download over the cable does: 0 answer, 1 refuse with 401, 2 accept and stay silent, 3 stay
        /// silent when only asked about it too.
        cable_mood: AtomicU32,
        /// Called with the number of bytes sent, after the last byte of an answer.
        after_last: Mutex<Option<Box<dyn Fn(&Phone) + Send>>>,
        /// No `X-NX-Version`, as before Build 75; no length either.
        no_version: AtomicBool,
        no_length: AtomicBool,
        /// This many looks at the file get no answer.
        deaf: AtomicU32,
        /// Send bytes that aren't the file's, this many times.
        damage: AtomicU32,
        seen: Mutex<Vec<String>>,
        sending: AtomicUsize,
    }

    impl Phone {
        fn new(size: usize) -> Arc<Phone> {
            let data: Vec<u8> = (0..size as u32).map(|i| (i.wrapping_mul(2_654_435_761) >> 11) as u8).collect();
            Arc::new(Phone {
                data: Mutex::new(data), version: Mutex::new("a".repeat(32)), epoch: Mutex::new("E1".into()),
                cable: AtomicBool::new(true), wifi: AtomicBool::new(true), slow: Mutex::default(), cuts: Mutex::default(),
                cable_mood: AtomicU32::new(0), after_last: Mutex::default(), no_version: AtomicBool::new(false), no_length: AtomicBool::new(false), deaf: AtomicU32::new(0),
                damage: AtomicU32::new(0), seen: Mutex::default(), sending: AtomicUsize::new(0),
            })
        }

        /// How long every 256 KB takes on either link: long enough for a test to step in, or 0 to get it over with.
        fn pace(&self, ms: u64) {
            *self.slow.lock().unwrap() = (Duration::from_millis(ms), Duration::from_millis(ms));
        }

        fn up(&self, cable: bool) -> bool {
            if cable { self.cable.load(Ordering::SeqCst) } else { self.wifi.load(Ordering::SeqCst) }
        }

        fn caps(&self) -> String {
            format!(r#"{{"version":"2.0.79","phone_id":"P1","server_epoch":"{}","features":["upload-v2","resumable-switch","save-control-v1"]}}"#, self.epoch.lock().unwrap())
        }

        /// The app was started again: every id it gave is worth nothing now.
        fn restart_app(&self) {
            *self.epoch.lock().unwrap() = "E2".into();
            *self.version.lock().unwrap() = "c".repeat(32);
        }

        fn count(&self, what: &str) -> usize {
            self.seen.lock().unwrap().iter().filter(|l| l.contains(what)).count()
        }

        fn serve(self: &Arc<Phone>, cable: bool) -> SocketAddr {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let addr = listener.local_addr().unwrap();
            let phone = self.clone();
            thread::spawn(move || for conn in listener.incoming().flatten() {
                let phone = phone.clone();
                thread::spawn(move || phone.answer(conn, cable));
            });
            addr
        }

        fn answer(&self, mut conn: TcpStream, cable: bool) {
            let mut reader = BufReader::new(conn.try_clone().unwrap());
            let Ok(Some(head)) = read_request_head(&mut reader) else { return };
            if !self.up(cable) { return; }
            let link = if cable { "usb" } else { "wifi" };
            let range = head.header("range").unwrap_or("").to_string();
            self.seen.lock().unwrap().push(format!("{link} {} {} {range} {}", head.method, head.path, head.query.get("digest").cloned().unwrap_or_default()));
            let say = |conn: &mut TcpStream, code: u16, body: &str| { let _ = write!(conn, "HTTP/1.1 {code} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()); };
            if head.path == "/_nx_usb/caps" { return say(&mut conn, 200, &self.caps()); }
            if head.query.get("server_epoch").is_some_and(|e| *e != *self.epoch.lock().unwrap()) { return say(&mut conn, 409, ""); }
            let version = self.version.lock().unwrap().clone();
            if head.path == "/_nx_usb/files/check" && take_one(&self.deaf) { return; }
            if head.path == "/_nx_usb/files/check" {
                let data = self.data.lock().unwrap().clone();
                let gone = data.is_empty();
                let mut v = serde_json::json!({"version": if gone { "" } else { version.as_str() }, "folder": false, "size": data.len()});
                if head.query.get("digest").is_some() { v["sha256"] = { let mut h = Sha256::new(); h.update(&data); h.finalize_hex().into() }; }
                return say(&mut conn, 200, &v.to_string());
            }
            if head.query.get("version").is_some_and(|v| *v != version) { return say(&mut conn, 409, ""); }
            if cable && self.cable_mood.load(Ordering::SeqCst) == 1 { return say(&mut conn, 401, ""); }
            let mood = self.cable_mood.load(Ordering::SeqCst);
            if cable && (mood == 3 || mood == 2 && head.method == "GET") { thread::sleep(Duration::from_secs(3)); return; }
            let mut data = self.data.lock().unwrap().clone();
            if data.is_empty() { return say(&mut conn, 404, ""); }
            // A photo names the SHA-256 of what it exported.
            let version = if head.path == "/_nx_usb/photos/download" { let mut h = Sha256::new(); h.update(&data); h.finalize_hex()[..32].to_string() } else { version };
            if take_one(&self.damage) { let at = data.len() / 2; data[at] ^= 1; }
            let from: usize = range.strip_prefix("bytes=").and_then(|r| r.trim_end_matches('-').parse().ok()).unwrap_or(0);
            let mut answer = if range.is_empty() { "HTTP/1.1 200 OK\r\n".to_string() } else { format!("HTTP/1.1 206 P\r\nContent-Range: bytes {from}-{}/{}\r\n", data.len() - 1, data.len()) };
            if !self.no_length.load(Ordering::SeqCst) { answer.push_str(&format!("Content-Length: {}\r\n", data.len() - from)); }
            if !self.no_version.load(Ordering::SeqCst) { answer.push_str(&format!("X-NX-Version: {version}\r\n")); }
            answer.push_str("Connection: close\r\n\r\n");
            if conn.write_all(answer.as_bytes()).is_err() || head.method == "HEAD" { return; }
            let stop_at = { let mut cuts = self.cuts.lock().unwrap(); if cuts.is_empty() { u64::MAX } else { cuts.remove(0) } };
            self.sending.fetch_add(1, Ordering::SeqCst);
            let mut sent = 0u64;
            for piece in data[from..].chunks(256 * 1024) {
                let slow = *self.slow.lock().unwrap();
                thread::sleep(if cable { slow.1 } else { slow.0 });
                let piece = &piece[..piece.len().min(stop_at.saturating_sub(sent) as usize)];
                if !self.up(cable) || conn.write_all(piece).is_err() { break; }
                sent += piece.len() as u64;
                if sent >= stop_at { break; }
            }
            if sent == (data.len() - from) as u64 { if let Some(f) = self.after_last.lock().unwrap().take() { f(self); } }
            self.sending.fetch_sub(1, Ordering::SeqCst);
        }
    }

    struct Routes { phone: Arc<Phone>, usb: SocketAddr, wifi: SocketAddr }
    impl RouteEnv for Routes {
        fn usb(&self) -> Option<(u32, Option<String>)> { self.phone.up(true).then(|| (7, Some("P1".into()))) }
        fn wifi_present(&self, _: &str) -> bool { self.phone.up(false) }
        fn connect(&self, link: IphoneLink, _: Option<&str>) -> Result<UsbStream, String> {
            let cable = matches!(link, IphoneLink::Usb(_));
            if !self.phone.up(cable) { return Err("not reachable".into()); }
            TcpStream::connect(if cable { self.usb } else { self.wifi }).map(UsbStream::Tcp).map_err(|e| e.to_string())
        }
    }

    struct World { phone: Arc<Phone>, ended: AtomicBool, locked: AtomicBool }
    impl SaveWorld for World {
        fn ended(&self) -> bool { self.ended.load(Ordering::SeqCst) }
        fn locked(&self) -> bool { self.locked.load(Ordering::SeqCst) }
        fn phone(&self) -> Option<PhoneCaps> { (self.phone.up(true) || self.phone.up(false)).then(|| PhoneCaps::parse(&self.phone.caps()).1) }
        fn pin(&self) -> String { "1234".into() }
        fn resumed(&self, _: Option<String>) { self.locked.store(false, Ordering::SeqCst) }
    }

    /// One save running on its own thread, as the window sees it.
    struct Bench { phone: Arc<Phone>, save: Arc<SaveJob>, world: Arc<World>, dir: PathBuf, run: Option<thread::JoinHandle<(Result<(), Halt>, u32, bool)>> }

    fn temp() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("nx-save-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn file_item(name: &str) -> PullItem {
        PullItem { version: "a".repeat(32), scope: String::new(), kind: "file".into(), id: String::new(), root: "app_files".into(), path: format!("/{name}"), name: name.into(), format: String::new() }
    }

    fn photo_item() -> PullItem {
        PullItem { version: String::new(), scope: String::new(), kind: "photo".into(), id: "photo1".into(), root: String::new(), path: String::new(), name: "IMG_1.HEIC".into(), format: "original".into() }
    }

    impl Bench {
        fn start(phone: Arc<Phone>, on_cable: bool, items: Vec<PullItem>, plan: CablePlan) -> Bench {
            Bench::start_with(phone, on_cable, items, plan, RECHECK)
        }

        fn start_with(phone: Arc<Phone>, on_cable: bool, items: Vec<PullItem>, plan: CablePlan, recheck: Duration) -> Bench {
            let dir = temp();
            let save = Arc::new(SaveJob::new(SaveProgress::new("5".repeat(32), 1, "x".into(), items.len())));
            let world = Arc::new(World { phone: phone.clone(), ended: AtomicBool::new(false), locked: AtomicBool::new(false) });
            let run = {
                let (phone, save, world, dir) = (phone.clone(), save.clone(), world.clone(), dir.clone());
                thread::spawn(move || {
                    let env: Arc<dyn RouteEnv + Send + Sync> = Arc::new(Routes { usb: phone.serve(true), wifi: phone.serve(false), phone: phone.clone() });
                    let halted = || save.step() != Step::Go || world.ended();
                    let link = if on_cable { IphoneLink::Usb(7) } else { IphoneLink::Wifi };
                    let mut router = IphoneLinkRouter::known(&*env, "1234", link, PhoneCaps::parse(&phone.caps()).1, &halted, "");
                    router.grace = Duration::from_millis(50);
                    router.wait = Duration::from_millis(100);
                    let cfg = tests_config(&dir);
                    let mut copy = SaveCopy {
                        cfg: &cfg, env: env.clone(), world: &*world, save: &save, router, dest: &dir, link: Arc::new(Mutex::new((link, None))),
                        op: "5".repeat(32), epoch: Some("E1".into()), clock: PhaseClock::new(), hashed: true, bytes: 0, cable: plan, real_progress: 256 << 10, recheck, moved_at: 0, anew: false,
                    };
                    let end = copy.run(&items);
                    if end.is_ok() { save.done(); }
                    (end, copy.router.switches(), copy.hashed)
                })
            };
            Bench { phone, save, world, dir, run: Some(run) }
        }

        fn state(&self) -> String {
            let p = self.save.lock();
            if p.state == "paused" { format!("paused {}", p.reason) } else { p.state.to_string() }
        }

        fn until(&self, state: &str) {
            let end = Instant::now() + Duration::from_secs(20);
            while self.state() != state {
                assert!(Instant::now() < end, "never {state}: {} at {} bytes, asked {:?}", self.state(), self.save.lock().bytes, self.phone.seen.lock().unwrap());
                thread::sleep(Duration::from_millis(5));
            }
        }

        fn until_bytes(&self, n: u64) {
            let end = Instant::now() + Duration::from_secs(20);
            while self.save.lock().bytes < n { assert!(Instant::now() < end, "never {n} bytes: {}", self.state()); thread::sleep(Duration::from_millis(2)); }
        }

        fn end(&mut self) -> (Result<(), Halt>, u32, bool) {
            self.run.take().unwrap().join().unwrap()
        }

        fn files(&self) -> Vec<String> {
            let mut names: Vec<String> = fs::read_dir(&self.dir).unwrap().flatten().map(|e| e.file_name().to_string_lossy().into_owned()).collect();
            names.sort();
            names
        }

        fn saved(&self, name: &str) -> Vec<u8> {
            assert_eq!(self.files(), [name], "one file and nothing left behind");
            fs::read(self.dir.join(name)).unwrap()
        }

        fn stage(&self) -> PathBuf {
            self.dir.join(self.files().into_iter().find(|n| n.starts_with(crate::stages::PREFIX)).expect("a staged copy"))
        }
    }

    impl Drop for Bench {
        fn drop(&mut self) {
            self.save.cancel("pc", "");
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    fn tests_config(dir: &Path) -> UsbBridgeConfig {
        UsbBridgeConfig {
            phone_transfers: Default::default(), transport: UsbTransport::Loopback { host: "127.0.0.1".into(), iphone_port: 1, reverse_port: 1 },
            local_dav_addr: "127.0.0.1:1".parse().unwrap(), reverse_token: String::new(), hostname: "PC".into(),
            shared_root: Arc::new(RwLock::new(dir.to_path_buf())), config_path: None,
            app_config: Arc::new(RwLock::new(AppConfig { shared_root: dir.to_path_buf(), lan_enabled: false, allow_shared_webdav: false, lan_port: 0, ui_port: 0, lan_token: String::new() })),
            lan: crate::lan::LanAddress::new("127.0.0.1:1".parse().unwrap(), false), lan_token: String::new(), lan_fingerprint: String::new(),
            lan_enabled: Arc::new(AtomicBool::new(false)), shared_password: Arc::new(AtomicBool::new(false)),
            phone_tunnels: crate::phone_tunnel::PhoneTunnels::new(), away: Default::default(), cable: crate::road::CableSecret::new().unwrap(),
        }
    }

    /// Never goes back to the cable by itself.
    fn stay() -> CablePlan {
        let mut plan = CablePlan::new();
        plan.tries = 0;
        plan
    }

    /// Goes back to it at once, for files of any size.
    fn eager() -> CablePlan {
        let mut plan = CablePlan::new();
        (plan.stable, plan.worth, plan.rest) = (Duration::from_millis(60), 1, Duration::from_millis(100));
        plan
    }

    const MB: usize = 1 << 20;

    /// NX079-D6: a whole file in one answer is checked by its version after its last byte, a photo by the
    /// digest its version carries; nothing is hashed on the iPhone for either.
    #[test]
    fn b79_one_answer_is_checked_without_reading_the_file_again() {
        let phone = Phone::new(3 * MB);
        let mut b = Bench::start(phone.clone(), true, vec![file_item("a.bin")], stay());
        assert_eq!(b.end(), (Ok(()), 0, false), "kept, but not proven by a hash");
        assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
        assert_eq!((phone.count("/files/check"), phone.count("/files/check  1")), (1, 0));

        let mut b = Bench::start(phone.clone(), true, vec![photo_item()], stay());
        assert_eq!(b.end(), (Ok(()), 0, true));
        assert_eq!(b.saved("IMG_1.HEIC"), *phone.data.lock().unwrap());
    }

    /// NX079-02: ten times the cable is pulled out and put back inside one copy. It moves to Wi-Fi and back
    /// each time, never gives up, and the one file that is kept has the right SHA-256.
    #[test]
    fn b79_ten_cable_cycles_end_in_one_right_file() {
        let phone = Phone::new(80 * MB);
        phone.pace(40);
        let mut b = Bench::start(phone.clone(), true, vec![file_item("film.mov")], eager());
        for turn in 1..=10u64 {
            let wait_for = |what: &str, more_than: usize| {
                let end = Instant::now() + Duration::from_secs(10);
                while phone.count(what) <= more_than { assert!(Instant::now() < end, "turn {turn}: {}", b.state()); thread::sleep(Duration::from_millis(5)); }
            };
            let had = b.save.lock().bytes;
            b.until_bytes(had + 512 * 1024);
            let over_wifi = phone.count("wifi GET /_nx_usb/files/download");
            phone.cable.store(false, Ordering::SeqCst);
            wait_for("wifi GET /_nx_usb/files/download", over_wifi);
            let had = b.save.lock().bytes;
            b.until_bytes(had + 512 * 1024);
            let over_cable = phone.count("usb GET /_nx_usb/files/download");
            phone.cable.store(true, Ordering::SeqCst);
            wait_for("usb GET /_nx_usb/files/download", over_cable);
        }
        phone.pace(0);
        let (end, switches, hashed) = b.end();
        assert_eq!((end, hashed), (Ok(()), true));
        assert_eq!(switches, 20);
        assert_eq!(b.saved("film.mov"), *phone.data.lock().unwrap());
        assert!(phone.count("usb HEAD") >= 10, "asked first, on the side");
    }

    /// NX079-02: the cable is there but the iPhone refuses or stays silent on it. Wi-Fi goes on from the same
    /// byte, the copy is held up only briefly, and nothing is asked twice.
    #[test]
    fn b79_a_cable_that_does_not_work_costs_almost_nothing() {
        for mood in [1u32, 2] {
            let phone = Phone::new(28 * MB);
            phone.cable.store(false, Ordering::SeqCst);
            phone.cable_mood.store(mood, Ordering::SeqCst);
            phone.slow.lock().unwrap().0 = Duration::from_millis(25);
            let mut plan = eager();
            (plan.hold, plan.tries) = (Duration::from_millis(300), 2);
            let mut b = Bench::start(phone.clone(), false, vec![file_item("a.bin")], plan);
            b.until_bytes(MB as u64);
            phone.cable.store(true, Ordering::SeqCst);
            let (mut last, mut at, mut gap) = (0, Instant::now(), Duration::ZERO);
            while !b.run.as_ref().unwrap().is_finished() {
                let now = b.save.lock().bytes;
                if now != last { gap = gap.max(at.elapsed()); (last, at) = (now, Instant::now()); }
                thread::sleep(Duration::from_millis(2));
            }
            let (end, _, hashed) = b.end();
            assert_eq!((end, hashed), (Ok(()), false));
            assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
            assert_eq!(phone.count("wifi GET /_nx_usb/files/download"), 1, "one answer to the end");
            assert_eq!(phone.count("usb HEAD"), 2, "two tries, then no more");
            assert_eq!(phone.count("usb GET /_nx_usb/files/download"), if mood == 1 { 0 } else { 2 });
            assert!(gap < Duration::from_millis(1_500), "held up for {gap:?}");
        }
    }

    /// NX079-02/04: nobody waits for a cable that stays silent: Cancel ends the copy at once.
    #[test]
    fn b79_cancel_never_waits_for_the_cable() {
        let phone = Phone::new(28 * MB);
        phone.cable.store(false, Ordering::SeqCst);
        phone.cable_mood.store(3, Ordering::SeqCst);
        phone.pace(40);
        let mut b = Bench::start(phone.clone(), false, vec![file_item("a.bin")], eager());
        b.until_bytes(MB as u64);
        phone.cable.store(true, Ordering::SeqCst);
        let end = Instant::now() + Duration::from_secs(10);
        while phone.count("usb HEAD") == 0 { assert!(Instant::now() < end, "the cable was never asked"); thread::sleep(Duration::from_millis(2)); }
        let pressed = Instant::now();
        assert_eq!(b.save.cancel("pc", ""), Asked::Taken);
        assert_eq!(b.end().0, Err(Halt::Cancelled));
        assert!(pressed.elapsed() < Duration::from_millis(1_500), "took {:?}", pressed.elapsed());
        assert!(b.files().is_empty());
    }

    /// NX079-06: Pause closes the iPhone's answer, nothing more is read, and Resume goes on from the same byte
    /// of the same version. The whole file is proven by its digest.
    #[test]
    fn b79_a_paused_save_reads_nothing_and_goes_on_from_the_same_byte() {
        let phone = Phone::new(20 * MB);
        phone.cable.store(false, Ordering::SeqCst);
        phone.pace(40);
        let mut b = Bench::start(phone.clone(), false, vec![file_item("a.bin")], stay());
        b.until_bytes(4 * MB as u64);
        assert_eq!(b.save.pause(), Asked::Taken);
        b.until("paused asked");
        let end = Instant::now() + Duration::from_secs(5);
        while phone.sending.load(Ordering::SeqCst) > 0 { assert!(Instant::now() < end, "the answer stays open"); thread::sleep(Duration::from_millis(5)); }
        let (had, asked) = (b.save.lock().bytes, phone.count("GET"));
        thread::sleep(Duration::from_millis(300));
        assert_eq!((b.save.lock().bytes, phone.count("GET")), (had, asked), "nothing happens while paused");
        assert_eq!(fs::metadata(b.stage()).unwrap().len(), had);
        phone.pace(0);
        assert_eq!(b.save.resume(false, None), Asked::Taken);
        assert_eq!(b.save.resume(false, None), Asked::Taken, "pressed twice");
        assert_eq!(b.end(), (Ok(()), 0, true));
        assert_eq!(phone.count(&format!("bytes={had}-")), 1);
        assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
    }

    /// NX079-06: a Resume that can't go on returns to Paused and keeps the copy; so does a copy whose iPhone
    /// went away for good. Cancel then removes everything.
    #[test]
    fn b79_a_resume_that_fails_keeps_the_copy() {
        let phone = Phone::new(12 * MB);
        phone.pace(40);
        let mut b = Bench::start(phone.clone(), false, vec![file_item("a.bin")], stay());
        b.until_bytes(2 * MB as u64);
        phone.cable.store(false, Ordering::SeqCst);
        phone.wifi.store(false, Ordering::SeqCst);
        b.until("paused away");
        let had = b.save.lock().bytes;
        assert_eq!(b.save.resume(false, None), Asked::Taken);
        b.until("preparing");
        b.until("paused away");
        assert_eq!(fs::metadata(b.stage()).unwrap().len(), had, "still there");
        phone.wifi.store(true, Ordering::SeqCst);
        phone.pace(0);
        assert_eq!(b.save.resume(false, None), Asked::Taken);
        assert_eq!(b.end().0, Ok(()));
        assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());

        phone.pace(40);
        let mut b = Bench::start(phone.clone(), false, vec![file_item("a.bin")], stay());
        b.until_bytes(MB as u64);
        phone.wifi.store(false, Ordering::SeqCst);
        b.until("paused away");
        assert_eq!(b.save.cancel("pc", ""), Asked::Taken);
        assert_eq!(b.end().0, Err(Halt::Cancelled));
        assert!(b.files().is_empty());
    }

    /// NX079-06: the iPhone's app is started again while the save is paused. Its versions are new, so the copy
    /// goes on and the digest of the whole file decides. If the file is another one, nothing is kept until
    /// the person starts the item again.
    #[test]
    fn b79_after_an_app_restart_only_the_digest_decides() {
        for changed in [false, true] {
            let phone = Phone::new(12 * MB);
            phone.pace(40);
            let mut b = Bench::start(phone.clone(), false, vec![file_item("a.bin")], stay());
            b.until_bytes(3 * MB as u64);
            b.save.pause();
            b.until("paused asked");
            phone.restart_app();
            if changed { phone.data.lock().unwrap()[100] ^= 1; } // the same size, and a byte that was already copied
            phone.pace(0);
            // The first look at the file gets no answer; what is here is still good for the next one.
            phone.deaf.store(1, Ordering::SeqCst);
            assert_eq!(b.save.resume(false, None), Asked::Taken);
            b.until("paused away");
            assert_eq!(b.save.resume(false, None), Asked::Taken);
            if changed {
                b.until("paused changed");
                assert_eq!(b.files().len(), 1, "nothing was given its name: {:?}", b.files());
                assert_eq!(b.save.resume(false, None), Asked::NotNow);
                assert_eq!(b.save.resume(true, None), Asked::Taken);
            }
            assert_eq!(b.end().0, Ok(()));
            assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
            assert!(phone.count("/files/check  1") >= 1, "the whole file was compared");
        }
        // Another size can't be the same file: it stands still at once.
        let phone = Phone::new(12 * MB);
        phone.pace(40);
        let b = Bench::start(phone.clone(), false, vec![file_item("a.bin")], stay());
        b.until_bytes(MB as u64);
        b.save.pause();
        b.until("paused asked");
        phone.restart_app();
        phone.data.lock().unwrap().push(1);
        b.save.resume(false, None);
        b.until("paused changed");
    }

    /// NX079-D6: every byte is here and the iPhone goes away before it can be asked. The finished copy is kept
    /// and is saved as soon as the check can run. The same when the app is started again in between.
    #[test]
    fn b79_a_finished_copy_waits_for_its_check() {
        for restart in [false, true] {
            let phone = Phone::new(5 * MB);
            *phone.after_last.lock().unwrap() = Some(Box::new(|p| { p.cable.store(false, Ordering::SeqCst); p.wifi.store(false, Ordering::SeqCst); }));
            let mut b = Bench::start(phone.clone(), true, vec![file_item("a.bin")], stay());
            b.until("paused check");
            assert_eq!(fs::metadata(b.stage()).unwrap().len(), 5 * MB as u64);
            assert_eq!(b.save.pause(), Asked::Taken, "already standing still");
            if restart { phone.restart_app(); }
            phone.wifi.store(true, Ordering::SeqCst);
            assert_eq!(b.save.resume(false, None), Asked::Taken);
            assert_eq!(b.end().0, Ok(()));
            assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
            assert_eq!(phone.count("GET /_nx_usb/files/download"), 1, "not copied again");
        }
    }

    /// NX079-D6: the finished copy is checked by itself once the iPhone is back, but not while the window is
    /// locked: then it waits for the person, and nothing goes on.
    #[test]
    fn b79_a_finished_copy_waits_for_a_locked_window() {
        for locked in [false, true] {
            let phone = Phone::new(3 * MB);
            *phone.after_last.lock().unwrap() = Some(Box::new(|p| { p.cable.store(false, Ordering::SeqCst); p.wifi.store(false, Ordering::SeqCst); }));
            let items = vec![file_item("one.bin"), file_item("two.bin")];
            let mut b = Bench::start_with(phone.clone(), true, items, stay(), Duration::from_millis(100));
            b.until("paused check");
            b.world.locked.store(locked, Ordering::SeqCst);
            phone.wifi.store(true, Ordering::SeqCst);
            if locked {
                thread::sleep(Duration::from_millis(2_500));
                assert_eq!((b.state(), b.save.lock().saved), ("paused check".into(), 0));
                assert_eq!(b.save.resume(false, Some("1234".into())), Asked::Taken);
            }
            assert_eq!(b.end().0, Ok(()));
            assert_eq!(b.files(), ["one.bin", "two.bin"]);
        }
    }

    /// NX079-06: Start again is a promise too: the iPhone may be away when it is pressed.
    #[test]
    fn b79_start_again_waits_for_the_iphone() {
        let phone = Phone::new(3 * MB);
        *phone.after_last.lock().unwrap() = Some(Box::new(|p| {
            *p.version.lock().unwrap() = "b".repeat(32);
            p.data.lock().unwrap()[7] ^= 1;
        }));
        let mut b = Bench::start(phone.clone(), true, vec![file_item("a.bin")], stay());
        b.until("paused changed");
        phone.cable.store(false, Ordering::SeqCst);
        phone.wifi.store(false, Ordering::SeqCst);
        assert_eq!(b.save.resume(true, None), Asked::Taken);
        b.until("paused away");
        phone.wifi.store(true, Ordering::SeqCst);
        assert_eq!(b.save.resume(false, None), Asked::Taken);
        assert_eq!(b.end().0, Ok(()), "not asked a second time");
        assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
        assert_eq!(phone.count("GET /_nx_usb/files/download"), 2);
    }

    /// NX079-D6: a file edited while it is copied has another version afterwards and is never kept, also in one
    /// answer. A file removed from the iPhone after its last byte is kept: it may be the only copy.
    #[test]
    fn b79_an_edited_file_is_not_kept_and_a_removed_one_is() {
        let phone = Phone::new(4 * MB);
        *phone.after_last.lock().unwrap() = Some(Box::new(|p| *p.version.lock().unwrap() = "b".repeat(32)));
        let mut b = Bench::start(phone.clone(), true, vec![file_item("a.bin")], stay());
        b.until("paused changed");
        assert!(b.files().iter().all(|n| n.starts_with(crate::stages::PREFIX)));
        b.save.cancel("pc", "");
        assert_eq!(b.end().0, Err(Halt::Cancelled));
        assert!(b.files().is_empty());

        let phone = Phone::new(4 * MB);
        let bytes = phone.data.lock().unwrap().clone();
        *phone.after_last.lock().unwrap() = Some(Box::new(|p| p.data.lock().unwrap().clear()));
        let mut b = Bench::start(phone.clone(), true, vec![file_item("a.bin")], stay());
        assert_eq!(b.end().0, Ok(()));
        assert_eq!(b.saved("a.bin"), bytes);
    }

    /// NX079-06: another program changes the staged copy during a pause. It is never kept: the item starts
    /// again and ends right.
    #[test]
    fn b79_a_staged_copy_changed_on_this_pc_is_never_kept() {
        let phone = Phone::new(10 * MB);
        phone.pace(40);
        let mut b = Bench::start(phone.clone(), false, vec![file_item("a.bin")], stay());
        b.until_bytes(3 * MB as u64);
        b.save.pause();
        b.until("paused asked");
        #[cfg(not(windows))]
        {
            use std::io::Seek;
            // Same length, so only the time tells; Windows counts it in steps of up to 16 ms.
            thread::sleep(Duration::from_millis(60));
            let mut f = fs::OpenOptions::new().write(true).open(b.stage()).unwrap();
            f.seek(io::SeekFrom::Start(5)).unwrap();
            f.write_all(b"not from the iPhone").unwrap();
        }
        // Build 80 (R1-02): on Windows no other program may write to it while the copy holds it.
        #[cfg(windows)]
        assert_eq!(fs::OpenOptions::new().write(true).open(b.stage()).map(|_| ()).map_err(|e| e.raw_os_error()), Err(Some(32)));
        phone.pace(0);
        b.save.resume(false, None);
        assert_eq!(b.end().0, Ok(()));
        assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
    }

    /// NX079-06: a sync program that only touches the staged copy's times costs nothing: its bytes are compared.
    #[test]
    fn b79_a_touched_but_unchanged_copy_goes_on() {
        let phone = Phone::new(10 * MB);
        phone.cable.store(false, Ordering::SeqCst);
        phone.pace(40);
        let touch = |path: &Path| fs::OpenOptions::new().write(true).open(path).unwrap().set_modified(SystemTime::now() + Duration::from_secs(5)).unwrap();
        let mut b = Bench::start(phone.clone(), false, vec![file_item("a.bin")], stay());
        b.until_bytes(3 * MB as u64);
        b.save.pause();
        b.until("paused asked");
        let had = b.save.lock().bytes;
        // Build 80 (R1-02): on Windows another program can't even open it for writing while the copy holds it.
        #[cfg(not(windows))]
        touch(&b.stage());
        #[cfg(windows)]
        assert_eq!(fs::OpenOptions::new().write(true).open(b.stage()).map(|_| ()).map_err(|e| e.raw_os_error()), Err(Some(32)));
        phone.pace(0);
        b.save.resume(false, None);
        assert_eq!(b.end().0, Ok(()));
        assert_eq!(phone.count(&format!("bytes={had}-")), 1, "it went on");
        assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());

        // The same for a finished copy that waits for its check, and a changed one is never named.
        for changed in [false, true] {
            let phone = Phone::new(3 * MB);
            *phone.after_last.lock().unwrap() = Some(Box::new(|p| { p.cable.store(false, Ordering::SeqCst); p.wifi.store(false, Ordering::SeqCst); }));
            let mut b = Bench::start(phone.clone(), true, vec![file_item("a.bin")], stay());
            b.until("paused check");
            if changed { fs::write(b.stage(), b"something else").unwrap(); } else { touch(&b.stage()); }
            phone.wifi.store(true, Ordering::SeqCst);
            b.save.resume(false, None);
            let (end, ..) = b.end();
            if changed {
                assert!(matches!(&end, Err(Halt::Failed(500, why)) if why.contains("changed on this PC")), "{end:?}");
                assert!(b.files().is_empty(), "{:?}", b.files());
            } else {
                assert_eq!(end, Ok(()));
                assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
            }
        }
    }

    /// Build 80 (R1-02): while a copy runs and while it is paused, no other program may write to the hidden file or
    /// rename it; reading it works, and the copy then ends with the right bytes.
    #[cfg(windows)]
    #[test]
    fn b80_other_programs_may_only_read_the_hidden_file() {
        let phone = Phone::new(10 * MB);
        phone.pace(40);
        let mut b = Bench::start(phone.clone(), false, vec![file_item("a.bin")], stay());
        let refused = |stage: &Path| {
            assert_eq!(fs::OpenOptions::new().write(true).open(stage).map(|_| ()).map_err(|e| e.raw_os_error()), Err(Some(32)));
            let other = stage.with_file_name("moved-away");
            assert_eq!(fs::rename(stage, &other).map_err(|e| e.raw_os_error()), Err(Some(32)));
            let mut first = [0u8; 1];
            File::open(stage).unwrap().read_exact(&mut first).unwrap();
        };
        b.until_bytes(2 * MB as u64);
        refused(&b.stage());
        b.save.pause();
        b.until("paused asked");
        refused(&b.stage());
        phone.pace(0);
        b.save.resume(false, None);
        assert_eq!(b.end().0, Ok(()));
        assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
    }

    /// NX079-D6: a virus scanner that holds the finished copy costs nothing: it is waited for, then the person is
    /// asked, and the copy is still there.
    #[cfg(windows)]
    #[test]
    fn b79_a_finished_copy_held_by_another_program_is_kept() {
        use std::os::windows::fs::OpenOptionsExt;
        let phone = Phone::new(3 * MB);
        *phone.after_last.lock().unwrap() = Some(Box::new(|p| { p.cable.store(false, Ordering::SeqCst); p.wifi.store(false, Ordering::SeqCst); }));
        let mut b = Bench::start(phone.clone(), true, vec![file_item("a.bin")], stay());
        b.until("paused check");
        let scanner = fs::OpenOptions::new().read(true).share_mode(0).open(b.stage()).unwrap();
        phone.wifi.store(true, Ordering::SeqCst);
        assert_eq!(b.save.resume(false, None), Asked::Taken);
        b.until("paused busy");
        drop(scanner);
        assert_eq!(b.save.resume(false, None), Asked::Taken);
        assert_eq!(b.end().0, Ok(()));
        assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
    }

    /// NX079-D6: a photo that arrives damaged is copied again, a few times at most; an answer without a length
    /// is refused; an older iPhone app without versions is saved by length, as before.
    #[test]
    fn b79_damaged_unbounded_and_old_answers() {
        let phone = Phone::new(2 * MB);
        phone.damage.store(1, Ordering::SeqCst);
        let mut b = Bench::start(phone.clone(), true, vec![photo_item()], stay());
        assert_eq!(b.end(), (Ok(()), 0, true));
        assert_eq!(b.saved("IMG_1.HEIC"), *phone.data.lock().unwrap());
        phone.damage.store(100, Ordering::SeqCst);
        let mut b = Bench::start(phone.clone(), true, vec![photo_item()], stay());
        let (end, ..) = b.end();
        assert!(matches!(&end, Err(Halt::Failed(502, why)) if why.contains("damaged")), "{end:?}");
        assert!(b.files().is_empty());

        let phone = Phone::new(MB);
        phone.no_length.store(true, Ordering::SeqCst);
        let mut b = Bench::start(phone, true, vec![file_item("a.bin")], stay());
        assert!(matches!(b.end().0, Err(Halt::Failed(502, _))));
        assert!(b.files().is_empty());

        let phone = Phone::new(MB);
        phone.no_version.store(true, Ordering::SeqCst);
        let mut b = Bench::start(phone.clone(), true, vec![file_item("a.bin")], stay());
        assert_eq!(b.end(), (Ok(()), 0, false));
        assert_eq!(b.saved("a.bin"), *phone.data.lock().unwrap());
    }

    /// NX079-04: Cancel in a batch keeps what was saved and removes the item in progress; the end of the access
    /// (a revoked pairing, a locked window) stops it the same way.
    #[test]
    fn b79_a_batch_that_stops_keeps_what_was_saved() {
        for how in 0..3 {
            let phone = Phone::new(6 * MB);
            phone.pace(20);
            let mut b = Bench::start(phone.clone(), true, vec![file_item("one.bin"), file_item("two.bin"), file_item("three.bin")], stay());
            let end = Instant::now() + Duration::from_secs(10);
            while b.save.lock().saved < 1 { assert!(Instant::now() < end); thread::sleep(Duration::from_millis(1)); }
            match how {
                0 => assert_eq!(b.save.cancel("iphone", &"c".repeat(32)), Asked::Taken),
                1 => b.world.ended.store(true, Ordering::SeqCst),
                _ => b.world.locked.store(true, Ordering::SeqCst),
            }
            let (end, ..) = b.end();
            assert_eq!(end, Err(if how == 0 { Halt::Cancelled } else { Halt::Ended }));
            let saved = b.save.lock().saved;
            assert!((1..3).contains(&saved));
            assert_eq!(b.files().len(), saved, "{:?}", b.files());
            assert!(b.files().iter().all(|n| n.ends_with(".bin")));
        }
    }
}
