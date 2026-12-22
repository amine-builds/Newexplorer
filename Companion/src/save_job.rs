//! Build 79 (NX079-02, 04, 06): one Save to PC and who decides what happens to it.
//!
//! The copy itself runs in usb_bridge.rs. Cancel (from the Companion window or from the iPhone), Pause, Resume
//! and the publishing of a finished file all go through this one object under one lock, so two of them can
//! never both win: a cancelled file is never published, and a Cancel that comes when the last file is being
//! given its name is answered "too late".
//!
//! | State                             | Cancel                        | Pause              |
//! | --------------------------------- | ----------------------------- | ------------------ |
//! | preparing, copying, reconnecting  | taken                         | taken              |
//! | switching (to the cable)          | taken                         | when it has ended  |
//! | pausing, paused                   | taken                         | -                  |
//! | finishing, verifying              | taken                         | refused            |
//! | publishing                        | too late for this file        | refused            |

use std::sync::{Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use crate::protocol::json_escape;

/// What an iPhone app offers that knows Build 79's state words and answers reports with its own Cancel.
pub(crate) const SAVE_CONTROL: &str = "save-control-v1";

/// Why a save stands still. Fixed words: the window and the iPhone turn them into sentences.
pub(crate) mod why {
    /// Someone pressed Pause.
    pub const ASKED: &str = "asked";
    /// The iPhone can't be reached; what was copied is kept.
    pub const AWAY: &str = "away";
    /// The item isn't the one that was being copied any more, or can't go on from the middle: it can only
    /// start again.
    pub const CHANGED: &str = "changed";
    /// Every byte is here, but the iPhone couldn't be asked whether they are right.
    pub const CHECK: &str = "check";
    /// The iPhone refused: its PIN or its access changed.
    pub const DENIED: &str = "denied";
    /// NewExplorer was started again on the iPhone, so its ids for files are new.
    pub const RESTARTED: &str = "restarted";
    /// This PC couldn't write the copy (the drive may be full).
    pub const DISK: &str = "disk";
    /// Another program holds the copy, so it can't be read again or given its name.
    pub const BUSY: &str = "busy";
}

/// What a control is answered.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Asked {
    Taken,
    /// The last file is already being given its name.
    TooLate,
    /// Not in this state.
    NotNow,
    /// The job is over (or another one).
    Over,
}

/// What the worker does next at a safe point.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Step {
    Go,
    Pause,
    Cancel,
}

/// How a pause ended.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Woken {
    Resume,
    /// Start this item again from its first byte.
    Again,
    Cancel,
}

/// What a Save to PC shows: the window reads `json`, the iPhone gets `report_target`.
/// Only explicit Save to PC jobs enter this meter; preview and range reads do not.
pub(crate) struct SaveProgress {
    pub id: String,
    pub started_ms: u64,
    pub attempt: u32,
    pub report: u64,
    pub name: String,
    pub index: usize,
    pub count: usize,
    pub bytes: u64,
    pub total: Option<u64>,
    pub item_start: Instant,
    /// Build 75 (NX075-08): bytes already there when the speed was last measured from zero.
    pub rate_base: u64,
    pub state: &'static str,
    pub cancel: bool,
    /// Items kept so far.
    pub saved: usize,
    /// Pause was asked for and the worker hasn't gone on yet.
    pause: bool,
    /// A Pause that came while a file was being finished holds before the next one.
    pause_next: bool,
    /// Resume (or Start again) was pressed.
    woken: Option<Woken>,
    /// Why it is paused (see `why`); empty while it runs.
    pub reason: &'static str,
    /// Who cancelled it: `pc` or `iphone`.
    pub cancel_by: &'static str,
    /// The iPhone's id for its Cancel, given back in every report after it.
    cancel_id: String,
    /// The iPhone knows Build 79's words and answers with its own controls (`save-control-v1`).
    pub knows: bool,
    /// The PIN or key of the window when Resume was pressed.
    pin: Option<String>,
    pauses: u32,
    paused_at: Option<Instant>,
    paused: Duration,
}

impl SaveProgress {
    pub fn new(id: String, started_ms: u64, name: String, count: usize) -> Self {
        SaveProgress {
            id, started_ms, attempt: 0, report: 0, name, index: 1, count, bytes: 0, total: None,
            item_start: Instant::now(), rate_base: 0, state: "preparing", cancel: false, saved: 0,
            pause: false, pause_next: false, woken: None, reason: "", cancel_by: "", cancel_id: String::new(),
            knows: false, pin: None, pauses: 0, paused_at: None, paused: Duration::ZERO,
        }
    }

    /// The item starts again from its first byte.
    pub fn restart(&mut self) {
        self.attempt += 1;
        self.bytes = 0;
        self.total = None;
        self.rate_base = 0;
        self.item_start = Instant::now();
        self.state = "reconnecting";
    }

    /// Every state but the three a job can end in.
    pub fn active(&self) -> bool {
        !matches!(self.state, "done" | "cancelled" | "failed")
    }

    pub fn speed(&self) -> u64 {
        if self.state != "copying" { return 0; }
        let seconds = self.item_start.elapsed().as_secs_f64();
        if seconds < 0.25 { 0 } else { (self.bytes.saturating_sub(self.rate_base) as f64 / seconds) as u64 }
    }

    /// Build 75 (NX075-08): moves to a phase. Bytes start flowing again after "preparing" or
    /// "reconnecting", so the speed (and the time left from it) is measured afresh from that moment.
    /// Build 79 (NX079-06): once Pause was pressed it stays "pausing" until the worker stops.
    pub fn set_phase(&mut self, phase: &'static str) {
        if phase == "copying" && self.state != "copying" {
            self.item_start = Instant::now();
            self.rate_base = self.bytes;
        }
        let holding = self.pause && matches!(phase, "preparing" | "copying" | "reconnecting");
        self.state = if holding { "pausing" } else { phase };
    }

    /// Pause can be pressed now (the window shows the button for it).
    fn pausable(&self) -> bool {
        matches!(self.state, "preparing" | "copying" | "reconnecting" | "switching")
    }

    /// Why it stands still, for the person.
    fn note(&self) -> &'static str {
        if self.state != "paused" { return ""; }
        match self.reason {
            why::AWAY => "The iPhone can't be reached. Open NewExplorer on it, then press Resume.",
            why::CHANGED => "This item can't go on from the middle: it changed on the iPhone. Start it again or cancel.",
            why::CHECK => "Copied. The iPhone couldn't be asked to check it. Open NewExplorer on it, then press Check again.",
            why::DENIED => "The iPhone didn't let this PC go on. Connect it again in this window, then press Resume.",
            why::RESTARTED => "NewExplorer was started again on the iPhone. Press Resume to go on.",
            why::DISK => "This PC couldn't write the copy. Check the free space on the drive, then press Resume.",
            why::BUSY => "Another program is using the copy. Press Resume to try again.",
            _ => "",
        }
    }

    pub fn json(&self) -> String {
        format!("{{\"id\":{},\"name\":{},\"index\":{},\"count\":{},\"bytes\":{},\"total\":{},\"speed\":{},\"state\":{},\"cancel_requested\":{},\"saved\":{},\"reason\":{},\"note\":{},\"can_pause\":{}}}",
            json_escape(&self.id), json_escape(&self.name), self.index, self.count,
            self.bytes, self.total.map(|n| n.to_string()).unwrap_or_else(|| "null".into()),
            self.speed(), json_escape(self.state), self.cancel, self.saved,
            json_escape(self.reason), json_escape(self.note()), self.pausable())
    }

    /// The state as an iPhone app before Build 79 knows it: it turns down any other word, and its bar goes.
    fn old_word(&self) -> &'static str {
        match self.state {
            "switching" | "pausing" | "paused" => "copying",
            "finishing" | "publishing" => "verifying",
            other => other,
        }
    }

    pub fn report_target(&mut self) -> String {
        self.report += 1;
        let state = if self.knows { self.state } else { self.old_word() };
        let mut target = format!("/_nx_usb/transfer-status?id={}&started={}&name={}&index={}&count={}&bytes={}&total={}&speed={}&state={}&attempt={}&report={}",
            self.id, self.started_ms, crate::usb_bridge::encode_query_component(&self.name), self.index, self.count,
            self.bytes, self.total.map(|n| n.to_string()).unwrap_or_default(), self.speed(), state, self.attempt, self.report);
        if self.knows {
            // `control=1`: this PC reads the answer, so the iPhone may offer Cancel.
            target.push_str(&format!("&control=1&saved={}&reason={}&cancel={}", self.saved, self.reason, self.cancel_id));
        }
        target
    }

    /// How often it was paused and for how long in all, up to now.
    pub fn pauses(&self) -> (u32, Duration) {
        (self.pauses, self.paused + self.paused_at.map(|at| at.elapsed()).unwrap_or_default())
    }

    fn stand(&mut self, reason: &'static str) {
        self.state = "paused";
        self.reason = reason;
        self.pause = false;
        self.woken = None;
        if self.paused_at.is_none() {
            self.pauses += 1;
            self.paused_at = Some(Instant::now());
        }
    }

    fn go_on(&mut self) {
        self.reason = "";
        if let Some(at) = self.paused_at.take() { self.paused += at.elapsed(); }
    }
}

/// One Save to PC, shared by the worker, the window and the reports to the iPhone.
pub(crate) struct SaveJob {
    progress: Mutex<SaveProgress>,
    changed: Condvar,
}

impl SaveJob {
    pub fn new(progress: SaveProgress) -> Self {
        SaveJob { progress: Mutex::new(progress), changed: Condvar::new() }
    }

    pub fn lock(&self) -> MutexGuard<'_, SaveProgress> {
        self.progress.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn log(p: &SaveProgress, stage: &'static str, control: &'static str) {
        crate::nxlog::event(stage, &p.id, serde_json::json!({
            "control": control, "state": p.state, "reason": p.reason, "item": p.index, "count": p.count, "bytes": p.bytes, "saved": p.saved
        }));
    }

    // MARK: Controls

    /// Cancel, by the window (`pc`) or the iPhone (`iphone`, with its own id for this press). Asked again with
    /// the same id it changes nothing.
    pub fn cancel(&self, by: &'static str, id: &str) -> Asked {
        let mut p = self.lock();
        if !id.is_empty() {
            if p.cancel_id == id { return Asked::Taken; }
            p.cancel_id = id.to_string();
        }
        let answer = if !p.active() {
            Asked::Over
        } else if p.state == "publishing" && p.index >= p.count {
            Asked::TooLate
        } else {
            if !p.cancel { p.cancel_by = by; }
            p.cancel = true;
            Asked::Taken
        };
        Self::log(&p, match answer { Asked::Taken => "save_cancel", _ => "save_cancel_late" }, by);
        self.changed.notify_all();
        answer
    }

    pub fn pause(&self) -> Asked {
        let mut p = self.lock();
        let answer = if !p.active() {
            Asked::Over
        } else if matches!(p.state, "paused" | "pausing") {
            Asked::Taken
        } else if p.pausable() && !p.cancel {
            p.pause = true;
            if p.state != "switching" { p.state = "pausing"; }
            Asked::Taken
        } else {
            Asked::NotNow
        };
        if answer == Asked::Taken { Self::log(&p, "save_pause", "pc"); }
        self.changed.notify_all();
        answer
    }

    /// Resume, or Start again. `pin` is what the window is unlocked with now.
    pub fn resume(&self, again: bool, pin: Option<String>) -> Asked {
        let mut p = self.lock();
        let answer = if !p.active() {
            Asked::Over
        } else if p.state == "paused" {
            // An item that changed has nothing to go on with, and a finished one nothing to start again.
            if (p.reason == why::CHANGED) != again { return Asked::NotNow; }
            p.woken = Some(if again { Woken::Again } else { Woken::Resume });
            p.pin = pin.filter(|p| !p.is_empty());
            // An older Pause that was still waiting for the next item is answered by this too.
            p.pause_next = false;
            Asked::Taken
        } else if p.state == "pausing" && !again {
            p.pause = false;
            p.state = "copying";
            p.item_start = Instant::now();
            p.rate_base = p.bytes;
            Asked::Taken
        } else if !again && p.pausable() {
            p.pause = false;
            Asked::Taken
        } else {
            Asked::NotNow
        };
        if answer == Asked::Taken { Self::log(&p, "save_resume_asked", "pc"); }
        self.changed.notify_all();
        answer
    }

    // MARK: The worker

    /// What to do at a safe point.
    pub fn step(&self) -> Step {
        let p = self.lock();
        if p.cancel { Step::Cancel } else if p.pause { Step::Pause } else { Step::Go }
    }

    /// The next item begins. A Pause that came while the last one was being finished holds here.
    pub fn next_item(&self, name: String, index: usize) {
        let mut p = self.lock();
        p.name = name;
        p.index = index;
        p.attempt = 0;
        p.bytes = 0;
        p.total = None;
        p.item_start = Instant::now();
        p.rate_base = 0;
        p.pause |= std::mem::take(&mut p.pause_next);
        p.set_phase("preparing");
    }

    pub fn phase(&self, phase: &'static str) {
        let mut p = self.lock();
        if phase == "finishing" {
            // From here to the end of the file there is nothing to pause.
            p.pause_next |= std::mem::take(&mut p.pause);
        }
        p.set_phase(phase);
    }

    /// Moves to "switching" unless Cancel or Pause came first; those are never held up by an optional move.
    pub fn begin_switch(&self) -> bool {
        let mut p = self.lock();
        if p.cancel || p.pause || p.state != "copying" { return false; }
        p.state = "switching";
        true
    }

    /// The one moment a file can be kept: false when Cancel came first, and from then on Cancel is too late
    /// for this file.
    pub fn begin_publish(&self) -> bool {
        let mut p = self.lock();
        if p.cancel { return false; }
        p.state = "publishing";
        true
    }

    pub fn kept(&self) {
        self.lock().saved += 1;
    }

    /// Every item is kept.
    pub fn done(&self) {
        let mut p = self.lock();
        p.state = "done";
        p.reason = "";
        self.changed.notify_all();
    }

    /// Stands still until Resume, Start again or Cancel. `look` is called about every `every` and may end the
    /// wait itself (the check of a finished copy, once the iPhone is back).
    pub fn wait(&self, reason: &'static str, every: Duration, look: &mut dyn FnMut() -> bool) -> Woken {
        let mut p = self.lock();
        if p.cancel { return Woken::Cancel; }
        // Resume was pressed while the worker was still putting the copy down: then it never stood still.
        if reason == why::ASKED && !p.pause { return Woken::Resume; }
        p.stand(reason);
        Self::log(&p, "save_paused", "");
        let mut looked = Instant::now();
        loop {
            if p.cancel {
                p.go_on();
                return Woken::Cancel;
            }
            if let Some(how) = p.woken.take() {
                p.go_on();
                p.state = "preparing";
                return how;
            }
            if looked.elapsed() >= every {
                looked = Instant::now();
                drop(p);
                let enough = look();
                p = self.lock();
                if enough && !p.cancel && p.woken.is_none() { p.woken = Some(Woken::Resume); }
                continue;
            }
            p = self.changed.wait_timeout(p, Duration::from_millis(250)).unwrap_or_else(|e| e.into_inner()).0;
        }
    }

    /// The PIN the window was unlocked with when Resume was pressed, once.
    pub fn take_pin(&self) -> Option<String> {
        self.lock().pin.take()
    }
}

// MARK: - Trying again

/// How many times in a row a read may break without real progress.
pub(crate) const TRIES: u32 = 4;
/// Progress that makes the count start again: a copy that keeps moving is never given up.
pub(crate) const REAL_PROGRESS: u64 = 8 << 20;

/// Build 79 (NX079-02): counts the breaks of one item. Before, four breaks ended a copy however far it had
/// come, so a loose cable could throw gigabytes away.
#[derive(Debug)]
pub(crate) struct Tries {
    best: u64,
    left: u32,
    real: u64,
}

impl Tries {
    /// `real`: how many more bytes count as progress (`REAL_PROGRESS`).
    pub fn new(real: u64) -> Self {
        Tries { best: 0, left: TRIES, real }
    }

    /// A read broke with `have` bytes there. True: try again. Bytes read a second time are no progress.
    pub fn broke(&mut self, have: u64) -> bool {
        if have >= self.best.saturating_add(self.real) {
            self.best = have;
            self.left = TRIES;
        }
        self.left = self.left.saturating_sub(1);
        self.left > 0
    }
}

// MARK: - Back to the cable

/// Build 79 (NX079-02): when a copy that runs over Wi-Fi may try the cable again.
#[derive(Debug)]
pub(crate) struct CablePlan {
    /// The cable has to be there this long: a plug that is still being pushed in isn't tried.
    pub stable: Duration,
    /// Less than this isn't worth a move.
    pub worth: u64,
    /// The pause between two tries.
    pub rest: Duration,
    /// Tries for one time the cable was plugged in.
    pub tries: u32,
    /// The longest a try may hold the copy up.
    pub hold: Duration,
    /// All tries of one item together may cost this much.
    pub cost: Duration,
    seen: Option<(u32, Instant)>,
    tried: u32,
    rested: Option<Instant>,
    lost: Duration,
}

impl CablePlan {
    pub fn new() -> Self {
        CablePlan {
            stable: Duration::from_secs(3), worth: 64 << 20, rest: Duration::from_secs(30), tries: 3,
            hold: Duration::from_secs(2), cost: Duration::from_secs(10),
            seen: None, tried: 0, rested: None, lost: Duration::ZERO,
        }
    }

    /// The cable's device to try now, with `left` bytes still to copy; None for "stay on Wi-Fi".
    pub fn look(&mut self, now: Instant, cable: Option<u32>, left: u64) -> Option<u32> {
        let Some(device) = cable else {
            self.unplugged();
            return None;
        };
        let since = match self.seen {
            Some((d, at)) if d == device => at,
            _ => {
                self.seen = Some((device, now));
                self.tried = 0;
                self.rested = None;
                now
            }
        };
        let ready = now.saturating_duration_since(since) >= self.stable && left >= self.worth && self.tried < self.tries
            && self.lost < self.cost && self.rested.is_none_or(|at| now.saturating_duration_since(at) >= self.rest);
        ready.then_some(device)
    }

    /// The cable was pulled out: when it is there again, it is a new one.
    pub fn unplugged(&mut self) {
        self.seen = None;
        self.tried = 0;
        self.rested = None;
    }

    /// One try is over, however it went, and held the copy up for `took`.
    pub fn tried(&mut self, now: Instant, took: Duration) {
        self.tried += 1;
        self.rested = Some(now);
        self.lost += took;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    fn state(j: &SaveJob) -> &'static str {
        j.lock().state
    }

    fn until_paused(j: &SaveJob) {
        let end = Instant::now() + Duration::from_secs(5);
        while state(j) != "paused" {
            assert!(Instant::now() < end, "never paused");
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    fn job(count: usize) -> SaveJob {
        SaveJob::new(SaveProgress::new("a".repeat(32), 1, "film.mov".into(), count))
    }

    /// NX079-02/04: Cancel and publishing never both win. Whichever takes the lock first decides, and the
    /// other hears it.
    #[test]
    fn b79_cancel_and_publish_never_both_win() {
        for _ in 0..200 {
            let j = Arc::new(job(1));
            j.phase("copying");
            j.phase("finishing");
            let other = { let j = j.clone(); std::thread::spawn(move || j.cancel("pc", "")) };
            let published = j.begin_publish();
            let asked = other.join().unwrap();
            assert_eq!(asked, if published { Asked::TooLate } else { Asked::Taken });
            assert_eq!(j.lock().cancel, !published);
        }
        // Between two files of a batch Cancel is still taken: it keeps the file being saved and stops there.
        let j = job(3);
        j.next_item("one".into(), 1);
        assert!(j.begin_publish());
        assert_eq!(j.cancel("pc", ""), Asked::Taken);
        j.kept();
        assert_eq!(j.step(), Step::Cancel);
        assert_eq!(j.lock().saved, 1);
        // Over is over.
        let j = job(1);
        j.done();
        assert_eq!((j.cancel("pc", ""), j.pause(), j.resume(false, None)), (Asked::Over, Asked::Over, Asked::Over));
    }

    /// NX079-04: the iPhone's Cancel is taken once per press, and every report after it names the press.
    #[test]
    fn b79_the_iphones_cancel_is_taken_once_and_given_back() {
        let j = job(2);
        j.lock().knows = true;
        assert!(j.lock().report_target().contains("&control=1&saved=0&reason=&cancel="));
        assert_eq!(j.cancel("iphone", "press1"), Asked::Taken);
        assert_eq!(j.cancel("iphone", "press1"), Asked::Taken, "the same press again");
        assert_eq!(j.lock().cancel_by, "iphone");
        assert_eq!(j.step(), Step::Cancel);
        assert!(j.lock().report_target().ends_with("&cancel=press1"));
        // Too late is told the same way: the last report says done and names the press.
        let j = job(1);
        j.lock().knows = true;
        assert!(j.begin_publish());
        assert_eq!(j.cancel("iphone", "press2"), Asked::TooLate);
        j.kept();
        j.done();
        let last = j.lock().report_target();
        assert!(last.contains("&state=done") && last.ends_with("&saved=1&reason=&cancel=press2"), "{last}");
    }

    /// NX079-06: Pause shows "pausing" until the worker stands still, is refused while a file is finished
    /// (and then holds before the next one), and Resume measures the speed afresh.
    #[test]
    fn b79_pause_and_resume_a_save() {
        let j = Arc::new(job(2));
        j.phase("copying");
        assert!(j.lock().json().contains("\"can_pause\":true"));
        assert_eq!(j.pause(), Asked::Taken);
        assert_eq!(state(&j), "pausing");
        j.phase("reconnecting");
        assert_eq!((state(&j), j.step()), ("pausing", Step::Pause));
        j.lock().bytes = 50;
        let worker = { let j = j.clone(); std::thread::spawn(move || j.wait(why::ASKED, Duration::from_secs(60), &mut || false)) };
        until_paused(&j);
        assert_eq!(j.pause(), Asked::Taken, "already paused");
        assert_eq!(j.resume(true, None), Asked::NotNow, "nothing changed, so there is nothing to start again");
        std::thread::sleep(Duration::from_millis(20));
        assert_eq!(j.resume(false, Some("1234".into())), Asked::Taken);
        assert_eq!(worker.join().unwrap(), Woken::Resume);
        assert_eq!(j.take_pin().as_deref(), Some("1234"));
        assert_eq!(j.take_pin(), None);
        j.phase("copying");
        assert_eq!(j.lock().rate_base, 50);
        assert_eq!(j.step(), Step::Go);
        let (times, long) = j.lock().pauses();
        assert!(times == 1 && long >= Duration::from_millis(20));

        // Resume pressed before the worker came to a stand: it goes on, and it was no pause.
        assert_eq!((j.pause(), j.step()), (Asked::Taken, Step::Pause));
        assert_eq!(j.resume(false, None), Asked::Taken);
        assert_eq!(j.wait(why::ASKED, Duration::from_secs(60), &mut || false), Woken::Resume);
        assert_eq!((state(&j), j.lock().pauses().0), ("copying", 1));
        // The same during a move to the cable, which shows "switching" to its end.
        assert!(j.begin_switch());
        assert_eq!((j.pause(), state(&j), j.step()), (Asked::Taken, "switching", Step::Pause));
        assert_eq!((j.resume(false, None), j.step()), (Asked::Taken, Step::Go));
        j.phase("copying");

        // Finishing: refused. Asked right before it, it holds before the next item.
        assert_eq!(j.pause(), Asked::Taken);
        j.phase("finishing");
        assert_eq!((j.step(), j.pause(), state(&j)), (Step::Go, Asked::NotNow, "finishing"));
        j.next_item("two".into(), 2);
        assert_eq!((j.step(), state(&j)), (Step::Pause, "pausing"));

        // An item that changed only starts again.
        let worker = { let j = j.clone(); std::thread::spawn(move || j.wait(why::CHANGED, Duration::from_secs(60), &mut || false)) };
        until_paused(&j);
        assert_eq!(j.resume(false, None), Asked::NotNow);
        assert_eq!(j.resume(true, None), Asked::Taken);
        assert_eq!(worker.join().unwrap(), Woken::Again);
        // A Pause from before "Start again" is answered by it: the next item isn't held.
        assert_eq!(j.pause(), Asked::Taken);
        j.phase("finishing");
        let worker = { let j = j.clone(); std::thread::spawn(move || j.wait(why::CHANGED, Duration::from_secs(60), &mut || false)) };
        until_paused(&j);
        assert_eq!(j.resume(true, None), Asked::Taken);
        assert_eq!(worker.join().unwrap(), Woken::Again);
        j.next_item("three".into(), 2);
        assert_eq!((j.step(), state(&j)), (Step::Go, "preparing"));
        // Cancel gets a paused save out.
        assert_eq!(j.pause(), Asked::Taken);
        let worker = { let j = j.clone(); std::thread::spawn(move || j.wait(why::ASKED, Duration::from_secs(60), &mut || false)) };
        until_paused(&j);
        assert_eq!(j.cancel("pc", ""), Asked::Taken);
        assert_eq!(worker.join().unwrap(), Woken::Cancel);
    }

    /// NX079-04: an iPhone app before Build 79 only hears words it knows; a newer one hears them all.
    #[test]
    fn b79_new_words_go_only_to_an_iphone_that_knows_them() {
        let known = ["preparing", "copying", "reconnecting", "verifying", "done", "cancelled", "failed"];
        for word in ["preparing", "copying", "reconnecting", "switching", "pausing", "paused", "finishing", "verifying", "publishing", "done", "cancelled", "failed"] {
            let mut p = SaveProgress::new("a".into(), 1, "f".into(), 1);
            p.state = word;
            let old = p.report_target();
            let said = old.split("&state=").nth(1).unwrap().split('&').next().unwrap();
            assert!(known.contains(&said), "{word} went out as {said}");
            assert!(!old.contains("control="));
            p.knows = true;
            assert!(p.report_target().contains(&format!("&state={word}&")));
        }
    }

    /// NX079-04: the iPhone app refuses a report with a word it doesn't know, and its bar would go away while the save
    /// runs on. Every word this side can send is in its list, and it offers the feature this side looks for.
    #[test]
    fn b79_the_iphone_knows_every_word_a_save_sends() {
        let phone = std::fs::read_to_string(concat!(env!("CARGO_MANIFEST_DIR"), "/../App/PCTransferReports.swift")).unwrap();
        let list = |name: &str| -> Vec<String> {
            let part = phone.split(&format!("static let {name}: Set<String> = [")).nth(1).and_then(|t| t.split(']').next()).expect(name);
            part.lines().map(|l| l.split("//").next().unwrap_or("")).collect::<String>()
                .split(',').map(|w| w.trim().trim_matches('"').to_string()).filter(|w| !w.is_empty()).collect()
        };
        let (running, ended, reasons) = (list("runningStates"), list("finalStates"), list("reasons"));
        for state in ["preparing", "copying", "reconnecting", "switching", "pausing", "finishing", "verifying", "publishing"] {
            assert!(running.iter().any(|w| w == state), "{state}");
        }
        assert!(phone.contains(r#"state == "paused""#));
        for state in ["done", "failed", "cancelled"] { assert!(ended.iter().any(|w| w == state), "{state}"); }
        for reason in [why::ASKED, why::AWAY, why::CHANGED, why::CHECK, why::DENIED, why::RESTARTED, why::DISK, why::BUSY] {
            assert!(reasons.iter().any(|w| w == reason), "{reason}");
        }
        assert!(phone.contains(&format!("static let feature = \"{}\"", SAVE_CONTROL)));
    }

    /// NX079-02: only breaks in a row without real progress count; bytes read again are no progress.
    #[test]
    fn b79_a_copy_that_keeps_moving_is_never_given_up() {
        let mut t = Tries::new(REAL_PROGRESS);
        assert_eq!([t.broke(0), t.broke(0), t.broke(0), t.broke(0)], [true, true, true, false], "Build 78's four tries");
        let mut t = Tries::new(REAL_PROGRESS);
        for n in 1..=200u64 { assert!(t.broke(n * REAL_PROGRESS), "break {n}"); }
        // Restarting from zero and getting to the same place each time is no progress.
        let mut t = Tries::new(REAL_PROGRESS);
        assert!(t.broke(3 * REAL_PROGRESS));
        assert_eq!([t.broke(3 * REAL_PROGRESS), t.broke(3 * REAL_PROGRESS), t.broke(2 * REAL_PROGRESS)], [true, true, false]);
    }

    /// NX079-02: the cable is tried only when it is steady and worth it, with a rest between tries, at most
    /// three times for one plug and never for more than ten seconds in all.
    #[test]
    fn b79_the_cable_is_tried_with_care() {
        let t0 = Instant::now();
        let at = |s: u64| t0 + Duration::from_secs(s);
        let much = 1u64 << 30;
        let mut plan = CablePlan::new();
        assert_eq!(plan.look(at(0), None, much), None);
        assert_eq!(plan.look(at(1), Some(7), much), None, "just plugged in");
        assert_eq!(plan.look(at(3), Some(7), much), None);
        assert_eq!(plan.look(at(4), Some(7), (64 << 20) - 1), None, "not worth it");
        assert_eq!(plan.look(at(4), Some(7), much), Some(7));
        plan.tried(at(5), Duration::from_secs(1));
        assert_eq!(plan.look(at(20), Some(7), much), None, "resting");
        assert_eq!(plan.look(at(35), Some(7), much), Some(7));
        plan.tried(at(36), Duration::from_secs(1));
        assert_eq!(plan.look(at(66), Some(7), much), Some(7));
        plan.tried(at(67), Duration::from_secs(1));
        assert_eq!(plan.look(at(500), Some(7), much), None, "three tries for one plug");
        // Out and in again: new tries, after it is steady again.
        assert_eq!(plan.look(at(501), None, much), None);
        assert_eq!(plan.look(at(502), Some(8), much), None);
        assert_eq!(plan.look(at(505), Some(8), much), Some(8));
        plan.tried(at(506), Duration::from_secs(8));
        assert_eq!(plan.look(at(900), Some(8), much), None, "ten seconds lost in all");
    }
}
