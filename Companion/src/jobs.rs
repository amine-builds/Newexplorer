//! Background jobs started from the Companion window: copies and moves on this PC, ZIPs, extracts,
//! sending PC files to the iPhone and ZIPs of iPhone items. The window polls `/_nx_ui/jobs` and only
//! plays a "done" sound once a job here says it finished.
//!
//! Build 79 (NX079-06): Pause is shown as "pausing" until nothing runs any more and only then as "paused":
//! the worker waits at a safe point and every request it had out is answered.

use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use crate::crypto::generate_hex_id;
use crate::protocol::json_escape;

/// A name clash the job is waiting on: the window asks Keep both, Skip, Replace or Stop.
#[derive(Clone, Debug)]
pub struct Conflict {
    pub name: String,
    pub dest_dir: String,
    pub is_dir: bool,
    /// Build 87: what is there is a folder.
    pub dst_is_dir: bool,
    pub src_size: u64,
    pub dst_size: u64,
    /// 0: not known, the window leaves it out.
    pub src_mtime: f64,
    pub dst_mtime: f64,
    /// Build 87: why Replace isn't offered for this one. Empty: it is.
    pub no_replace: &'static str,
}

impl Conflict {
    /// Build 87: a file and a folder never replace one another, and nothing replaces a link. Empty: both are files.
    pub fn no_replace(is_dir: bool, there_is_dir: bool, there_is_file: bool) -> &'static str {
        match (is_dir, there_is_dir, there_is_file) {
            (false, _, true) => "",
            (false, true, _) => "A folder with this name is there, so a file can't replace it.",
            (true, _, true) => "A file with this name is there, so a folder can't replace it.",
            _ => "What is there can't be replaced.",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Choice {
    Replace,
    KeepBoth,
    Skip,
}

/// Why a job stopped early.
#[derive(Debug)]
pub enum Stop {
    Cancelled,
}

/// Build 79 (NX079-06): whether the window may pause a job and when that takes effect.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Pause {
    /// At the next safe point, also in the middle of a file.
    Now,
    /// After the file being copied, which goes out in one request that can't be stopped and gone on with.
    AfterItem,
    /// Not offered: the job would break while it waits, or its time is being measured.
    No,
}

struct Info {
    kind: &'static str,
    label: String,
    name: String,
    index: usize,
    count: usize,
    bytes: u64,
    total: u64,
    state: &'static str, // running | pausing | paused | conflict | done | failed | cancelled
    error: String,
    result: String,
    conflict: Option<Conflict>,
    /// With "Do this for all" or not.
    answer: Option<(Choice, bool)>,
    answer_all: Option<Choice>,
    cancel: bool,
    pause: bool,
    /// Build 79 (NX079-06): what Pause does, the workers waiting for Resume, the requests still out, and
    /// how often and how long the job was paused.
    mode: Pause,
    waiting: usize,
    flying: usize,
    pauses: u32,
    paused_at: Option<Instant>,
    paused: Duration,
    started: Instant,
    finished: Option<Instant>,
    logged: Instant,
    speed: u64,
    rate_at: Instant,
    rate_bytes: u64,
    seen: bool,
}

pub struct Job {
    pub id: String,
    info: Mutex<Info>,
    cv: Condvar,
}

impl Job {
    fn trace(&self, stage: &'static str, i: &Info) {
        crate::nxlog::event(stage,&self.id,serde_json::json!({
            "kind": i.kind, "item":i.index, "count":i.count, "bytes":i.bytes, "total":i.total,
            "elapsed_ms":i.started.elapsed().as_millis() as u64, "cancel_requested":i.cancel
        }));
    }
    /// Waits while paused; fails once the job was cancelled.
    pub fn checkpoint(&self) -> Result<(), Stop> {
        let mut i = self.info.lock().unwrap();
        if i.pause && !i.cancel {
            i.waiting += 1;
            while i.pause && !i.cancel {
                self.settle(&mut i);
                i = self.cv.wait_timeout(i, Duration::from_millis(500)).unwrap().0;
            }
            i.waiting -= 1;
            self.settle(&mut i);
        }
        if i.cancel { Err(Stop::Cancelled) } else { Ok(()) }
    }

    /// Build 79 (NX079-06): `checkpoint` for a worker with something to put down first: `aside` hears true
    /// before it waits and false after, outside the job's lock.
    pub fn checkpoint_aside(&self, aside: &mut dyn FnMut(bool)) -> Result<(), Stop> {
        loop {
            {
                let i = self.info.lock().unwrap();
                if i.cancel {
                    return Err(Stop::Cancelled);
                }
                if !i.pause {
                    return Ok(());
                }
            }
            aside(true);
            let waited = self.checkpoint();
            aside(false);
            waited?;
        }
    }

    /// Build 79 (NX079-06): the word for what the job does now. "Paused" only when a worker waits at a safe
    /// point and no request is out; until then it is "pausing". Going on starts the speed afresh.
    fn settle(&self, i: &mut Info) {
        if i.finished.is_some() || i.state == "conflict" {
            return;
        }
        let word = if !i.pause { "running" } else if i.waiting > 0 && i.flying == 0 { "paused" } else { "pausing" };
        if word == i.state {
            return;
        }
        if i.state == "paused" {
            if let Some(at) = i.paused_at.take() {
                i.paused += at.elapsed();
            }
            i.speed = 0;
            i.rate_at = Instant::now();
            i.rate_bytes = i.bytes;
        }
        i.state = word;
        if word == "paused" {
            i.pauses += 1;
            i.paused_at = Some(Instant::now());
            self.trace("paused", i);
        }
    }

    /// Build 79 (NX079-06): says what Pause does for this job. Asked for a job that can't pause any more, it
    /// goes on.
    pub fn set_pause(&self, mode: Pause) {
        let mut i = self.info.lock().unwrap();
        i.mode = mode;
        if mode == Pause::No && i.pause {
            i.pause = false;
            self.settle(&mut i);
            drop(i);
            self.cv.notify_all();
        }
    }

    /// Build 79 (NX079-06): how often the job was paused and for how long in all, up to now.
    pub fn pauses(&self) -> (u32, Duration) {
        let i = self.info.lock().unwrap();
        (i.pauses, i.paused + i.paused_at.map(|at| at.elapsed()).unwrap_or_default())
    }

    pub fn cancelled(&self) -> bool {
        self.info.lock().unwrap().cancel
    }

    pub fn set_item(&self, name: &str, index: usize) {
        let mut i = self.info.lock().unwrap();
        i.name = name.to_string();
        i.index = index;
    }

    pub fn set_totals(&self, count: usize, total: u64) {
        let mut i = self.info.lock().unwrap();
        i.count = count;
        i.total = total;
        self.trace("planned",&i);
    }

    pub fn add_total(&self, more: u64) {
        self.info.lock().unwrap().total += more;
    }

    pub fn add_bytes(&self, n: u64) {
        let mut i = self.info.lock().unwrap();
        i.bytes += n;
        if i.logged.elapsed() >= Duration::from_secs(5) {
            i.logged=Instant::now();
            self.trace("progress",&i);
        }
        let dt = i.rate_at.elapsed();
        if dt >= Duration::from_millis(700) {
            let moved = i.bytes.saturating_sub(i.rate_bytes);
            let now_speed = (moved as f64 / dt.as_secs_f64()) as u64;
            i.speed = if i.speed == 0 { now_speed } else { (i.speed * 2 + now_speed) / 3 };
            i.rate_at = Instant::now();
            i.rate_bytes = i.bytes;
        }
    }

    /// Build 79 (NX079-06): `n` bytes counted before go out again, because the other side dropped them.
    pub fn take_back(&self, n: u64) {
        let mut i = self.info.lock().unwrap();
        i.bytes = i.bytes.saturating_sub(n);
        i.speed = 0;
        i.rate_at = Instant::now();
        i.rate_bytes = i.bytes;
    }

    /// Build 79 (NX079-06): whether the job sends to the iPhone, which has to be there for Resume.
    pub fn sends_to_iphone(&self) -> bool {
        self.info.lock().unwrap().kind == "upload"
    }

    /// The answer that was given "for all".
    pub fn for_all(&self) -> Option<Choice> { self.info.lock().unwrap().answer_all }

    /// Asks the window what to do about a clash and waits for the answer. The second one: it was given for all just now.
    ///
    /// Build 87: "Replace" for all was said about what was there then. `known`: this file was, and it is as it was. For any other one it is
    /// asked again, and for something that can't be replaced too.
    pub fn ask(&self, conflict: Conflict, known: bool) -> Result<(Choice, bool), Stop> {
        let mut i = self.info.lock().unwrap();
        if let Some(all) = i.answer_all.filter(|all| *all != Choice::Replace || known && conflict.no_replace.is_empty()) {
            return Ok((all, false));
        }
        i.answer = None;
        i.conflict = Some(conflict);
        i.state = "conflict";
        self.trace("conflict",&i);
        loop {
            if i.cancel {
                i.conflict = None;
                return Err(Stop::Cancelled);
            }
            if let Some(answer) = i.answer.take() {
                i.conflict = None;
                i.state = if i.pause { "pausing" } else { "running" };
                i.rate_at = Instant::now();
                i.rate_bytes = i.bytes;
                return Ok(answer);
            }
            i = self.cv.wait_timeout(i, Duration::from_millis(500)).unwrap().0;
        }
    }

    pub fn finish_ok(&self, result_json: String) {
        let mut i = self.info.lock().unwrap();
        i.state = "done";
        i.result = result_json;
        i.finished = Some(Instant::now());
        self.trace(i.state,&i);
    }

    pub fn finish_err(&self, error: &str) {
        let mut i = self.info.lock().unwrap();
        if i.cancel {
            i.state = "cancelled";
        } else {
            i.state = "failed";
            i.error = error.to_string();
        }
        i.finished = Some(Instant::now());
        self.trace(i.state,&i);
    }

    pub fn finish_cancelled(&self) {
        let mut i = self.info.lock().unwrap();
        i.state = "cancelled";
        i.finished = Some(Instant::now());
        self.trace(i.state,&i);
    }

    pub fn is_active(&self) -> bool {
        self.info.lock().unwrap().finished.is_none()
    }

    fn json(&self) -> String {
        let i = self.info.lock().unwrap();
        let conflict = match &i.conflict {
            Some(c) => format!(
                "{{\"name\":{},\"dest_dir\":{},\"is_dir\":{},\"dst_is_dir\":{},\"src_size\":{},\"dst_size\":{},\"src_mtime\":{},\"dst_mtime\":{},\"no_replace\":{}}}",
                json_escape(&c.name),
                json_escape(&c.dest_dir),
                c.is_dir,
                c.dst_is_dir,
                c.src_size,
                c.dst_size,
                c.src_mtime,
                c.dst_mtime,
                if c.no_replace.is_empty() { "null".into() } else { json_escape(c.no_replace) }
            ),
            None => "null".into(),
        };
        format!(
            "{{\"id\":{},\"kind\":{},\"label\":{},\"name\":{},\"index\":{},\"count\":{},\"bytes\":{},\"total\":{},\"speed\":{},\"state\":{},\"pause\":{},\"error\":{},\"result\":{},\"conflict\":{},\"elapsed_ms\":{}}}",
            json_escape(&self.id),
            json_escape(i.kind),
            json_escape(&i.label),
            json_escape(&i.name),
            i.index,
            i.count,
            i.bytes,
            i.total,
            if i.state == "running" { i.speed } else { 0 },
            json_escape(i.state),
            json_escape(match i.mode { Pause::Now => "now", Pause::AfterItem => "item", Pause::No => "no" }),
            json_escape(&i.error),
            if i.result.is_empty() { "null".to_string() } else { i.result.clone() },
            conflict,
            i.finished.unwrap_or_else(Instant::now).duration_since(i.started).as_millis()
        )
    }
}

/// Build 79 (NX079-06): what stands before every request of a copy made of many requests at once, so none
/// starts while the job is paused.
pub trait Gate: Sync {
    /// Returns once the job may go on, with a ticket that counts one request as out until it is dropped.
    /// None: the job was cancelled. `aside` hears true before it has to wait and false after, so memory held
    /// for the request can be lent to other copies meanwhile.
    fn enter(&self, aside: &mut dyn FnMut(bool)) -> Option<Ticket<'_>>;
}

/// One request that is out; the job isn't paused before every ticket is back.
pub struct Ticket<'a>(Option<&'a Job>);

impl Drop for Ticket<'_> {
    fn drop(&mut self) {
        let Some(job) = self.0 else { return };
        let mut i = job.info.lock().unwrap();
        i.flying -= 1;
        job.settle(&mut i);
    }
}

impl Gate for Job {
    fn enter(&self, aside: &mut dyn FnMut(bool)) -> Option<Ticket<'_>> {
        loop {
            // Outside the lock: the memory budget asks this job whether it was cancelled.
            self.checkpoint_aside(aside).ok()?;
            let mut i = self.info.lock().unwrap();
            if i.cancel {
                return None;
            }
            // Pause may have been pressed in between: then it waits again.
            if !i.pause {
                i.flying += 1;
                return Some(Ticket(Some(self)));
            }
        }
    }
}

/// A gate that never closes, for tests of the copy itself.
#[cfg(test)]
pub struct OpenGate;

#[cfg(test)]
impl Gate for OpenGate {
    fn enter(&self, _: &mut dyn FnMut(bool)) -> Option<Ticket<'_>> {
        Some(Ticket(None))
    }
}

/// Every job of this engine run. Finished jobs stay listed for a while so the window sees how they ended.
#[derive(Default)]
pub struct Jobs {
    list: Mutex<Vec<Arc<Job>>>,
}

pub type SharedJobs = Arc<Jobs>;

impl Jobs {
    pub fn start(&self, kind: &'static str, label: &str) -> Arc<Job> {
        let now = Instant::now();
        let job = Arc::new(Job {
            id: generate_hex_id().unwrap_or_else(|_| format!("{:x}", now.elapsed().as_nanos())),
            info: Mutex::new(Info {
                kind,
                label: label.to_string(),
                name: String::new(),
                index: 0,
                count: 0,
                bytes: 0,
                total: 0,
                state: "running",
                error: String::new(),
                result: String::new(),
                conflict: None,
                answer: None,
                answer_all: None,
                cancel: false,
                pause: false,
                mode: Pause::Now,
                waiting: 0,
                flying: 0,
                pauses: 0,
                paused_at: None,
                paused: Duration::ZERO,
                started: now,
                finished: None,
                logged: now,
                speed: 0,
                rate_at: now,
                rate_bytes: 0,
                seen: false,
            }),
            cv: Condvar::new(),
        });
        let mut list = self.list.lock().unwrap();
        // Keep finished jobs for ten minutes, and at most 40 in all.
        list.retain(|j| {
            let i = j.info.lock().unwrap();
            i.finished.map(|f| f.elapsed() < Duration::from_secs(600)).unwrap_or(true)
        });
        while list.len() >= 40 {
            if let Some(pos) = list.iter().position(|j| !j.is_active()) {
                list.remove(pos);
            } else {
                break;
            }
        }
        job.trace("start",&job.info.lock().unwrap());
        list.push(job.clone());
        job
    }

    pub fn get(&self, id: &str) -> Option<Arc<Job>> {
        self.list.lock().unwrap().iter().find(|j| j.id == id).cloned()
    }

    pub fn json(&self) -> String {
        let list = self.list.lock().unwrap();
        let parts: Vec<String> = list
            .iter()
            .filter(|j| !j.info.lock().unwrap().seen || j.is_active())
            .map(|j| j.json())
            .collect();
        format!("{{\"jobs\":[{}]}}", parts.join(","))
    }

    /// pause | resume | cancel | dismiss
    pub fn control(&self, id: &str, action: &str) -> bool {
        let Some(job) = self.get(id) else { return false };
        let mut i = job.info.lock().unwrap();
        match action {
            "pause" if i.finished.is_none() && i.mode != Pause::No => i.pause = true,
            "resume" if i.finished.is_none() => i.pause = false,
            "cancel" if i.finished.is_none() => {
                i.cancel = true;
                i.pause = false;
            }
            "dismiss" if i.finished.is_some() => i.seen = true,
            _ => return false,
        }
        job.trace(match action { "pause"=>"pause","resume"=>"resume","cancel"=>"cancel_requested",_=>"dismiss" },&i);
        job.settle(&mut i);
        drop(i);
        job.cv.notify_all();
        true
    }

    pub fn answer(&self, id: &str, choice: Choice, all: bool) -> bool {
        let Some(job) = self.get(id) else { return false };
        let mut i = job.info.lock().unwrap();
        let Some(asked) = &i.conflict else { return false };
        if choice == Choice::Replace && !asked.no_replace.is_empty() {
            return false;
        }
        i.answer = Some((choice, all));
        // The question closes at once, so the window never shows it twice.
        i.conflict = None;
        i.state = if i.pause { "pausing" } else { "running" };
        if all {
            i.answer_all = Some(choice);
        }
        drop(i);
        job.cv.notify_all();
        true
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn conflict_answer_and_cancel_reach_the_job() {
        let jobs: SharedJobs = Arc::new(Jobs::default());
        let job = jobs.start("copy", "Copying");
        let id = job.id.clone();
        let worker = {
            let job = job.clone();
            std::thread::spawn(move || {
                let c = Conflict { name: "a".into(), dest_dir: "/".into(), is_dir: false, dst_is_dir: false, src_size: 1, dst_size: 2, src_mtime: 0.0, dst_mtime: 0.0, no_replace: "" };
                let first = job.ask(c.clone(), false).unwrap();
                let second = job.ask(c, false).unwrap(); // "for all" answers the next clash by itself
                (first, second)
            })
        };
        for _ in 0..100 {
            if jobs.json().contains("\"conflict\":{") { break; }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(jobs.answer(&id, Choice::KeepBoth, true));
        assert_eq!(worker.join().unwrap(), ((Choice::KeepBoth, true), (Choice::KeepBoth, false)));
        assert!(jobs.control(&id, "cancel"));
        assert!(job.checkpoint().is_err());
        job.finish_err("x");
        assert!(jobs.json().contains("\"state\":\"cancelled\""));
        assert!(jobs.control(&id, "dismiss"));
        assert!(!jobs.json().contains(&id));
    }

    /// Build 87: "Replace" for all counts for what was there. Anything else is asked again.
    #[test]
    fn b87_replace_for_all_is_asked_again_for_what_was_not_there() {
        let jobs: SharedJobs = Arc::new(Jobs::default());
        let job = jobs.start("copy", "Copying");
        let clash = |no_replace| Conflict { name: "a".into(), dest_dir: "/".into(), is_dir: false, dst_is_dir: false, src_size: 1, dst_size: 2, src_mtime: 0.0, dst_mtime: 0.0, no_replace };
        let asked = |no_replace: &'static str, known: bool, choice: Choice, all: bool| {
            let worker = { let job = job.clone(); std::thread::spawn(move || job.ask(clash(no_replace), known).unwrap()) };
            for _ in 0..100 {
                if worker.is_finished() || jobs.json().contains("\"conflict\":{") { break; }
                std::thread::sleep(Duration::from_millis(5));
            }
            (jobs.answer(&job.id, choice, all), worker.join().unwrap())
        };
        assert_eq!(asked("", true, Choice::Replace, true), (true, (Choice::Replace, true)));
        assert_eq!(job.for_all(), Some(Choice::Replace));
        assert_eq!(asked("", true, Choice::Skip, false), (false, (Choice::Replace, false)), "it was there, so nothing is asked");
        assert_eq!(asked("", false, Choice::Skip, false), (true, (Choice::Skip, false)));
        assert_eq!(asked("a folder", true, Choice::KeepBoth, true), (true, (Choice::KeepBoth, true)));
        assert_eq!(asked("", false, Choice::Replace, false), (false, (Choice::KeepBoth, false)), "the other answers count for everything");
    }

    fn state(jobs: &Jobs) -> String {
        let v: serde_json::Value = serde_json::from_str(&jobs.json()).unwrap();
        v["jobs"][0]["state"].as_str().unwrap().to_string()
    }

    fn wait_for(jobs: &Jobs, word: &str) {
        let end = Instant::now() + Duration::from_secs(5);
        while state(jobs) != word {
            assert!(Instant::now() < end, "never {word}: {}", state(jobs));
            std::thread::sleep(Duration::from_millis(2));
        }
    }

    /// NX079-06: a job is "pausing" while a request is out and "paused" only once none is; nothing new gets
    /// through the gate until Resume, and the time it stood still is known.
    #[test]
    fn b79_paused_is_said_only_when_nothing_is_out() {
        let jobs: SharedJobs = Arc::new(Jobs::default());
        let job = jobs.start("upload", "Sending");
        let first = job.enter(&mut |_| {}).unwrap();
        let second = job.enter(&mut |_| {}).unwrap();
        assert!(jobs.control(&job.id, "pause"));
        assert_eq!(state(&jobs), "pausing");
        let aside = Arc::new(Mutex::new(Vec::new()));
        let third = {
            let (job, aside) = (job.clone(), aside.clone());
            std::thread::spawn(move || job.enter(&mut |a| aside.lock().unwrap().push(a)).is_some())
        };
        while aside.lock().unwrap().is_empty() { std::thread::sleep(Duration::from_millis(2)); }
        std::thread::sleep(Duration::from_millis(50));
        assert_eq!(state(&jobs), "pausing", "two requests are still out");
        drop(first);
        assert_eq!(state(&jobs), "pausing");
        drop(second);
        wait_for(&jobs, "paused");
        assert!(!third.is_finished());
        std::thread::sleep(Duration::from_millis(30));
        assert!(jobs.control(&job.id, "resume"));
        assert!(third.join().unwrap());
        assert_eq!(*aside.lock().unwrap(), [true, false]);
        assert_eq!(state(&jobs), "running");
        let (times, long) = job.pauses();
        assert!(times == 1 && long >= Duration::from_millis(30));

        // Cancel gets a waiting request out without starting it.
        assert!(jobs.control(&job.id, "pause"));
        let fourth = { let job = job.clone(); std::thread::spawn(move || job.enter(&mut |_| {}).is_some()) };
        wait_for(&jobs, "paused");
        assert!(jobs.control(&job.id, "cancel"));
        assert!(!fourth.join().unwrap());
    }

    /// NX079-06: a worker without requests is "pausing" until it gets to its next safe point; a job that
    /// can't wait refuses Pause and says so to the window.
    #[test]
    fn b79_pause_waits_for_the_safe_point_and_can_be_refused() {
        let jobs: SharedJobs = Arc::new(Jobs::default());
        let job = jobs.start("copy", "Copying");
        assert!(jobs.control(&job.id, "pause"));
        assert_eq!(state(&jobs), "pausing");
        let worker = { let job = job.clone(); std::thread::spawn(move || job.checkpoint().is_ok()) };
        wait_for(&jobs, "paused");
        assert!(jobs.control(&job.id, "resume"));
        assert!(worker.join().unwrap());

        assert!(jobs.json().contains("\"pause\":\"now\""));
        job.set_pause(Pause::AfterItem);
        assert!(jobs.json().contains("\"pause\":\"item\""));
        assert!(jobs.control(&job.id, "pause"));
        job.set_pause(Pause::No);
        assert_eq!(state(&jobs), "running");
        assert!(jobs.json().contains("\"pause\":\"no\"") && !jobs.control(&job.id, "pause"));
        assert!(job.checkpoint().is_ok() && jobs.control(&job.id, "cancel"));
    }
}
