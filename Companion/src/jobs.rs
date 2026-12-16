//! Background jobs started from the Companion window: copies and moves on this PC, ZIPs, extracts,
//! sending PC files to the iPhone and ZIPs of iPhone items. The window polls `/_nx_ui/jobs` and only
//! plays a "done" sound once a job here says it finished.

use std::sync::{Arc, Condvar, Mutex};
use std::time::{Duration, Instant};

use crate::crypto::generate_hex_id;
use crate::protocol::json_escape;

/// A name clash the job is waiting on: the window asks Replace, Keep both or Skip.
#[derive(Clone, Debug)]
pub struct Conflict {
    pub name: String,
    pub dest_dir: String,
    pub is_dir: bool,
    pub src_size: u64,
    pub dst_size: u64,
    pub src_mtime: f64,
    pub dst_mtime: f64,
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

struct Info {
    kind: &'static str,
    label: String,
    name: String,
    index: usize,
    count: usize,
    bytes: u64,
    total: u64,
    state: &'static str, // running | paused | conflict | done | failed | cancelled
    error: String,
    result: String,
    conflict: Option<Conflict>,
    answer: Option<Choice>,
    answer_all: Option<Choice>,
    cancel: bool,
    pause: bool,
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
        loop {
            if i.cancel {
                return Err(Stop::Cancelled);
            }
            if !i.pause {
                if i.state == "paused" {
                    i.state = "running";
                }
                return Ok(());
            }
            i.state = "paused";
            i = self.cv.wait_timeout(i, Duration::from_millis(500)).unwrap().0;
        }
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

    /// Asks the window what to do about a clash and waits for the answer.
    pub fn ask(&self, conflict: Conflict) -> Result<Choice, Stop> {
        let mut i = self.info.lock().unwrap();
        if let Some(all) = i.answer_all {
            return Ok(all);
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
            if let Some(choice) = i.answer.take() {
                i.conflict = None;
                i.state = "running";
                i.rate_at = Instant::now();
                i.rate_bytes = i.bytes;
                return Ok(choice);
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
                "{{\"name\":{},\"dest_dir\":{},\"is_dir\":{},\"src_size\":{},\"dst_size\":{},\"src_mtime\":{},\"dst_mtime\":{}}}",
                json_escape(&c.name),
                json_escape(&c.dest_dir),
                c.is_dir,
                c.src_size,
                c.dst_size,
                c.src_mtime,
                c.dst_mtime
            ),
            None => "null".into(),
        };
        format!(
            "{{\"id\":{},\"kind\":{},\"label\":{},\"name\":{},\"index\":{},\"count\":{},\"bytes\":{},\"total\":{},\"speed\":{},\"state\":{},\"error\":{},\"result\":{},\"conflict\":{},\"elapsed_ms\":{}}}",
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
            json_escape(&i.error),
            if i.result.is_empty() { "null".to_string() } else { i.result.clone() },
            conflict,
            i.finished.unwrap_or_else(Instant::now).duration_since(i.started).as_millis()
        )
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
            "pause" if i.finished.is_none() => i.pause = true,
            "resume" if i.finished.is_none() => i.pause = false,
            "cancel" if i.finished.is_none() => {
                i.cancel = true;
                i.pause = false;
            }
            "dismiss" if i.finished.is_some() => i.seen = true,
            _ => return false,
        }
        job.trace(match action { "pause"=>"pause","resume"=>"resume","cancel"=>"cancel_requested",_=>"dismiss" },&i);
        drop(i);
        job.cv.notify_all();
        true
    }

    pub fn answer(&self, id: &str, choice: Choice, all: bool) -> bool {
        let Some(job) = self.get(id) else { return false };
        let mut i = job.info.lock().unwrap();
        if i.conflict.is_none() {
            return false;
        }
        i.answer = Some(choice);
        // The question closes at once, so the window never shows it twice.
        i.conflict = None;
        i.state = "running";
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
                let c = Conflict { name: "a".into(), dest_dir: "/".into(), is_dir: false, src_size: 1, dst_size: 2, src_mtime: 0.0, dst_mtime: 0.0 };
                let first = job.ask(c.clone()).unwrap();
                let second = job.ask(c).unwrap(); // "for all" answers the next clash by itself
                (first, second)
            })
        };
        for _ in 0..100 {
            if jobs.json().contains("\"conflict\":{") { break; }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(jobs.answer(&id, Choice::KeepBoth, true));
        assert_eq!(worker.join().unwrap(), (Choice::KeepBoth, Choice::KeepBoth));
        assert!(jobs.control(&id, "cancel"));
        assert!(job.checkpoint().is_err());
        job.finish_err("x");
        assert!(jobs.json().contains("\"state\":\"cancelled\""));
        assert!(jobs.control(&id, "dismiss"));
        assert!(!jobs.json().contains(&id));
    }
}
