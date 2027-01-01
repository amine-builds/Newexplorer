//! Build 83 (section 2): PC-side file copy jobs (`/_nx/v1/copy` and `/_nx/v1/copy/{id}`).
//!
//! A copy between two folders in the same shared folder stays on the PC:
//! - Read the source once while hashing (SHA-256) into a hidden `.NX-copy-*` stage file in the target folder.
//! - Register the stage file in [`crate::stages::Stages`] so crash leftovers are found by file identity, never by name alone.
//! - Re-read the stage file to verify its SHA-256, check that the source is unchanged and that the caller's access,
//!   shared folder and server are still live, then publish atomically.
//! - Support idempotent start by client-chosen `id`, progress polling, cancel within 1 second (honest if already published),
//!   per-iPhone ownership, mtime preservation, approved destination revision checks and disk-space checks.

use std::collections::HashMap;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, RwLock};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{json, Value};

use crate::crypto::{generate_hex_id, Sha256};
use crate::file_id::{file_identity, FileIdentity, Finished};
use crate::fs_ops::{
    check_dest_revision, free_space, is_revision, publish_file, resolve_jailed_path, said, valid_id, FsError, Place,
};
use crate::stages::{Stages, COPY_PREFIX};

/// Feature advertised in OPTIONS and `/_nx/v1/caps`.
pub const FEATURE: &str = "copy-v1";
const MAX_ACTIVE_JOBS: usize = 64;
/// Most Cancels remembered for copies this PC hasn't begun. Finished copies don't count.
const MAX_EARLY_CANCELS: usize = 4096;
const COPY_RECEIPT_TTL: Duration = Duration::from_secs(600);
const SYNC_WAIT: Duration = Duration::from_secs(1);
const CANCEL_WAIT: Duration = Duration::from_secs(1);
const BUF_SIZE: usize = 256 * 1024;

fn is_disk_full(err: &io::Error) -> bool {
    if err.kind() == io::ErrorKind::StorageFull {
        return true;
    }
    match err.raw_os_error() {
        #[cfg(unix)]
        Some(28) => true, // ENOSPC
        #[cfg(windows)]
        Some(112 | 39) => true, // ERROR_DISK_FULL | ERROR_HANDLE_DISK_FULL
        _ => false,
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CopyParams {
    pub from_norm: String,
    pub to_norm: String,
    pub overwrite: bool,
    pub revision: Option<String>,
    pub root_path: PathBuf,
    /// It is the shared folder.
    pub shared: bool,
}

#[derive(Clone, Debug)]
pub enum CopyStatus {
    Running,
    Verifying,
    Done { sha256: String },
    Cancelled,
    /// Build 85: `at` is the line in the code that ended it, and `os` Windows' number if there is one.
    Failed { status: u16, refusal: Option<&'static str>, error: String, at: Place, os: Option<i32> },
}

impl CopyStatus {
    #[track_caller]
    fn failed(status: u16, refusal: Option<&'static str>, error: impl Into<String>) -> Self {
        CopyStatus::Failed { status, refusal, error: error.into(), at: std::panic::Location::caller(), os: None }
    }

    /// An error of the disk while copying: full, or whatever Windows says.
    #[track_caller]
    fn failed_io(e: &io::Error) -> Self {
        let at = std::panic::Location::caller();
        let (status, refusal, error) = if is_disk_full(e) {
            (507, Some("disk-full"), "Not enough space on the destination drive.".to_string())
        } else {
            (500, None, e.to_string())
        };
        CopyStatus::Failed { status, refusal, error, at, os: e.raw_os_error() }
    }

    fn is_terminal(&self) -> bool {
        matches!(self, CopyStatus::Done { .. } | CopyStatus::Cancelled | CopyStatus::Failed { .. })
    }
}

#[derive(Clone, Debug)]
pub struct CopySnapshot {
    pub id: String,
    pub state: &'static str,
    pub bytes: u64,
    pub total: u64,
    pub sha256: Option<String>,
    pub status: Option<u16>,
    pub refusal: Option<&'static str>,
    pub error: Option<String>,
}

impl CopySnapshot {
    pub fn to_json(&self) -> Value {
        let mut obj = serde_json::Map::new();
        obj.insert("id".into(), json!(self.id));
        obj.insert("state".into(), json!(self.state));
        obj.insert("bytes".into(), json!(self.bytes));
        obj.insert("total".into(), json!(self.total));
        if let Some(ref sha) = self.sha256 {
            obj.insert("sha256".into(), json!(sha));
        }
        if let Some(code) = self.status {
            obj.insert("status".into(), json!(code));
        }
        if let Some(refusal) = self.refusal {
            obj.insert("refusal".into(), json!(refusal));
        }
        if let Some(ref err) = self.error {
            obj.insert("error".into(), json!(err));
        }
        Value::Object(obj)
    }
}

#[derive(Clone, Debug)]
pub struct CopyHttpError {
    pub status: u16,
    pub refusal: Option<&'static str>,
    pub message: String,
    /// Build 85: where in the code it began, and Windows' number if there is one.
    pub at: Place,
    pub os: Option<i32>,
}

impl CopyHttpError {
    #[track_caller]
    pub fn new(status: u16, refusal: Option<&'static str>, message: impl Into<String>) -> Self {
        Self { status, refusal, message: message.into(), at: std::panic::Location::caller(), os: None }
    }

    fn from_fs(err: FsError) -> Self {
        let (at, os) = (err.place(), err.os());
        let made = match err {
            FsError::Forbidden(m) => Self::new(403, None, m.text),
            FsError::NotFound(m) => Self::new(404, Some("source-not-found"), m.text),
            FsError::Conflict(m) => Self::new(409, Some("name-taken"), m.text),
            FsError::BadRequest(m) => Self::new(400, None, m.text),
            FsError::PreconditionFailed(m) => Self::new(412, Some("destination-changed"), m.text),
            FsError::DestinationChanged(m) => Self::new(409, Some("destination-changed"), m.text),
            FsError::Io(e) | FsError::DiskIo(e) if is_disk_full(&e) => {
                Self::new(507, Some("disk-full"), "Not enough space on the destination drive.")
            }
            FsError::Io(e) | FsError::DiskIo(e) | FsError::InUse(e) | FsError::BodyEnded(e) | FsError::TimedOut(e) => {
                Self::new(500, None, e.to_string())
            }
        };
        Self { at, os, ..made }
    }

    fn into_status(self) -> CopyStatus {
        CopyStatus::Failed { status: self.status, refusal: self.refusal, error: self.message, at: self.at, os: self.os }
    }

    /// The reason as one fixed word for the log, never the message.
    pub fn reason(&self) -> &'static str {
        copy_reason(self.status, self.refusal, &self.message)
    }
}

/// Why a copy on the PC ended, as one fixed word for the log.
fn copy_reason(status: u16, refusal: Option<&'static str>, message: &str) -> &'static str {
    match (refusal, status) {
        (Some("destination-changed"), _) => "destination_changed",
        (Some("source-changed"), _) => "source_changed",
        (Some("source-not-found"), _) => "not_found",
        (Some("name-taken"), _) => "conflict",
        (Some("disk-full"), _) => "disk_full",
        (Some("root-changed"), _) => "root_changed",
        (Some("checksum-mismatch"), _) => "checksum_mismatch",
        (_, 403) => FsError::Forbidden(said(message)).reason(),
        (_, 503) => "shutting_down",
        _ => "error",
    }
}

struct JobInner {
    status: CopyStatus,
    ended_at: Option<Instant>,
}

struct CopyJob {
    id: String,
    owner: String,
    params: CopyParams,
    copied: AtomicU64,
    total: u64,
    cancel: AtomicBool,
    state: Mutex<JobInner>,
    done_cv: Condvar,
}

impl CopyJob {
    fn snapshot(&self) -> CopySnapshot {
        let inner = self.state.lock().unwrap_or_else(|p| p.into_inner());
        let bytes = self.copied.load(Ordering::Relaxed).min(self.total);
        match &inner.status {
            CopyStatus::Running => CopySnapshot {
                id: self.id.clone(),
                state: "running",
                bytes,
                total: self.total,
                sha256: None,
                status: None,
                refusal: None,
                error: None,
            },
            CopyStatus::Verifying => CopySnapshot {
                id: self.id.clone(),
                state: "verifying",
                bytes: self.total,
                total: self.total,
                sha256: None,
                status: None,
                refusal: None,
                error: None,
            },
            CopyStatus::Done { sha256 } => CopySnapshot {
                id: self.id.clone(),
                state: "done",
                bytes: self.total,
                total: self.total,
                sha256: Some(sha256.clone()),
                status: None,
                refusal: None,
                error: None,
            },
            CopyStatus::Cancelled => CopySnapshot {
                id: self.id.clone(),
                state: "cancelled",
                bytes,
                total: self.total,
                sha256: None,
                status: None,
                refusal: None,
                error: None,
            },
            CopyStatus::Failed { status, refusal, error, .. } => CopySnapshot {
                id: self.id.clone(),
                state: "failed",
                bytes,
                total: self.total,
                sha256: None,
                status: Some(*status),
                refusal: *refusal,
                error: Some(error.clone()),
            },
        }
    }

    /// Build 83 (review repair 6): the note of a Cancel for a copy this PC hasn't begun yet.
    fn cancelled_before_start(id: &str, owner: &str) -> CopyJob {
        CopyJob {
            id: id.to_string(),
            owner: owner.to_string(),
            params: CopyParams { from_norm: String::new(), to_norm: String::new(), overwrite: false, revision: None, root_path: PathBuf::new(), shared: true },
            copied: AtomicU64::new(0),
            total: 0,
            cancel: AtomicBool::new(true),
            state: Mutex::new(JobInner { status: CopyStatus::Cancelled, ended_at: Some(Instant::now()) }),
            done_cv: Condvar::new(),
        }
    }

    /// No copy has an empty source.
    fn cancelled_early(&self) -> bool {
        self.params.from_norm.is_empty()
    }

    fn ended_at(&self) -> Option<Instant> {
        self.state.lock().unwrap_or_else(|p| p.into_inner()).ended_at
    }

    fn wait_terminal(&self, timeout: Duration) -> CopySnapshot {
        let deadline = Instant::now() + timeout;
        let mut inner = self.state.lock().unwrap_or_else(|p| p.into_inner());
        while !inner.status.is_terminal() {
            let Some(rem) = deadline.checked_duration_since(Instant::now()) else { break };
            let (guard, res) = self.done_cv.wait_timeout(inner, rem).unwrap_or_else(|p| p.into_inner());
            inner = guard;
            if res.timed_out() {
                break;
            }
        }
        drop(inner);
        self.snapshot()
    }

    fn set_terminal(&self, status: CopyStatus) {
        let mut inner = self.state.lock().unwrap_or_else(|p| p.into_inner());
        if inner.status.is_terminal() {
            return;
        }
        inner.status = status;
        inner.ended_at = Some(Instant::now());
        self.done_cv.notify_all();
    }
}

#[cfg(test)]
#[derive(Clone, Default)]
pub struct TestHooks {
    pub free_space_override: Option<Arc<dyn Fn(&Path) -> Option<u64> + Send + Sync>>,
    pub fail_disk_full_after: Option<u64>,
    pub before_verify: Option<Arc<dyn Fn(&Path) + Send + Sync>>,
    /// Called once while the finished part is read back, after its first piece.
    pub while_verifying: Option<Arc<dyn Fn(&Path) + Send + Sync>>,
    pub before_publish: Option<Arc<dyn Fn() + Send + Sync>>,
    pub after_first_chunk: Option<Arc<dyn Fn(&Path) + Send + Sync>>,
    pub simulate_crash_after_first_chunk: bool,
}

pub struct CopyManager {
    live_root: Arc<RwLock<PathBuf>>,
    shutdown: Arc<AtomicBool>,
    stages: Option<Arc<Stages>>,
    jobs: Mutex<HashMap<String, Arc<CopyJob>>>,
    #[cfg(test)]
    hooks: Mutex<TestHooks>,
}

impl CopyManager {
    pub fn new(live_root: Arc<RwLock<PathBuf>>, shutdown: Arc<AtomicBool>) -> Self {
        Self {
            live_root,
            shutdown,
            stages: None,
            jobs: Mutex::new(HashMap::new()),
            #[cfg(test)]
            hooks: Mutex::new(TestHooks::default()),
        }
    }

    #[cfg(test)]
    pub fn with_stages(live_root: Arc<RwLock<PathBuf>>, shutdown: Arc<AtomicBool>, stages: Arc<Stages>) -> Self {
        Self {
            live_root,
            shutdown,
            stages: Some(stages),
            jobs: Mutex::new(HashMap::new()),
            hooks: Mutex::new(TestHooks::default()),
        }
    }

    #[cfg(test)]
    pub fn set_hooks(&self, hooks: TestHooks) {
        *self.hooks.lock().unwrap_or_else(|p| p.into_inner()) = hooks;
    }

    fn stages_ref(&self) -> &Stages {
        match &self.stages {
            Some(s) => s.as_ref(),
            None => crate::stages::stages(),
        }
    }

    fn check_free_space(&self, dir: &Path) -> Option<u64> {
        #[cfg(test)]
        {
            if let Some(ref f) = self.hooks.lock().unwrap_or_else(|p| p.into_inner()).free_space_override {
                return f(dir);
            }
        }
        free_space(dir)
    }

    fn prune_locked(map: &mut HashMap<String, Arc<CopyJob>>) {
        map.retain(|_, job| {
            let inner = job.state.lock().unwrap_or_else(|p| p.into_inner());
            match inner.ended_at {
                Some(at) => at.elapsed() < COPY_RECEIPT_TTL,
                None => true,
            }
        });
    }

    pub(crate) fn is_shutting_down(&self) -> bool {
        self.shutdown.load(Ordering::Relaxed)
    }

    /// Stops all active jobs when the Companion shuts down so nothing is published after quit.
    /// Sets `shutdown` rather than `job.cancel` so active copies end as failed (503) instead of
    /// silently cancelled (only the user's own DELETE ends as "cancelled").
    pub fn cancel_all(&self) {
        self.shutdown.store(true, Ordering::SeqCst);
        let active: Vec<Arc<CopyJob>> = {
            let map = self.jobs.lock().unwrap_or_else(|p| p.into_inner());
            map.values().cloned().collect()
        };
        for job in &active {
            let _ = job.wait_terminal(CANCEL_WAIT);
        }
    }

    /// In the shared folder.
    #[cfg(test)]
    #[allow(clippy::too_many_arguments)]
    pub fn start_copy(
        self: &Arc<Self>,
        id: &str,
        owner: &str,
        root: &Path,
        from: &str,
        to: &str,
        overwrite: bool,
        revision: Option<&str>,
        operation: &str,
        stops: Arc<dyn Fn() -> Option<&'static str> + Send + Sync>,
    ) -> Result<CopySnapshot, CopyHttpError> {
        self.start_copy_in(true, id, owner, root, from, to, overwrite, revision, operation, stops)
    }

    /// `shared`: `request_root` is the shared folder, and the copy ends when another one is chosen. Otherwise it is a place of a device
    /// (`rules.rs`), and `stops` knows when that ends.
    #[allow(clippy::too_many_arguments)]
    pub fn start_copy_in(
        self: &Arc<Self>,
        shared: bool,
        id: &str,
        owner: &str,
        request_root: &Path,
        from_logical: &str,
        to_logical: &str,
        overwrite: bool,
        revision: Option<&str>,
        operation: &str,
        stops: Arc<dyn Fn() -> Option<&'static str> + Send + Sync>,
    ) -> Result<CopySnapshot, CopyHttpError> {
        if !valid_id(id) {
            return Err(CopyHttpError::new(400, None, "Invalid copy job id."));
        }
        let rev = match revision {
            None => None,
            Some(r) if is_revision(r.trim()) => Some(r.trim().to_string()),
            Some(_) => return Err(CopyHttpError::new(400, None, "Invalid revision.")),
        };
        if rev.is_some() && !overwrite {
            return Err(CopyHttpError::new(400, None, "Revision requires overwrite."));
        }
        let (from_norm, src_path) = resolve_jailed_path(request_root, from_logical).map_err(CopyHttpError::from_fs)?;
        let (to_norm, dst_path) = resolve_jailed_path(request_root, to_logical).map_err(CopyHttpError::from_fs)?;
        if from_norm == "/" || to_norm == "/" {
            return Err(CopyHttpError::new(403, None, "Cannot copy the shared root."));
        }

        let params = CopyParams {
            from_norm,
            to_norm,
            overwrite,
            revision: rev.clone(),
            root_path: request_root.to_path_buf(),
            shared,
        };

        // Rule 2 & 3: check existing job by id FIRST (idempotent for same owner & params; hidden from other owners).
        let existing_match: Option<Arc<CopyJob>> = {
            let mut map = self.jobs.lock().unwrap_or_else(|p| p.into_inner());
            Self::prune_locked(&mut map);
            if let Some(existing) = map.get(id) {
                if existing.owner != owner {
                    return Err(CopyHttpError::new(409, None, "Copy job id already in use."));
                }
                if existing.cancelled_early() {
                    return Ok(existing.snapshot());
                }
                if existing.params != params {
                    return Err(CopyHttpError::new(409, None, "Copy job id already in use."));
                }
                Some(existing.clone())
            } else {
                let active_count = map.values().filter(|j| !j.state.lock().unwrap_or_else(|p| p.into_inner()).status.is_terminal()).count();
                if active_count >= MAX_ACTIVE_JOBS {
                    return Err(CopyHttpError::new(503, None, "Too many copies are running on the PC."));
                }
                None
            }
        };
        if let Some(job) = existing_match {
            return Ok(job.wait_terminal(SYNC_WAIT));
        }

        // Pre-flight checks before starting.
        if self.shutdown.load(Ordering::Relaxed) {
            return Err(CopyHttpError::new(503, None, "Server is shutting down."));
        }
        if let Some(why) = stops() {
            return Err(CopyHttpError::new(403, None, why));
        }
        if shared && *self.live_root.read().unwrap_or_else(|p| p.into_inner()) != request_root {
            return Err(CopyHttpError::new(409, Some("root-changed"), "Shared folder changed. Reconnect to the PC."));
        }

        let src_sym = fs::symlink_metadata(&src_path).map_err(|e| CopyHttpError::from_fs(FsError::from(e)))?;
        if src_sym.file_type().is_symlink() {
            return Err(CopyHttpError::new(403, None, "Symbolic links are unsupported."));
        }
        if !src_sym.is_file() {
            return Err(CopyHttpError::new(400, None, "Server-side copy only supports files."));
        }
        let Some(dst_parent) = dst_path.parent() else {
            return Err(CopyHttpError::new(409, None, "Missing destination parent."));
        };
        if !dst_parent.is_dir() {
            return Err(CopyHttpError::new(409, None, "Destination parent does not exist."));
        }
        if same_target_file(&src_path, &dst_path) {
            return Err(CopyHttpError::new(409, None, "Cannot copy a file onto itself."));
        }

        let mut original_dest: Option<fs::Metadata> = None;
        if let Some(ref expected) = rev {
            let m = check_dest_revision(&dst_path, expected).map_err(CopyHttpError::from_fs)?;
            original_dest = Some(m);
        } else if !overwrite {
            if fs::symlink_metadata(&dst_path).is_ok() {
                return Err(CopyHttpError::new(409, Some("name-taken"), "Destination already exists."));
            }
        } else if let Ok(m) = fs::symlink_metadata(&dst_path) {
            if !m.is_file() {
                return Err(CopyHttpError::new(409, None, "Cannot replace a folder. Choose a new name."));
            }
            original_dest = Some(m);
        }

        let total = src_sym.len();
        // Rule 10: "Not enough space" comes before the start.
        if let Some(avail) = self.check_free_space(dst_parent) {
            if avail < total {
                return Err(CopyHttpError::new(507, Some("disk-full"), "Not enough space on the destination drive."));
            }
        }

        let job = Arc::new(CopyJob {
            id: id.to_string(),
            owner: owner.to_string(),
            params: params.clone(),
            copied: AtomicU64::new(0),
            total,
            cancel: AtomicBool::new(false),
            state: Mutex::new(JobInner { status: CopyStatus::Running, ended_at: None }),
            done_cv: Condvar::new(),
        });

        // Insert atomically, handling a simultaneous duplicate start race cleanly.
        {
            let mut map = self.jobs.lock().unwrap_or_else(|p| p.into_inner());
            if let Some(existing) = map.get(id) {
                if existing.owner == owner && existing.params == params {
                    let existing = existing.clone();
                    drop(map);
                    return Ok(existing.wait_terminal(SYNC_WAIT));
                }
                if existing.owner == owner && existing.cancelled_early() {
                    return Ok(existing.snapshot());
                }
                return Err(CopyHttpError::new(409, None, "Copy job id already in use."));
            }
            map.insert(id.to_string(), job.clone());
        }

        crate::nxlog::event("pc_copy_start", operation, json!({ "bytes": total, "overwrite": overwrite }));

        let manager = Arc::clone(self);
        let worker_job = Arc::clone(&job);
        let op = operation.to_string();
        let spawn = thread::Builder::new().name("nx-copy".into()).spawn(move || {
            manager.run_job(worker_job, src_path, src_sym, dst_path, original_dest, op, stops);
        });
        if let Err(e) = spawn {
            job.set_terminal(CopyStatus::failed(500, None, format!("Could not start copy worker: {e}")));
        }

        // Rule 6: wait up to 1 second so small files finish in a single round trip.
        Ok(job.wait_terminal(SYNC_WAIT))
    }

    pub fn get_status(&self, id: &str, owner: &str) -> Option<CopySnapshot> {
        if !valid_id(id) {
            return None;
        }
        let job = {
            let mut map = self.jobs.lock().unwrap_or_else(|p| p.into_inner());
            Self::prune_locked(&mut map);
            map.get(id).cloned()
        }?;
        if job.owner != owner {
            return None;
        }
        Some(job.snapshot())
    }

    /// Rule 8: cancels the copy and waits up to 1 second for cleanup. If it was already published, returns `done`.
    /// `known`: the PC can have had this copy: it answered for it before, or its start is long ago. If it isn't remembered
    /// here, nobody can say how it ended, so it's never called cancelled. A start that still comes writes nothing all the same.
    pub fn cancel_copy(&self, id: &str, owner: &str, known: bool) -> Option<CopySnapshot> {
        if !valid_id(id) {
            return None;
        }
        let job = {
            let mut map = self.jobs.lock().unwrap_or_else(|p| p.into_inner());
            Self::prune_locked(&mut map);
            // A Cancel can arrive before its start is through, for example while a sleeping disk wakes up.
            // It is always remembered, so the start finds it and writes nothing. With too many of them the oldest one goes.
            if !map.contains_key(id) && map.values().filter(|j| j.cancelled_early()).count() >= MAX_EARLY_CANCELS {
                let oldest = map.values().filter(|j| j.cancelled_early()).min_by_key(|j| j.ended_at()).map(|j| j.id.clone());
                oldest.and_then(|key| map.remove(&key));
            }
            map.entry(id.to_string()).or_insert_with(|| Arc::new(CopyJob::cancelled_before_start(id, owner))).clone()
        };
        // Only a Cancel is remembered: that says nothing about a copy that ended before it.
        if job.owner != owner || known && job.cancelled_early() {
            return None;
        }
        job.cancel.store(true, Ordering::SeqCst);
        Some(job.wait_terminal(CANCEL_WAIT))
    }

    fn run_job(
        &self,
        job: Arc<CopyJob>,
        src_path: PathBuf,
        src_first: fs::Metadata,
        dst_path: PathBuf,
        original_dest: Option<fs::Metadata>,
        operation: String,
        stops: Arc<dyn Fn() -> Option<&'static str> + Send + Sync>,
    ) {
        let started = Instant::now();
        #[cfg(test)]
        let hooks = self.hooks.lock().unwrap_or_else(|p| p.into_inner()).clone();

        let check_live = || -> Result<(), CopyStatus> {
            if self.shutdown.load(Ordering::SeqCst) {
                return Err(CopyStatus::failed(503, None, "Server is shutting down."));
            }
            if job.cancel.load(Ordering::SeqCst) {
                return Err(CopyStatus::Cancelled);
            }
            if let Some(why) = stops() {
                return Err(CopyStatus::failed(403, None, why));
            }
            if job.params.shared && *self.live_root.read().unwrap_or_else(|p| p.into_inner()) != job.params.root_path {
                return Err(CopyStatus::failed(409, Some("root-changed"), "Shared folder changed. Reconnect to the PC."));
            }
            Ok(())
        };

        let log_end = |status: &CopyStatus| {
            let bytes = match status {
                CopyStatus::Done { .. } => job.total,
                _ => job.copied.load(Ordering::Relaxed),
            };
            let mut data = json!({ "bytes": bytes, "total": job.total, "ms": started.elapsed().as_millis() as u64 });
            match status {
                CopyStatus::Failed { status, refusal, error, at, os } => {
                    data["reason"] = json!(copy_reason(*status, *refusal, error));
                    data["os"] = json!(os);
                    crate::nxlog::failed_at("pc_copy_failed", &operation, at, data);
                }
                CopyStatus::Cancelled => {
                    data["reason"] = json!("cancelled");
                    crate::nxlog::event("pc_copy_cancelled", &operation, data);
                }
                _ => {
                    data["reason"] = json!("done");
                    crate::nxlog::event("pc_copy_done", &operation, data);
                }
            }
        };

        let finish = |status: CopyStatus| {
            log_end(&status);
            job.set_terminal(status);
        };

        if let Err(st) = check_live() {
            finish(st);
            return;
        }

        let Some(dst_parent) = dst_path.parent() else {
            finish(CopyStatus::failed(409, None, "Missing destination parent."));
            return;
        };

        let src_sym = match fs::symlink_metadata(&src_path) {
            Ok(m) if !m.file_type().is_symlink() && m.is_file() => m,
            Ok(m) if m.file_type().is_symlink() => {
                finish(CopyStatus::failed(403, None, "Symbolic links are unsupported."));
                return;
            }
            Ok(_) => {
                finish(CopyStatus::failed(400, None, "Server-side copy only supports files."));
                return;
            }
            Err(e) => {
                let err = CopyHttpError::from_fs(FsError::from(e));
                finish(err.into_status());
                return;
            }
        };

        let mut input = match File::open(&src_path) {
            Ok(f) => f,
            Err(e) => {
                let err = CopyHttpError::from_fs(FsError::from(e));
                finish(err.into_status());
                return;
            }
        };
        let src_meta = match input.metadata() {
            // `src_first` is what the start looked at: its size went to the iPhone and into the space check.
            Ok(m) if crate::pc_files::unchanged(&src_first, &src_sym) && crate::pc_files::unchanged(&src_sym, &m) => m,
            _ => {
                finish(CopyStatus::failed(409, Some("source-changed"), "The source changed during the copy."));
                return;
            }
        };
        let src_id = file_identity(&input);

        let stage_id = match generate_hex_id() {
            Ok(s) => s,
            Err(e) => {
                finish(CopyStatus::failed_io(&e));
                return;
            }
        };
        let staged_path = dst_parent.join(format!("{COPY_PREFIX}{stage_id}"));
        let stages = self.stages_ref();

        struct StageGuard<'a> {
            path: PathBuf,
            stages: &'a Stages,
            note: Option<String>,
            made: Option<FileIdentity>,
            keep_file: bool,
        }
        impl Drop for StageGuard<'_> {
            fn drop(&mut self) {
                // Only the file this copy made: another one put in its place is not ours to delete, as in save_run.rs. When it
                // can't be told apart now or can't be removed, it stays, and so does its note: the next start asks about it.
                let over = self.keep_file || match (&self.made, File::open(&self.path)) {
                    (_, Err(e)) if e.kind() == io::ErrorKind::NotFound => true,
                    // This drive doesn't number its files. The name was made up for this copy alone.
                    (None, _) => fs::remove_file(&self.path).is_ok(),
                    (Some(made), Ok(f)) => match file_identity(&f) {
                        Some(now) if (made.volume, made.index) == (now.volume, now.index) => {
                            drop(f);
                            fs::remove_file(&self.path).is_ok()
                        }
                        Some(_) => true,
                        None => false,
                    },
                    (Some(_), Err(_)) => false,
                };
                if let Some(id) = self.note.take().filter(|_| over) {
                    self.stages.over(&id);
                }
            }
        }

        let mut guard = StageGuard {
            path: staged_path.clone(),
            stages,
            note: None,
            made: None,
            keep_file: true, // Nothing is made yet.
        };

        // Step 1: read source once with SHA-256, write to hidden stage file, preserve mtime, then close handle.
        let src_sha = {
            let mut out = match OpenOptions::new().write(true).create_new(true).open(&staged_path) {
                Ok(f) => f,
                Err(e) => {
                    let err = CopyHttpError::from_fs(FsError::from(e));
                    finish(err.into_status());
                    return;
                }
            };
            guard.keep_file = false;
            guard.made = file_identity(&out);
            guard.note = stages.began(&staged_path, &out);

            let mut buf = vec![0u8; BUF_SIZE];
            let mut hasher = Sha256::new();
            let mut written: u64 = 0;
            #[cfg(test)]
            let mut fired_first = false;

            loop {
                if let Err(st) = check_live() {
                    drop(out);
                    drop(guard);
                    finish(st);
                    return;
                }
                let n = match input.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => n,
                    Err(e) => {
                        drop(out);
                        drop(guard);
                        finish(CopyStatus::failed_io(&e));
                        return;
                    }
                };
                #[cfg(test)]
                if let Some(limit) = hooks.fail_disk_full_after {
                    if written.saturating_add(n as u64) > limit {
                        drop(out);
                        drop(guard);
                        finish(CopyStatus::failed(507, Some("disk-full"), "Not enough space on the destination drive."));
                        return;
                    }
                }
                if let Err(e) = out.write_all(&buf[..n]) {
                    drop(out);
                    drop(guard);
                    finish(CopyStatus::failed_io(&e));
                    return;
                }
                hasher.update(&buf[..n]);
                written = written.saturating_add(n as u64);
                job.copied.store(written, Ordering::Relaxed);
                crate::awake::bytes_moved();

                #[cfg(test)]
                if !fired_first {
                    fired_first = true;
                    if hooks.simulate_crash_after_first_chunk {
                        drop(out);
                        std::mem::forget(guard);
                        finish(CopyStatus::failed(500, None, "Simulated crash."));
                        return;
                    }
                    if let Some(ref cb) = hooks.after_first_chunk {
                        cb(&staged_path);
                    }
                }
            }

            if written != src_meta.len() {
                drop(out);
                drop(guard);
                finish(CopyStatus::failed(409, Some("source-changed"), "The source changed during the copy."));
                return;
            }
            // Rule 7: preserve the original modified date, as Copier does.
            if let Ok(m) = src_meta.modified() {
                let _ = out.set_modified(m);
            }
            // Build 83 (last points, #20): enter Verifying before syncing to disk so a slow disk
            // shows "Verifying..." and never counts as 10 s without news, then sync_all() so
            // file data reaches the disk before publishing.
            {
                let mut inner = job.state.lock().unwrap_or_else(|p| p.into_inner());
                if !inner.status.is_terminal() {
                    inner.status = CopyStatus::Verifying;
                }
            }
            if let Err(e) = out.sync_all() {
                drop(out);
                drop(guard);
                finish(CopyStatus::failed_io(&e));
                return;
            }
            hasher.finalize_hex()
        };

        #[cfg(test)]
        if let Some(ref cb) = hooks.before_verify {
            cb(&staged_path);
        }

        // Step 2: verify stage checksum by reading back the closed stage file.
        let staged_verify = {
            let mut f = match File::open(&staged_path) {
                Ok(f) => f,
                Err(e) => {
                    drop(guard);
                    finish(CopyStatus::failed_io(&e));
                    return;
                }
            };
            // Noted before the first byte is read, so a change to a part that was already read is seen below too.
            let seen = Finished::read(&staged_path, &f).ok();
            let mut buf = vec![0u8; BUF_SIZE];
            let mut hasher = Sha256::new();
            let mut len: u64 = 0;
            loop {
                if let Err(st) = check_live() {
                    drop(f);
                    drop(guard);
                    finish(st);
                    return;
                }
                match f.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => {
                        hasher.update(&buf[..n]);
                        len = len.saturating_add(n as u64);
                        #[cfg(test)]
                        if let Some(cb) = hooks.while_verifying.as_ref().filter(|_| len == n as u64) {
                            cb(&staged_path);
                        }
                    }
                    Err(e) => {
                        drop(f);
                        drop(guard);
                        finish(CopyStatus::failed_io(&e));
                        return;
                    }
                }
            }
            (len, hasher.finalize_hex(), seen)
        };

        if staged_verify.0 != src_meta.len() || staged_verify.1 != src_sha {
            drop(guard);
            finish(CopyStatus::failed(500, Some("checksum-mismatch"), "The copied file did not match the original. Nothing was changed."));
            return;
        }

        // Step 3: verify source unchanged before publishing.
        if !source_still_same(&src_path, &input, &src_meta, src_id) {
            drop(guard);
            finish(CopyStatus::failed(409, Some("source-changed"), "The source changed during the copy."));
            return;
        }

        // Step 4: serialize publish with cancel so DELETE never lies about a file that already got its name.
        #[cfg(test)]
        if let Some(ref cb) = hooks.before_publish {
            cb();
        }
        // The part lies in a folder other programs can write to. Only the very file whose bytes were compared gets
        // the name, as in every other copy on this PC (Build 79, NX079-06).
        if !staged_verify.2.is_some_and(|done| done.intact())
            && !crate::pc_files::begins_like(&src_path, &staged_path, src_meta.len())
        {
            drop(guard);
            finish(CopyStatus::failed(500, None, crate::pc_files::COPY_TOUCHED));
            return;
        }
        {
            let mut inner = job.state.lock().unwrap_or_else(|p| p.into_inner());
            let final_status = if let Err(st) = check_live() {
                drop(guard);
                st
            } else if !source_still_same(&src_path, &input, &src_meta, src_id) {
                drop(guard);
                CopyStatus::failed(409, Some("source-changed"), "The source changed during the copy.")
            } else {
                let res = if let Some(ref expected_rev) = job.params.revision {
                    check_dest_revision(&dst_path, expected_rev)
                        .and_then(|_| publish_file(&staged_path, &dst_path, true))
                } else if let Some(ref old) = original_dest {
                    if fs::symlink_metadata(&dst_path).is_ok_and(|m| crate::pc_files::unchanged(old, &m)) {
                        publish_file(&staged_path, &dst_path, true)
                    } else {
                        Err(FsError::DestinationChanged(said("The destination changed during copy.")))
                    }
                } else {
                    crate::pc_files::publish_new(&staged_path, &dst_path).map_err(|e| {
                        if e.kind() == io::ErrorKind::AlreadyExists {
                            FsError::Conflict(said("Destination already exists."))
                        } else {
                            FsError::from(e)
                        }
                    })
                };

                match res {
                    Ok(()) => {
                        guard.keep_file = true;
                        drop(guard);
                        #[cfg(windows)]
                        if src_meta.permissions().readonly() {
                            if let Ok(m) = fs::metadata(&dst_path) {
                                let mut p = m.permissions();
                                p.set_readonly(true);
                                let _ = fs::set_permissions(&dst_path, p);
                            }
                        }
                        CopyStatus::Done { sha256: src_sha.clone() }
                    }
                    Err(e) => {
                        drop(guard);
                        let err = CopyHttpError::from_fs(e);
                        err.into_status()
                    }
                }
            };
            // Write the end diagnostic record BEFORE publishing terminal status / waking callers.
            log_end(&final_status);
            inner.status = final_status;
            inner.ended_at = Some(Instant::now());
            job.done_cv.notify_all();
        }

        drop(input);
    }
}

fn same_target_file(src: &Path, dst: &Path) -> bool {
    if src == dst {
        return true;
    }
    let (Ok(a), Ok(b)) = (File::open(src), File::open(dst)) else { return false };
    let (Some(ia), Some(ib)) = (file_identity(&a), file_identity(&b)) else { return false };
    (ia.volume, ia.index) == (ib.volume, ib.index)
}

fn source_still_same(src_path: &Path, input: &File, orig_meta: &fs::Metadata, orig_id: Option<FileIdentity>) -> bool {
    let Ok(fd_meta) = input.metadata() else { return false };
    if !crate::pc_files::unchanged(orig_meta, &fd_meta) {
        return false;
    }
    let Ok(path_meta) = fs::symlink_metadata(src_path) else { return false };
    if path_meta.file_type().is_symlink() || !crate::pc_files::unchanged(orig_meta, &path_meta) {
        return false;
    }
    if let Some(orig) = orig_id {
        let Ok(reopened) = File::open(src_path) else { return false };
        let Some(now) = file_identity(&reopened) else { return false };
        if (now.volume, now.index, now.len) != (orig.volume, orig.index, orig.len) {
            return false;
        }
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::fs_ops::WITHDRAWN;
    use crate::fs_ops::resource_stamp;
    use std::sync::mpsc;
    use std::time::UNIX_EPOCH;

    fn temp_root(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("nx-scopy-{tag}-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        fs::canonicalize(&dir).unwrap()
    }

    fn no_stages_left(dir: &Path) -> bool {
        fs::read_dir(dir)
            .unwrap()
            .flatten()
            .all(|e| !e.file_name().to_string_lossy().starts_with(COPY_PREFIX))
    }

    fn hex_id(n: u8) -> String {
        format!("{n:032x}")
    }

    #[test]
    fn b83_copy_preserves_bytes_sha_mtime_and_accents() {
        let root = temp_root("accents");
        let src_dir = root.join("Été 2026");
        let dst_dir = root.join("Copie été");
        fs::create_dir_all(&src_dir).unwrap();
        fs::create_dir_all(&dst_dir).unwrap();
        let src = src_dir.join("café-résumé-naïve.txt");
        let payload: Vec<u8> = (0..120_000).map(|i| (i % 251) as u8).collect();
        fs::write(&src, &payload).unwrap();
        let past = UNIX_EPOCH + Duration::from_secs(1_700_000_000);
        OpenOptions::new().write(true).open(&src).unwrap().set_modified(past).unwrap();
        let orig_mtime = fs::metadata(&src).unwrap().modified().unwrap();

        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let snap = mgr
            .start_copy(
                &hex_id(1),
                "pairing a",
                &root,
                "/Été 2026/café-résumé-naïve.txt",
                "/Copie été/café-résumé-naïve.txt",
                false,
                None,
                "",
                Arc::new(|| None),
            )
            .unwrap();
        assert_eq!(snap.state, "done");
        assert_eq!(snap.bytes, payload.len() as u64);
        assert_eq!(snap.total, payload.len() as u64);
        let dst = dst_dir.join("café-résumé-naïve.txt");
        assert_eq!(fs::read(&dst).unwrap(), payload);
        assert_eq!(fs::metadata(&dst).unwrap().modified().unwrap(), orig_mtime);
        assert!(no_stages_left(&dst_dir));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn b83_copy_name_taken_meanwhile_refuses_and_leaves_no_stage() {
        let root = temp_root("taken");
        let src = root.join("src.bin");
        let dst = root.join("dst.bin");
        fs::write(&src, vec![7u8; 400_000]).unwrap();

        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let dst_clone = dst.clone();
        mgr.set_hooks(TestHooks {
            before_verify: Some(Arc::new(move |_| {
                fs::write(&dst_clone, b"appeared-meanwhile").unwrap();
            })),
            ..Default::default()
        });

        let snap = mgr
            .start_copy(&hex_id(2), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(snap.state, "failed");
        assert_eq!(snap.status, Some(409));
        assert_eq!(snap.refusal, Some("name-taken"));
        assert_eq!(snap.error.as_deref(), Some("Destination already exists."));
        assert_eq!(fs::read(&dst).unwrap(), b"appeared-meanwhile");
        assert!(no_stages_left(&root));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn b83_copy_source_changed_meanwhile_publishes_nothing() {
        let root = temp_root("srcchg");
        let src = root.join("src.bin");
        fs::write(&src, vec![1u8; 400_000]).unwrap();

        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let src_clone = src.clone();
        mgr.set_hooks(TestHooks {
            after_first_chunk: Some(Arc::new(move |_| {
                fs::write(&src_clone, vec![2u8; 450_000]).unwrap();
            })),
            ..Default::default()
        });

        let snap = mgr
            .start_copy(&hex_id(3), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(snap.state, "failed");
        assert_eq!(snap.status, Some(409));
        assert_eq!(snap.refusal, Some("source-changed"));
        assert_eq!(snap.error.as_deref(), Some("The source changed during the copy."));
        assert!(!root.join("dst.bin").exists());
        assert!(no_stages_left(&root));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn b83_copy_trust_ended_root_changed_and_shutdown_publish_nothing() {
        // 1. Trust ended mid-copy.
        let root = temp_root("trust");
        fs::write(root.join("src.bin"), vec![3u8; 400_000]).unwrap();
        let live = Arc::new(AtomicBool::new(true));
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let live_drop = live.clone();
        mgr.set_hooks(TestHooks {
            after_first_chunk: Some(Arc::new(move |_| {
                live_drop.store(false, Ordering::SeqCst);
            })),
            ..Default::default()
        });
        let live_check = live.clone();
        let snap = mgr
            .start_copy(&hex_id(4), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(move || (!live_check.load(Ordering::SeqCst)).then_some(WITHDRAWN)))
            .unwrap();
        assert_eq!(snap.state, "failed");
        assert_eq!(snap.status, Some(403));
        assert_eq!(snap.error.as_deref(), Some(WITHDRAWN));
        assert!(!root.join("dst.bin").exists());
        assert!(no_stages_left(&root));

        // 2. Shared folder changed mid-copy.
        let other = temp_root("other-root");
        let live_root = Arc::new(RwLock::new(root.clone()));
        let mgr2 = Arc::new(CopyManager::new(live_root.clone(), Arc::new(AtomicBool::new(false))));
        let other_clone = other.clone();
        mgr2.set_hooks(TestHooks {
            after_first_chunk: Some(Arc::new(move |_| {
                *live_root.write().unwrap() = other_clone.clone();
            })),
            ..Default::default()
        });
        let snap2 = mgr2
            .start_copy(&hex_id(5), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(snap2.state, "failed");
        assert_eq!(snap2.status, Some(409));
        assert_eq!(snap2.refusal, Some("root-changed"));
        assert!(!root.join("dst.bin").exists());
        assert!(no_stages_left(&root));

        // 3. Server shutdown mid-copy.
        let shutdown = Arc::new(AtomicBool::new(false));
        let mgr3 = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), shutdown.clone()));
        let sd_clone = shutdown.clone();
        mgr3.set_hooks(TestHooks {
            after_first_chunk: Some(Arc::new(move |_| {
                sd_clone.store(true, Ordering::SeqCst);
            })),
            ..Default::default()
        });
        let snap3 = mgr3
            .start_copy(&hex_id(6), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(snap3.state, "failed");
        assert_eq!(snap3.status, Some(503));
        assert!(!root.join("dst.bin").exists());
        assert!(no_stages_left(&root));

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&other);
    }

    #[test]
    fn b83_copy_disk_full_before_start_and_mid_copy_leaves_no_stage() {
        let root = temp_root("diskfull");
        fs::write(root.join("src.bin"), vec![9u8; 400_000]).unwrap();
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));

        // Pre-flight: not enough space before start.
        mgr.set_hooks(TestHooks {
            free_space_override: Some(Arc::new(|_| Some(100_000))),
            ..Default::default()
        });
        let err = mgr
            .start_copy(&hex_id(7), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap_err();
        assert_eq!(err.status, 507);
        assert_eq!(err.refusal, Some("disk-full"));
        assert_eq!(err.message, "Not enough space on the destination drive.");
        assert!(no_stages_left(&root));

        // Mid-copy disk full: leaves no stage file behind.
        mgr.set_hooks(TestHooks {
            fail_disk_full_after: Some(262_144),
            ..Default::default()
        });
        let snap = mgr
            .start_copy(&hex_id(8), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(snap.state, "failed");
        assert_eq!(snap.status, Some(507));
        assert_eq!(snap.refusal, Some("disk-full"));
        assert_eq!(snap.error.as_deref(), Some("Not enough space on the destination drive."));
        assert!(!root.join("dst.bin").exists());
        assert!(no_stages_left(&root));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn b83_copy_cancel_removes_part_within_a_second_and_done_is_honest() {
        let root = temp_root("cancel");
        fs::write(root.join("src.bin"), vec![5u8; 600_000]).unwrap();
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));

        let (hit_tx, hit_rx) = mpsc::channel();
        let id = hex_id(9);
        let (seen, seen_id) = (Arc::downgrade(&mgr), id.clone());
        mgr.set_hooks(TestHooks {
            after_first_chunk: Some(Arc::new(move |_| {
                let _ = hit_tx.send(());
                // Wait until Cancel has arrived rather than resuming before cancel_copy runs.
                let until = Instant::now() + Duration::from_secs(5);
                while Instant::now() < until {
                    let arrived = seen.upgrade().is_some_and(|m| {
                        m.jobs.lock().unwrap().get(&seen_id).is_some_and(|j| j.cancel.load(Ordering::SeqCst))
                    });
                    if arrived {
                        break;
                    }
                    thread::sleep(Duration::from_millis(1));
                }
            })),
            ..Default::default()
        });

        let mgr_start = mgr.clone();
        let root_start = root.clone();
        let id_start = id.clone();
        let starter = thread::spawn(move || {
            mgr_start.start_copy(&id_start, "pairing a", &root_start, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
        });

        hit_rx.recv_timeout(Duration::from_secs(3)).unwrap();
        let t0 = Instant::now();
        let cancelled = mgr.cancel_copy(&id, "pairing a", false).unwrap();
        assert!(t0.elapsed() < Duration::from_secs(1), "cancel must finish within 1 s");
        assert_eq!(cancelled.state, "cancelled");
        assert!(!root.join("dst.bin").exists());
        assert!(no_stages_left(&root));
        let _ = starter.join().unwrap();

        // Already finished copy: DELETE must truthfully report `done`.
        mgr.set_hooks(TestHooks::default());
        let id2 = hex_id(10);
        let done = mgr
            .start_copy(&id2, "pairing a", &root, "/src.bin", "/dst2.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(done.state, "done");
        let after = mgr.cancel_copy(&id2, "pairing a", false).unwrap();
        assert_eq!(after.state, "done");
        assert!(root.join("dst2.bin").exists());

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn b83_copy_same_start_twice_and_other_iphone_isolation() {
        let root = temp_root("idem");
        fs::write(root.join("src.bin"), vec![4u8; 300_000]).unwrap();
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));

        let id = hex_id(11);
        let first = mgr
            .start_copy(&id, "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(first.state, "done");

        // Same start sent twice returns the same completed job (never 409, never copies twice).
        let second = mgr
            .start_copy(&id, "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(second.state, "done");
        assert_eq!(second.sha256, first.sha256);

        // Another iPhone cannot see or cancel the job.
        assert!(mgr.get_status(&id, "pairing b").is_none());
        assert!(mgr.cancel_copy(&id, "pairing b", false).is_none());
        let steal = mgr
            .start_copy(&id, "pairing b", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap_err();
        assert_eq!(steal.status, 409);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn b83_copy_replace_checks_approved_revision_before_and_after() {
        let root = temp_root("rev");
        let src = root.join("src.bin");
        let dst = root.join("dst.bin");
        fs::write(&src, b"new-content-12345").unwrap();
        fs::write(&dst, b"old-content").unwrap();
        let rev = resource_stamp(&dst, Some(&fs::symlink_metadata(&dst).unwrap()));

        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let ok = mgr
            .start_copy(&hex_id(12), "pairing a", &root, "/src.bin", "/dst.bin", true, Some(&rev), "", Arc::new(|| None))
            .unwrap();
        assert_eq!(ok.state, "done");
        assert_eq!(fs::read(&dst).unwrap(), b"new-content-12345");

        // Stale revision is refused before start with 412 destination-changed.
        let err = mgr
            .start_copy(&hex_id(13), "pairing a", &root, "/src.bin", "/dst.bin", true, Some(&rev), "", Arc::new(|| None))
            .unwrap_err();
        assert_eq!(err.status, 412);
        assert_eq!(err.refusal, Some("destination-changed"));

        // Destination changing mid-copy is refused before publish with 412 destination-changed.
        let rev2 = resource_stamp(&dst, Some(&fs::symlink_metadata(&dst).unwrap()));
        fs::write(&src, vec![6u8; 400_000]).unwrap();
        let dst_clone = dst.clone();
        mgr.set_hooks(TestHooks {
            before_verify: Some(Arc::new(move |_| {
                fs::write(&dst_clone, b"edited-while-copying").unwrap();
            })),
            ..Default::default()
        });
        let mid = mgr
            .start_copy(&hex_id(15), "pairing a", &root, "/src.bin", "/dst.bin", true, Some(&rev2), "", Arc::new(|| None))
            .unwrap();
        assert_eq!(mid.state, "failed");
        assert_eq!(mid.status, Some(412));
        assert_eq!(mid.refusal, Some("destination-changed"));
        assert_eq!(fs::read(&dst).unwrap(), b"edited-while-copying");
        assert!(no_stages_left(&root));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn b83_copy_crash_leftover_found_by_stages_note() {
        let root = temp_root("crash");
        let meta = temp_root("crash-meta");
        fs::write(root.join("src.bin"), vec![8u8; 400_000]).unwrap();
        let stages = Arc::new(Stages::open(Some(&meta)));
        let mgr = Arc::new(CopyManager::with_stages(
            Arc::new(RwLock::new(root.clone())),
            Arc::new(AtomicBool::new(false)),
            stages,
        ));
        mgr.set_hooks(TestHooks {
            simulate_crash_after_first_chunk: true,
            ..Default::default()
        });
        let snap = mgr
            .start_copy(&hex_id(14), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(snap.state, "failed");
        assert!(!no_stages_left(&root), "simulated crash leaves the stage file");

        // Next Companion start discovers the exact noted file by (volume, index) and removes it.
        let stranger = root.join(format!("{COPY_PREFIX}stranger"));
        fs::write(&stranger, b"unnoted").unwrap();
        let next = Stages::open(Some(&meta));
        let left = next.left();
        assert_eq!(left.len(), 1);
        assert_eq!(left[0].size, BUF_SIZE as u64);
        assert_eq!(next.remove(&[left[0].id.clone()]), 1);
        assert!(stranger.exists(), "unnoted file must never be removed by name alone");
        assert!(next.left().is_empty());

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&meta);
    }

    #[test]
    fn b83_copy_corrupted_stage_publishes_nothing() {
        let root = temp_root("corrupt");
        fs::write(root.join("src.bin"), vec![11u8; 400_000]).unwrap();
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        mgr.set_hooks(TestHooks {
            before_verify: Some(Arc::new(|staged| {
                let mut data = fs::read(staged).unwrap();
                data[100] ^= 0xff;
                fs::write(staged, &data).unwrap();
            })),
            ..Default::default()
        });
        let snap = mgr
            .start_copy(&hex_id(16), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(snap.state, "failed");
        assert_eq!(snap.refusal, Some("checksum-mismatch"));
        assert!(!root.join("dst.bin").exists());
        assert!(no_stages_left(&root));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn b83_s32_cancel_all_fails_with_503_not_cancelled() {
        let root = temp_root("cancel-all");
        fs::write(root.join("src.bin"), vec![13u8; 400_000]).unwrap();
        let shutdown = Arc::new(AtomicBool::new(false));
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), shutdown.clone()));
        let (tx, rx) = std::sync::mpsc::channel::<()>();
        let mgr_shutdown = mgr.clone();
        let killer = thread::spawn(move || {
            let _ = rx.recv();
            mgr_shutdown.cancel_all();
        });
        let shutdown_wait = shutdown.clone();
        mgr.set_hooks(TestHooks {
            after_first_chunk: Some(Arc::new(move |_| {
                let _ = tx.send(());
                let deadline = Instant::now() + Duration::from_secs(2);
                while !shutdown_wait.load(Ordering::SeqCst) && Instant::now() < deadline {
                    thread::sleep(Duration::from_millis(2));
                }
            })),
            ..Default::default()
        });
        let snap = mgr
            .start_copy(&hex_id(17), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "32323232323232323232323232323232", Arc::new(|| None))
            .unwrap();
        let _ = killer.join();
        assert_eq!(snap.state, "failed", "Companion shutdown must not end as cancelled");
        assert_eq!(snap.status, Some(503));
        assert_eq!(snap.error.as_deref(), Some("Server is shutting down."));
        assert!(!root.join("dst.bin").exists());
        assert!(no_stages_left(&root));
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn b83_s33_final_check_failure_under_lock_writes_end_log_record() {
        let root = temp_root("final-lock-log");
        fs::write(root.join("src.bin"), vec![19u8; 64_000]).unwrap();
        let live = Arc::new(AtomicBool::new(true));
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let live_drop = live.clone();
        mgr.set_hooks(TestHooks {
            before_publish: Some(Arc::new(move || {
                live_drop.store(false, Ordering::SeqCst);
            })),
            ..Default::default()
        });
        let op = "33333333333333333333333333333333";
        let live_check = live.clone();
        let snap = mgr
            .start_copy(&hex_id(18), "pairing a", &root, "/src.bin", "/dst.bin", false, None, op, Arc::new(move || (!live_check.load(Ordering::SeqCst)).then_some(WITHDRAWN)))
            .unwrap();
        assert_eq!(snap.state, "failed");
        assert_eq!(snap.status, Some(403));
        assert!(!root.join("dst.bin").exists());
        assert!(no_stages_left(&root));
        let rows = crate::nxlog::rows().unwrap();
        let matched = rows.iter().any(|line| {
            serde_json::from_str::<Value>(line).ok().is_some_and(|v| {
                v["operation"].as_str() == Some(op)
                    && v["stage"].as_str() == Some("pc_copy_failed")
                    && v["data"]["reason"].as_str() == Some("access_withdrawn")
            })
        });
        assert!(matched, "final check failure under lock must write pc_copy_failed record");
        let _ = fs::remove_dir_all(&root);
    }

    /// Build 83 (review, 7): a Cancel that reaches the PC before the start is through isn't lost. Fourth review: also when the
    /// iPhone says that the PC can have had this copy (`known`). Then the answer stays open, but the Cancel counts.
    #[test]
    fn b83_review_a_cancel_before_the_start_still_cancels() {
        let root = temp_root("early");
        fs::write(root.join("src.bin"), b"new").unwrap();
        fs::write(root.join("dst.bin"), b"old").unwrap();
        for (n, known) in [(32, false), (42, true)] {
            let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
            let answer = (!known).then_some("cancelled");
            // 1. The Cancel is there first. The network may bring it twice.
            let id = hex_id(n);
            for _ in 0..2 {
                assert_eq!(mgr.cancel_copy(&id, "pairing a", known).map(|s| s.state), answer);
            }
            let snap = mgr.start_copy(&id, "pairing a", &root, "/src.bin", "/dst.bin", true, None, "", Arc::new(|| None)).unwrap();
            assert_eq!(snap.state, "cancelled", "known: {known}");
            assert!(mgr.cancel_copy(&id, "pairing b", known).is_none(), "another iPhone neither sees nor ends it");
            // 2. The Cancel comes while the start still waits for a sleeping disk.
            let id2 = hex_id(n + 1);
            let (other, name) = (mgr.clone(), id2.clone());
            mgr.set_hooks(TestHooks {
                free_space_override: Some(Arc::new(move |_| {
                    assert_eq!(other.cancel_copy(&name, "pairing a", known).map(|s| s.state), answer);
                    None
                })),
                ..Default::default()
            });
            let snap = mgr.start_copy(&id2, "pairing a", &root, "/src.bin", "/dst.bin", true, None, "", Arc::new(|| None)).unwrap();
            assert_eq!(snap.state, "cancelled", "known: {known}");
            assert_eq!(fs::read(root.join("dst.bin")).unwrap(), b"old");
            assert!(no_stages_left(&root));
        }
        let _ = fs::remove_dir_all(&root);
    }

    /// Build 83 (review, 1): only the very file whose bytes were compared gets the name.
    #[test]
    fn b83_review_a_swapped_part_is_never_published() {
        let root = temp_root("swap");
        fs::write(root.join("src.bin"), vec![11u8; 512 * 1024]).unwrap();
        fs::write(root.join("dst.bin"), b"the old file").unwrap();
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        // It's there before the part: Linux gives a new file the number of one that was just deleted, Windows doesn't.
        let other = root.join("other.bin");
        fs::write(&other, b"abc").unwrap();
        let seen: Arc<Mutex<Option<PathBuf>>> = Arc::new(Mutex::new(None));
        let (note, swap) = (seen.clone(), seen);
        mgr.set_hooks(TestHooks {
            before_verify: Some(Arc::new(move |staged: &Path| *note.lock().unwrap() = Some(staged.to_path_buf()))),
            before_publish: Some(Arc::new(move || {
                let staged = swap.lock().unwrap().clone().unwrap();
                fs::remove_file(&staged).unwrap();
                fs::rename(&other, &staged).unwrap();
            })),
            ..Default::default()
        });
        let snap = mgr
            .start_copy(&hex_id(31), "pairing a", &root, "/src.bin", "/dst.bin", true, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(fs::read(root.join("dst.bin")).unwrap(), b"the old file");
        assert_eq!(snap.state, "failed");
        assert_eq!(snap.error.as_deref(), Some("The copy was changed by another program before it was finished. The original was kept."));
        // The file in the part's place belongs to another program, so it stays.
        let left: Vec<_> = fs::read_dir(&root).unwrap().flatten().map(|e| e.path())
            .filter(|p| p.file_name().unwrap().to_string_lossy().starts_with(COPY_PREFIX)).collect();
        assert_eq!(left.len(), 1, "{left:?}");
        assert_eq!(fs::read(&left[0]).unwrap(), b"abc");
        let _ = fs::remove_dir_all(&root);
    }

    /// Build 83 (third review): the file in the part's place may be deleted but not read. Nobody can tell whose it is, so it
    /// stays, and the note stays with it.
    #[test]
    fn b83_review_a_part_nobody_can_read_is_left_alone_with_its_note() {
        let (root, meta) = (temp_root("unread"), temp_root("unread-meta"));
        fs::write(root.join("src.bin"), vec![11u8; 512 * 1024]).unwrap();
        let other = root.join("other.bin");
        fs::write(&other, b"abc").unwrap();
        let mgr = Arc::new(CopyManager::with_stages(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false)),
                                                    Arc::new(Stages::open(Some(&meta)))));
        let held: Arc<Mutex<Option<File>>> = Arc::new(Mutex::new(None));
        let hold = held.clone();
        mgr.set_hooks(TestHooks {
            before_verify: Some(Arc::new(move |staged: &Path| {
                fs::remove_file(staged).unwrap();
                fs::rename(&other, staged).unwrap();
                #[cfg(unix)]
                fs::set_permissions(staged, std::os::unix::fs::PermissionsExt::from_mode(0o000)).unwrap();
                #[cfg(windows)]
                {
                    // Open here in a way that lets others delete it but not read it.
                    use std::os::windows::fs::OpenOptionsExt;
                    *hold.lock().unwrap() = Some(OpenOptions::new().read(true).share_mode(4).open(staged).unwrap());
                }
                #[cfg(not(windows))]
                let _ = &hold;
            })),
            ..Default::default()
        });
        let snap = mgr.start_copy(&hex_id(40), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None)).unwrap();
        assert_eq!(snap.state, "failed");
        assert!(!root.join("dst.bin").exists());
        held.lock().unwrap().take();
        let left: Vec<_> = fs::read_dir(&root).unwrap().flatten().map(|e| e.path())
            .filter(|p| p.file_name().unwrap().to_string_lossy().starts_with(COPY_PREFIX)).collect();
        assert_eq!(left.len(), 1, "it was deleted");
        assert!(fs::read_to_string(meta.join(crate::stages::FILE_NAME)).unwrap().contains(COPY_PREFIX), "the note is gone");
        #[cfg(unix)]
        fs::set_permissions(&left[0], std::os::unix::fs::PermissionsExt::from_mode(0o600)).unwrap();
        assert_eq!(fs::read(&left[0]).unwrap(), b"abc");
        // The next start sees that it isn't the noted file and doesn't offer it.
        assert!(Stages::open(Some(&meta)).left().is_empty());
        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&meta);
    }

    /// Replaces a file, while another program changes a byte of the part that was already read back. `keeps` holds its
    /// file open afterwards, as a program does that isn't finished with it.
    fn changed_while_verifying(tag: &str, id: u8, keeps: bool) -> (CopySnapshot, Vec<u8>, bool) {
        use std::io::{Seek, SeekFrom};
        let root = temp_root(tag);
        fs::write(root.join("src.bin"), vec![11u8; 3 * BUF_SIZE]).unwrap();
        // An older file, as usual: the part gets its date, so a change to the part shows even within one tick of the clock.
        let src = OpenOptions::new().write(true).open(root.join("src.bin")).unwrap();
        src.set_modified(std::time::SystemTime::now() - Duration::from_secs(3600)).unwrap();
        drop(src);
        fs::write(root.join("dst.bin"), b"the old file").unwrap();
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let held: Arc<Mutex<Option<File>>> = Arc::new(Mutex::new(None));
        let hold = held.clone();
        mgr.set_hooks(TestHooks {
            while_verifying: Some(Arc::new(move |staged: &Path| {
                let mut other = OpenOptions::new().write(true).open(staged).unwrap();
                other.seek(SeekFrom::Start(5)).unwrap();
                other.write_all(&[99]).unwrap();
                if keeps {
                    *hold.lock().unwrap() = Some(other);
                }
            })),
            ..Default::default()
        });
        let snap = mgr.start_copy(&hex_id(id), "pairing a", &root, "/src.bin", "/dst.bin", true, None, "", Arc::new(|| None)).unwrap();
        held.lock().unwrap().take();
        let kept = fs::read(root.join("dst.bin")).unwrap();
        let clean = no_stages_left(&root);
        let _ = fs::remove_dir_all(&root);
        (snap, kept, clean)
    }

    /// Build 83 (second review): a byte changed after the check had read it isn't published either.
    #[test]
    fn b83_review_a_part_changed_while_it_is_checked_is_never_published() {
        for (tag, id, keeps) in [("while-a", 36, false), ("while-b", 37, true)] {
            let (snap, kept, clean) = changed_while_verifying(tag, id, keeps);
            assert!(kept == b"the old file", "{tag}: the old file was replaced by {} bytes, state {}", kept.len(), snap.state);
            assert_eq!(snap.state, "failed", "{tag}");
            assert_eq!(snap.error.as_deref(), Some("The copy was changed by another program before it was finished. The original was kept."), "{tag}");
            assert!(clean, "{tag}: the part is gone");
        }
    }

    /// Build 83 (second review): ten minutes after its end the PC forgets a copy. A Cancel that comes then isn't told
    /// "cancelled" when the iPhone already knew the copy; one that overtook its own start still is.
    #[test]
    fn b83_review_a_cancel_for_a_forgotten_copy_gets_no_answer() {
        let root = temp_root("forgotten");
        fs::write(root.join("src.bin"), b"new").unwrap();
        fs::write(root.join("dst.bin"), b"old").unwrap();
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let snap = mgr.start_copy(&hex_id(38), "pairing a", &root, "/src.bin", "/dst.bin", true, None, "", Arc::new(|| None)).unwrap();
        assert_eq!(snap.state, "done");
        assert_eq!(mgr.cancel_copy(&hex_id(38), "pairing a", true).unwrap().state, "done", "still remembered");
        mgr.jobs.lock().unwrap().clear();
        // The same Cancel again: the note that the first one left says nothing about that copy.
        for _ in 0..2 {
            assert!(mgr.cancel_copy(&hex_id(38), "pairing a", true).is_none());
        }
        assert_eq!(fs::read(root.join("dst.bin")).unwrap(), b"new");
        assert_eq!(mgr.cancel_copy(&hex_id(39), "pairing a", false).unwrap().state, "cancelled");
        let _ = fs::remove_dir_all(&root);
    }

    /// Build 83 (fifth review): a big folder leaves thousands of finished copies behind for ten minutes. They never take the
    /// place of a Cancel. With too many Cancels the oldest one goes, not the new one.
    #[test]
    fn b83_review_a_cancel_is_remembered_after_any_number_of_copies() {
        let root = temp_root("many");
        fs::write(root.join("src.bin"), b"new").unwrap();
        fs::write(root.join("dst.bin"), b"old").unwrap();
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let start = |id: &str| {
            mgr.start_copy(id, "pairing a", &root, "/src.bin", "/dst.bin", true, None, "", Arc::new(|| None)).unwrap().state
        };
        let note = |n: usize| CopyJob::cancelled_before_start(&format!("{n:032x}"), "pairing a");
        let keep = |job: CopyJob| mgr.jobs.lock().unwrap().insert(job.id.clone(), Arc::new(job));
        for n in 0..2 * MAX_EARLY_CANCELS {
            let mut done = note(0x10000 + n);
            done.params.from_norm = "/small.txt".into();
            done.state = Mutex::new(JobInner { status: CopyStatus::Done { sha256: String::new() }, ended_at: Some(Instant::now()) });
            keep(done);
        }
        for (n, known) in [(50, false), (52, true)] {
            let answer = (!known).then_some("cancelled");
            // 1. The Cancel is there first.
            assert_eq!(mgr.cancel_copy(&hex_id(n), "pairing a", known).map(|s| s.state), answer);
            assert_eq!(start(&hex_id(n)), "cancelled", "known: {known}");
            // 2. It comes while the start still waits for a sleeping disk.
            let (other, name) = (mgr.clone(), hex_id(n + 1));
            mgr.set_hooks(TestHooks {
                free_space_override: Some(Arc::new(move |_| {
                    assert_eq!(other.cancel_copy(&name, "pairing a", known).map(|s| s.state), answer);
                    None
                })),
                ..Default::default()
            });
            assert_eq!(start(&hex_id(n + 1)), "cancelled", "known: {known}");
            mgr.set_hooks(TestHooks::default());
        }
        // 3. Too many Cancels.
        for n in 0..MAX_EARLY_CANCELS {
            keep(note(0x20000 + n));
        }
        assert_eq!(mgr.cancel_copy(&hex_id(54), "pairing a", false).map(|s| s.state), Some("cancelled"));
        assert_eq!(start(&hex_id(54)), "cancelled");
        assert!(mgr.get_status(&hex_id(50), "pairing a").is_none(), "the oldest one is gone");
        assert_eq!(fs::read(root.join("dst.bin")).unwrap(), b"old");
        assert!(no_stages_left(&root));
        let _ = fs::remove_dir_all(&root);
    }

    /// Build 83 (review, 1): a virus scanner may touch the part's time. The same bytes are still the right copy.
    #[test]
    fn b83_review_a_part_with_only_another_time_is_published() {
        let root = temp_root("touch");
        let data = vec![12u8; 300_000];
        fs::write(root.join("src.bin"), &data).unwrap();
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let seen: Arc<Mutex<Option<PathBuf>>> = Arc::new(Mutex::new(None));
        let (note, touch) = (seen.clone(), seen);
        mgr.set_hooks(TestHooks {
            before_verify: Some(Arc::new(move |staged: &Path| *note.lock().unwrap() = Some(staged.to_path_buf()))),
            before_publish: Some(Arc::new(move || {
                let staged = touch.lock().unwrap().clone().unwrap();
                OpenOptions::new().write(true).open(&staged).unwrap().set_modified(UNIX_EPOCH + Duration::from_secs(1_600_000_000)).unwrap();
            })),
            ..Default::default()
        });
        let snap = mgr
            .start_copy(&hex_id(34), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None))
            .unwrap();
        assert_eq!(snap.state, "done");
        assert_eq!(fs::read(root.join("dst.bin")).unwrap(), data);
        let _ = fs::remove_dir_all(&root);
    }

    /// Build 83 (review, 4): the file that was looked at is the file that is copied.
    #[test]
    fn b83_review_a_source_replaced_before_the_copy_begins_is_refused() {
        let root = temp_root("early-src");
        let src = root.join("src.bin");
        fs::write(&src, vec![5u8; 512 * 1024]).unwrap();
        let mgr = Arc::new(CopyManager::new(Arc::new(RwLock::new(root.clone())), Arc::new(AtomicBool::new(false))));
        let other = src.clone();
        mgr.set_hooks(TestHooks {
            free_space_override: Some(Arc::new(move |_| {
                fs::write(&other, b"x").unwrap();
                None
            })),
            ..Default::default()
        });
        let snap = mgr.start_copy(&hex_id(35), "pairing a", &root, "/src.bin", "/dst.bin", false, None, "", Arc::new(|| None)).unwrap();
        assert_eq!((snap.state, snap.refusal), ("failed", Some("source-changed")));
        assert!(!root.join("dst.bin").exists());
        let _ = fs::remove_dir_all(&root);
    }
}
