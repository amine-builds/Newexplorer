//! Build 76 (NX076-03, 04, 06): the PC's Testing tab. Benchmarks and Auto optimize for the one engine
//! this PC starts and owns: sending files to the iPhone in pieces (`pc_upload_v2`). Engines the iPhone
//! starts are tested and tuned in the iPhone's own Testing tab; saving to this PC is sequential and
//! has nothing to tune.
//!
//! Every run copies test files this PC made (bench.rs) into a hidden folder the iPhone owns, with the
//! real copy job, then checks the copy file by file. Nothing here runs on its own: only Start does,
//! and only one run at a time. Nothing changes the saved settings except Apply.

use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::bench::{self, Payload, Spec, Stage};
use crate::optimize::{self, Ending, Optimizer, Outcome};
use crate::tuning::{Limits, Profile, Route, Scope, Workload, ENGINE_PC_UPLOAD_V2};

/// History kept, newest first.
pub const HISTORY: usize = 40;
pub const HISTORY_FILE: &str = "bench-history.json";

/// The iPhone being tested, as the copy engine sees it now.
#[derive(Clone, Debug, PartialEq)]
pub struct Target {
    pub peer: String,
    pub route: Route,
    pub limits: Limits,
    /// The iPhone app's build; saved settings belong to it (B76-07).
    pub peer_build: Option<u64>,
}

impl Target {
    pub fn scope(&self, workload: Workload) -> Scope {
        Scope { peer: self.peer.clone(), route: self.route, direction: "send", engine: ENGINE_PC_UPLOAD_V2, workload }
    }
}

/// One trial copy: its outcome for the optimizer and what to show.
#[derive(Clone, Debug, PartialEq)]
pub struct TrialRun {
    pub outcome: Outcome,
    pub bytes: u64,
    pub secs: f64,
    /// Independent manifest reply received, before removing the test directory.
    pub audited: Option<Instant>,
}

/// What runs the copies. The real one (usb_bridge.rs) talks to the iPhone; tests use a stand-in.
pub trait Runner: Send + Sync {
    /// The connected iPhone that can be tested, or why not.
    fn target(&self) -> Result<Target, String>;
    /// Where this PC writes its test files.
    fn base(&self) -> Option<PathBuf>;
    /// Opens a test session on the iPhone for trials of up to `bytes`; returns its id.
    fn begin(&self, bytes: u64) -> Result<String, String>;
    /// Copies `payload` with `profile` into a fresh test folder on the iPhone, checks it, removes it.
    fn trial(&self, session: &str, payload: &Payload, profile: Profile, trial: &str, stop: &AtomicBool) -> TrialRun;
    /// Closes the session; the iPhone removes its test folders.
    fn end(&self, session: &str);
}

fn now_secs() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

fn profile_words(p: &Profile) -> Value {
    p.to_json()
}

fn speed(bytes: u64, secs: f64) -> Option<f64> {
    (secs > 0.0 && bytes > 0).then(|| bytes as f64 / secs / 1_000_000.0)
}

/// A recommendation waiting for Apply.
#[derive(Clone, Debug, PartialEq)]
struct Recommendation {
    id: String,
    scope: Scope,
    limits: Limits,
    /// The setting the runs were compared with; Apply refuses if it changed since.
    baseline: Profile,
    /// The iPhone build the runs were made with; Apply refuses after an update (B76-07).
    peer_build: Option<u64>,
    profile: Profile,
    gain: f64,
}

#[derive(Default)]
struct Inner {
    /// The run in progress: its id, kind, what it's doing now and its Stop.
    active: Option<(String, &'static str, String, Arc<AtomicBool>)>,
    /// The optimizer's measurements while it runs and after.
    optimize: Option<Value>,
    recommendation: Option<Recommendation>,
    last: Option<Value>,
    history: Vec<Value>,
}

/// The PC's Testing state.
pub struct Testing {
    path: Option<PathBuf>,
    inner: Mutex<Inner>,
    /// Test files are written this many times smaller (1 outside tests); choices still use the real sizes.
    shrink: u64,
}

impl Testing {
    pub fn in_memory() -> Testing {
        Testing { path: None, inner: Mutex::new(Inner::default()), shrink: 1 }
    }

    /// History is kept in `dir/bench-history.json`: kinds, routes, workloads, settings and numbers only.
    pub fn open(dir: &std::path::Path) -> Testing {
        let path = dir.join(HISTORY_FILE);
        let history = std::fs::read(&path).ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .and_then(|v| v.as_array().cloned())
            .unwrap_or_default()
            .into_iter().filter(Value::is_object).take(HISTORY).collect();
        Testing { path: Some(path), inner: Mutex::new(Inner { history, ..Default::default() }), shrink: 1 }
    }

    fn made(&self, spec: Spec) -> Spec {
        Spec { each: (spec.each / self.shrink).max(1), ..spec }
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, Inner> {
        self.inner.lock().unwrap_or_else(|p| p.into_inner())
    }

    fn remember(&self, entry: Value) {
        let mut inner = self.lock();
        inner.history.insert(0, entry.clone());
        inner.history.truncate(HISTORY);
        inner.last = Some(entry);
        if let Some(path) = &self.path {
            let body = serde_json::to_vec(&inner.history).unwrap_or_default();
            let tmp = path.with_extension("json.tmp");
            if std::fs::write(&tmp, body).is_ok() {
                let _ = std::fs::rename(&tmp, path);
            }
        }
    }

    fn say(&self, id: &str, what: &str) {
        if let Some(a) = self.lock().active.as_mut().filter(|a| a.0 == id) {
            a.2 = what.to_string();
        }
    }

    pub fn busy(&self) -> bool {
        self.lock().active.is_some()
    }

    /// Stops the run in progress (it removes its test files on the way out).
    pub fn stop(&self) -> bool {
        match &self.lock().active {
            Some(a) => {
                a.3.store(true, Ordering::Relaxed);
                true
            }
            None => false,
        }
    }

    pub fn clear_history(&self) {
        let mut inner = self.lock();
        inner.history.clear();
        inner.last = None;
        if let Some(path) = &self.path {
            let _ = std::fs::remove_file(path);
        }
    }

    /// Everything the tab shows about runs: the one in progress, the last result, the optimizer's
    /// measurements, a recommendation waiting for Apply, and the history.
    pub fn json(&self) -> Value {
        let inner = self.lock();
        json!({
            "running": inner.active.as_ref().map(|a| json!({"id": a.0, "kind": a.1, "doing": a.2})),
            "last": inner.last,
            "optimize": inner.optimize,
            "recommendation": inner.recommendation.as_ref().map(|r| json!({
                "id": r.id, "route": r.scope.route.word(), "workload": r.scope.workload.word(),
                "baseline": profile_words(&r.baseline), "profile": profile_words(&r.profile), "gain": r.gain,
            })),
            "history": inner.history,
        })
    }

    fn begin_run(&self, kind: &'static str) -> Result<(String, Arc<AtomicBool>), String> {
        let mut inner = self.lock();
        if inner.active.is_some() {
            return Err("A test is already running.".into());
        }
        let id = bench::new_id().map_err(|_| "Random data couldn't be made.".to_string())?;
        let stop = Arc::new(AtomicBool::new(false));
        inner.active = Some((id.clone(), kind, "Preparing test files".into(), stop.clone()));
        if kind == "optimize" {
            inner.optimize = None;
            inner.recommendation = None;
        }
        Ok((id, stop))
    }

    fn end_run(&self, id: &str) {
        let mut inner = self.lock();
        if inner.active.as_ref().is_some_and(|a| a.0 == id) {
            inner.active = None;
        }
    }

    /// Checks a Start: a known workload, an iPhone that can be tested on the route asked for, and no
    /// other run. Returns the workload and the target.
    fn check_start(&self, runner: &dyn Runner, workload: &str, route: Route) -> Result<(Spec, Target), String> {
        let spec = bench::spec(workload).filter(|s| !bench::optimize_only(s.id)).ok_or("Choose a workload.")?;
        let target = runner.target()?;
        if target.route != route {
            return Err(match route {
                Route::Wifi => "The iPhone is connected by cable now. Unplug the cable to test Wi-Fi.".into(),
                Route::Usb => "The iPhone is on Wi-Fi now. Connect the cable to test USB.".into(),
            });
        }
        if target.limits.fixed_reason.is_some() {
            return Err("This iPhone doesn't take files in pieces, so there's nothing to test or tune. Update NewExplorer on the iPhone.".into());
        }
        if self.busy() {
            return Err("A test is already running.".into());
        }
        Ok((spec, target))
    }

    /// Starts one benchmark run of `workload` with `profile` (None: the setting used now).
    pub fn start_bench(self: &Arc<Self>, runner: Arc<dyn Runner>, workload: &str, route: Route, profile: Option<Profile>) -> Result<String, String> {
        let action = Instant::now();
        let (spec, target) = self.check_start(&*runner, workload, route)?;
        let scope = target.scope(spec.workload());
        let profile = profile.unwrap_or_else(|| crate::tuning::store().snapshot(&scope, &target.limits, target.peer_build).as_profile());
        crate::tuning::check_profile(&target.limits, profile, spec.workload())?;
        let (id, stop) = self.begin_run("bench")?;
        let me = self.clone();
        let run_id = id.clone();
        std::thread::spawn(move || {
            let entry = me.bench_now(&*runner, &run_id, spec, &target, profile, &stop, action);
            me.remember(entry);
            me.end_run(&run_id);
        });
        Ok(id)
    }

    fn bench_now(&self, runner: &dyn Runner, id: &str, spec: Spec, target: &Target, profile: Profile, stop: &AtomicBool, action: Instant) -> Value {
        let base = json!({"at": now_secs(), "kind": "bench", "initiator": "pc", "direction": "send", "route": target.route.word(),
                          "workload": spec.id, "bytes_planned": spec.total(), "profile": profile_words(&profile)});
        let fail = |why: &str| { let mut e = base.clone(); e["result"] = json!("failed"); e["why"] = json!(why); e };
        if bench::resources().1 { return fail("Low available memory on this PC.") }
        let Some(dir) = runner.base() else { return fail("Tests aren't available on this PC.") };
        let payload = match Payload::make(&dir, self.made(spec), &|| stop.load(Ordering::Relaxed) || bench::resources().1) {
            Ok(p) => p,
            Err(why) => return fail(&why),
        };
        self.say(id, "Opening the test folder on the iPhone");
        let session = match runner.begin(spec.total()) {
            Ok(s) => s,
            Err(why) => return fail(&why),
        };
        self.say(id, "Copying and checking");
        let trial = bench::new_id().unwrap_or_default();
        let mut run = runner.trial(&session, &payload, profile, &trial, stop);
        runner.end(&session);
        drop(payload);
        let mut e = base;
        let (peak, pressure) = bench::resources();
        e["peak_working_set"] = json!(peak);
        e["memory_pressure"] = json!(pressure);
        let stopped = stop.load(Ordering::Relaxed);
        if matches!(run.outcome, Outcome::Done { .. }) && (pressure || stopped) {
            run.outcome = Outcome::Excluded(if stopped { "Stopped." } else { "Low available memory on this PC." }.into());
        }
        if let (Outcome::Done { .. }, Some(end)) = (&run.outcome, run.audited) {
            let elapsed = end.duration_since(action).as_secs_f64();
            // Includes fixture preparation. Leave the optimizer's engine interval unchanged.
            e["action_verified_secs"] = json!(elapsed);
            crate::nxlog::event("trial_action_verified", &trial, json!({
                "elapsed_ms": (elapsed * 1000.0) as u64, "bytes": run.bytes,
                "peak_working_set": peak, "memory_pressure": pressure
            }));
        }
        e["secs"] = json!(run.secs);
        e["bytes"] = json!(run.bytes);
        match run.outcome {
            Outcome::Done { bytes, secs, .. } => {
                e["result"] = json!("done");
                e["mb_s"] = json!(speed(bytes, secs));
            }
            Outcome::Excluded(why) => {
                e["result"] = json!(if stopped { "stopped" } else { "inconclusive" });
                e["why"] = json!(why);
            }
            Outcome::IntegrityFailed => {
                e["result"] = json!("failed");
                e["why"] = json!("A copied test file didn't match.");
            }
            Outcome::Refused(why) => {
                e["result"] = json!("failed");
                e["why"] = json!(why);
            }
        }
        e
    }

    /// Starts Auto optimize on `workload` (a quick one; confirmation uses the matching longer one).
    pub fn start_optimize(self: &Arc<Self>, runner: Arc<dyn Runner>, workload: &str, route: Route) -> Result<String, String> {
        let (spec, target) = self.check_start(&*runner, workload, route)?;
        if spec.stage != Stage::Screen {
            return Err("Auto optimize starts with a quick workload.".into());
        }
        let scope = target.scope(spec.workload());
        let current = crate::tuning::store().snapshot(&scope, &target.limits, target.peer_build).as_profile();
        let (id, stop) = self.begin_run("optimize")?;
        let me = self.clone();
        let run_id = id.clone();
        std::thread::spawn(move || {
            let entry = me.optimize_now(&*runner, &run_id, spec, &target, current, &stop);
            me.remember(entry);
            me.end_run(&run_id);
        });
        Ok(id)
    }

    fn optimize_now(&self, runner: &dyn Runner, id: &str, screen: Spec, target: &Target, current: Profile, stop: &AtomicBool) -> Value {
        let workload = screen.workload();
        let confirm = bench::confirm_for(&screen);
        let (small_quick, small_confirm) = bench::optimize_specs(workload, optimize::Sizes::Small);
        let check = bench::spec("speed_check").expect("the speed check workload");
        let scope = target.scope(workload);
        let largest_for = |sizes: optimize::Sizes| {
            let (q, c) = bench::optimize_specs(workload, sizes);
            q.each.max(c.each)
        };
        // Build 80 (NX080-06 c): the speed is measured first; the candidates for small sizes are kept for a slow link.
        let normal = optimize::candidates(&target.limits, current, largest_for(optimize::Sizes::Normal), screen.files as usize);
        let small = optimize::candidates(&target.limits, current, largest_for(optimize::Sizes::Small), small_quick.files as usize);
        let mut opt = Optimizer::with_speed_check(current, normal, small);
        let base = json!({"at": now_secs(), "kind": "optimize", "initiator": "pc", "direction": "send", "route": target.route.word(),
                          "workload": screen.id, "confirm_workload": confirm.id, "profile": profile_words(&current)});
        let fail = |why: &str| { let mut e = base.clone(); e["result"] = json!("failed"); e["why"] = json!(why); e };
        if bench::resources().1 { return fail("Low available memory on this PC.") }
        let Some(dir) = runner.base() else { return fail("Tests aren't available on this PC.") };
        // The test files of each workload, made the first time a run needs them.
        let mut payloads: Vec<Payload> = Vec::new();
        self.say(id, "Opening the test folder on the iPhone");
        let session = match runner.begin(screen.total().max(confirm.total()).max(small_quick.total()).max(small_confirm.total())) {
            Ok(s) => s,
            Err(why) => return fail(&why),
        };
        let publish = |opt: &Optimizer| self.lock().optimize = Some(opt.to_json(&target.limits, largest_for(opt.sizes())));
        publish(&opt);
        let mut failed = None;
        // Build 80 (NX080-06 d): the real time of the runs so far, against what the measured speed expected for them.
        let (mut real, mut expected) = (0.0f64, 0.0f64);
        while let Some(step) = opt.next() {
            if stop.load(Ordering::Relaxed) || bench::resources().1 {
                opt.stop();
                break;
            }
            let (quick, long) = bench::optimize_specs(workload, opt.sizes());
            let spec = if step.measure { check } else if step.confirm { long } else { quick };
            if !payloads.iter().any(|p| p.spec.id == spec.id) {
                self.say(id, if step.confirm { "Preparing longer test files" } else { "Preparing test files" });
                // The speed check's file isn't needed after it.
                payloads.retain(|p| p.spec.id != check.id);
                match Payload::make(&dir, self.made(spec), &|| stop.load(Ordering::Relaxed) || bench::resources().1) {
                    Ok(p) => payloads.push(p),
                    Err(why) => {
                        failed = Some(why);
                        opt.stop();
                        break;
                    }
                }
            }
            let payload = payloads.iter().find(|p| p.spec.id == spec.id).unwrap();
            let left = opt.runs_left();
            let minutes = opt.speed().map(|speed| optimize::minutes_left(speed, quick.total(), long.total(), left, real, expected));
            self.say(id, &optimize::status_line(step, opt.runs() + 1, opt.runs() + left.0 + left.1, &optimize::setting_words(&target.limits, step.profile), minutes));
            let trial = bench::new_id().unwrap_or_default();
            let run = runner.trial(&session, payload, step.profile, &trial, stop);
            if stop.load(Ordering::Relaxed) || bench::resources().1 {
                opt.stop();
                break;
            }
            if let (false, Some(speed)) = (step.measure, opt.speed()) {
                real += run.secs.max(0.0);
                expected += optimize::expected_secs(speed, spec.total());
            }
            opt.record(step, run.outcome);
            publish(&opt);
        }
        runner.end(&session);
        drop(payloads);
        publish(&opt);
        let (quick, long) = bench::optimize_specs(workload, opt.sizes());
        let mut end = json!({
            "reason": end_word(opt.ending()), "runs": opt.runs(),
            "speed_kbs": opt.speed().map(|s| (s / 1000.0).round() as u64), "workload": quick.id,
        });
        // Build 80 (R1-04): the recommended setting, in numbers (0 = default), for the report's last search.
        if let Some(Ending::Recommend { profile, .. }) = opt.ending() {
            end["chunk"] = json!(match profile.chunk { crate::tuning::ChunkChoice::Fixed(c) => c, _ => 0 });
            end["workers"] = json!(match profile.workers { crate::tuning::WorkerChoice::Fixed(w) => w, _ => 0 });
            end["adaptive"] = json!(profile.chunk == crate::tuning::ChunkChoice::Adaptive);
        }
        crate::nxlog::event("optimize_end", "", end);
        let mut e = base;
        e["runs"] = json!(opt.runs());
        // The history keeps the workload the run was started with; the sizes the speed asked for are beside it.
        e["sizes"] = json!(match opt.sizes() { optimize::Sizes::Normal => "normal", optimize::Sizes::Small => "small" });
        e["used_workloads"] = json!([quick.id, long.id]);
        e["speed"] = json!(opt.speed().map(|s| s / 1_000_000.0));
        if let Some(why) = failed {
            e["result"] = json!("failed");
            e["why"] = json!(why);
            return e;
        }
        match opt.ending() {
            Some(Ending::Recommend { profile, verdict }) => {
                e["result"] = json!("recommend");
                e["recommended"] = json!(profile_words(profile));
                e["gain"] = json!(verdict.median_gain);
                let rec = Recommendation { id: id.to_string(), scope, limits: target.limits.clone(), baseline: current, peer_build: target.peer_build, profile: *profile, gain: verdict.median_gain };
                self.lock().recommendation = Some(rec);
            }
            Some(Ending::Keep(why)) => {
                e["result"] = json!("keep");
                e["why"] = json!(why);
            }
            Some(Ending::Failed(why)) => {
                e["result"] = json!("failed");
                e["why"] = json!(why);
            }
            Some(Ending::Stopped) | None => {
                e["result"] = json!("stopped");
                e["why"] = json!("Stopped. Your settings are unchanged.");
            }
        }
        e
    }

    /// Applies the recommendation, at once and whole, for the next copy, and turns Advanced on in the
    /// same write (B76-06). Refused, changing nothing, when it is stale: the setting it was compared with
    /// is no longer the one in use, another iPhone, route or iPhone build is in use, or a test runs.
    pub fn apply_recommendation(&self, id: &str, target: &Target) -> Result<(), String> {
        let rec = self.lock().recommendation.clone().ok_or("There's no recommendation to apply.")?;
        if rec.id != id {
            return Err("That recommendation is out of date. Run Auto optimize again.".into());
        }
        if self.busy() {
            return Err("Wait for the test to finish.".into());
        }
        if target.peer != rec.scope.peer || target.route != rec.scope.route || target.limits != rec.limits {
            return Err("A different iPhone or connection is in use now. Run Auto optimize again.".into());
        }
        if target.peer_build != rec.peer_build {
            return Err("NewExplorer on the iPhone was updated since the test. Run Auto optimize again.".into());
        }
        crate::tuning::store().apply_and_enable(&rec.scope, &rec.limits, rec.peer_build, rec.baseline, rec.profile, "optimized")?;
        self.lock().recommendation = None;
        Ok(())
    }

    /// Drops the recommendation; the settings stay as they are.
    pub fn discard_recommendation(&self) {
        self.lock().recommendation = None;
    }
}

static TESTING: std::sync::OnceLock<Arc<Testing>> = std::sync::OnceLock::new();

pub fn init(dir: &std::path::Path) {
    let _ = TESTING.set(Arc::new(Testing::open(dir)));
}

pub fn testing() -> Arc<Testing> {
    TESTING.get_or_init(|| Arc::new(Testing::in_memory())).clone()
}

/// Build 80 (NX080-06): how a search ended, in one word for the diagnostic record.
fn end_word(ending: Option<&Ending>) -> &'static str {
    match ending {
        Some(Ending::Recommend { .. }) => "recommend",
        Some(Ending::Keep(why)) if why == optimize::CURRENT_NO_GOOD => "no_good_run",
        Some(Ending::Keep(why)) if why.starts_with("This connection is too slow") => "too_slow",
        Some(Ending::Keep(_)) => "keep",
        Some(Ending::Failed(_)) => "failed",
        Some(Ending::Stopped) | None => "stopped",
    }
}

/// The workloads the tab offers, with sizes, so the user sees what a run will write before Start.
pub fn workloads_json() -> Value {
    Value::Array(bench::SPECS.iter().filter(|s| !bench::optimize_only(s.id)).map(|s| {
        let mut v = s.to_json();
        let confirm = (s.stage == Stage::Screen).then(|| bench::confirm_for(s));
        v["confirm"] = json!(confirm.map(|c| c.id));
        // Space needed on each side at once: the files sent and one copy of them.
        v["space"] = json!(s.total().max(confirm.map_or(0, |c| c.total())));
        v
    }).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tuning::{limits_for, ChunkChoice, WorkerChoice, MIB};

    struct FakeRunner {
        base: PathBuf,
        route: Route,
        fast: Profile,
        sessions: Mutex<Vec<String>>,
        trials: Mutex<Vec<(Profile, u64)>>,
        broken: bool,
        excluded: AtomicBool,
        refused: AtomicBool,
        build: Mutex<u64>,
    }

    impl Runner for FakeRunner {
        fn target(&self) -> Result<Target, String> {
            Ok(Target { peer: "PHONE-A".into(), route: self.route, limits: limits_for(ENGINE_PC_UPLOAD_V2, &|f| f == "upload-v2"), peer_build: Some(*self.build.lock().unwrap()) })
        }
        fn base(&self) -> Option<PathBuf> {
            Some(self.base.clone())
        }
        fn begin(&self, _bytes: u64) -> Result<String, String> {
            self.sessions.lock().unwrap().push("open".into());
            Ok("s1".into())
        }
        fn trial(&self, _s: &str, payload: &Payload, profile: Profile, _t: &str, _stop: &AtomicBool) -> TrialRun {
            assert!(payload.dir.exists() && payload.items().iter().all(|p| p.exists()));
            self.trials.lock().unwrap().push((profile, payload.spec.total()));
            if self.broken {
                return TrialRun { outcome: Outcome::IntegrityFailed, bytes: 0, secs: 1.0, audited: None };
            }
            if self.refused.load(Ordering::Relaxed) {
                return TrialRun { outcome: Outcome::Refused("The iPhone refused the test copy (HTTP 403).".into()), bytes: 0, secs: 0.1, audited: None };
            }
            if self.excluded.load(Ordering::Relaxed) {
                return TrialRun { outcome: Outcome::Excluded("Pressure".into()), bytes: payload.spec.total(), secs: 1.0, audited: Some(Instant::now()) };
            }
            let secs = payload.spec.total() as f64 / if profile == self.fast { 130e6 } else { 100e6 };
            let adapted = profile.chunk == crate::tuning::ChunkChoice::Adaptive;
            TrialRun { outcome: Outcome::Done { bytes: payload.spec.total(), secs, adapted }, bytes: payload.spec.total(), secs, audited: Some(Instant::now()) }
        }
        fn end(&self, _s: &str) {
            self.sessions.lock().unwrap().push("closed".into());
        }
    }

    fn runner(name: &str, fast: Profile, broken: bool) -> Arc<FakeRunner> {
        let base = std::env::temp_dir().join(format!("nx-testing-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        Arc::new(FakeRunner { base, route: Route::Usb, fast, sessions: Mutex::new(Vec::new()), trials: Mutex::new(Vec::new()), broken, excluded: AtomicBool::new(false), refused: AtomicBool::new(false), build: Mutex::new(76) })
    }

    fn wait(t: &Testing) {
        for _ in 0..600 {
            if !t.busy() {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        panic!("the run didn't end");
    }

    fn two_mb() -> Profile {
        Profile { chunk: ChunkChoice::Fixed(2 * MIB), workers: WorkerChoice::Fixed(4) }
    }

    #[test]
    fn start_checks_route_workload_and_one_run_at_a_time() {
        let t = Arc::new(Testing::in_memory());
        let r = runner("checks", Profile::DEFAULT, false);
        assert!(t.start_bench(r.clone(), "nope", Route::Usb, None).is_err());
        let wifi = t.start_bench(r.clone(), "screen_one", Route::Wifi, None).unwrap_err();
        assert!(wifi.contains("Unplug the cable"), "{wifi}");
        assert!(t.start_optimize(r.clone(), "confirm_one", Route::Usb).is_err());
        let bad = Profile { chunk: ChunkChoice::Fixed(8 * MIB), workers: WorkerChoice::Default };
        assert!(t.start_bench(r.clone(), "screen_one", Route::Usb, Some(bad)).is_err(), "8 MB isn't offered");
        assert!(!t.busy());
        let _ = std::fs::remove_dir_all(&r.base);
    }

    #[test]
    fn b77_verified_but_excluded_has_no_action_score() {
        let dir = std::env::temp_dir().join(crate::bench::new_id().unwrap());
        std::fs::create_dir_all(&dir).unwrap();
        let t = Arc::new(Testing { shrink: 4096, ..Testing::open(&dir) });
        let r = runner("excluded", Profile::DEFAULT, false);
        r.excluded.store(true, Ordering::Relaxed);
        t.start_bench(r.clone(), "screen_one", Route::Usb, None).unwrap();
        wait(&t);
        let v = t.json();
        assert_eq!(v["last"]["result"], "inconclusive");
        assert!(v["last"]["mb_s"].is_null() && v["last"]["action_verified_secs"].is_null());
        let _ = std::fs::remove_dir_all(&r.base);
        let _ = std::fs::remove_dir_all(dir);
    }

    /// NX079-08: a refused test ends after one copy with its reason, in a benchmark and in Auto optimize, and
    /// the test folder on the iPhone is closed either way.
    #[test]
    fn b79_a_refused_test_stops_after_one_copy_and_says_why() {
        let t = Arc::new(Testing { shrink: 4096, ..Testing::in_memory() });
        let r = runner("refused", Profile::DEFAULT, false);
        r.refused.store(true, Ordering::Relaxed);
        t.start_bench(r.clone(), "screen_one", Route::Usb, None).unwrap();
        wait(&t);
        let v = t.json();
        assert_eq!((v["last"]["result"].as_str(), v["last"]["why"].as_str()), (Some("failed"), Some("The iPhone refused the test copy (HTTP 403).")));
        t.start_optimize(r.clone(), "screen_batch", Route::Usb).unwrap();
        wait(&t);
        let v = t.json();
        // Build 80 (NX080-06 c): the one copy is the speed check, which isn't counted as a run.
        assert_eq!((v["last"]["result"].as_str(), v["last"]["runs"].as_u64()), (Some("failed"), Some(0)));
        assert!(v["last"]["why"].as_str().unwrap().contains("HTTP 403") && v["recommendation"].is_null());
        assert_eq!(r.trials.lock().unwrap().len(), 2);
        assert_eq!(r.sessions.lock().unwrap().iter().filter(|s| *s == "closed").count(), 2);
        let _ = std::fs::remove_dir_all(&r.base);
    }

    #[test]
    fn a_benchmark_copies_checks_records_and_cleans_up() {
        let dir = std::env::temp_dir().join(format!("nx-testing-hist-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let t = Arc::new(Testing { shrink: 4096, ..Testing::open(&dir) });
        let r = runner("bench", Profile::DEFAULT, false);
        t.start_bench(r.clone(), "screen_one", Route::Usb, None).unwrap();
        assert!(t.start_bench(r.clone(), "screen_one", Route::Usb, None).is_err(), "one at a time");
        wait(&t);
        let v = t.json();
        assert_eq!(v["last"]["result"], "done");
        assert!(v["last"]["mb_s"].as_f64().unwrap() > 90.0);
        assert!(v["last"]["action_verified_secs"].is_number());
        assert_eq!(*r.sessions.lock().unwrap(), vec!["open".to_string(), "closed".to_string()]);
        // The test files are gone, and the history survives a restart without any path.
        assert_eq!(std::fs::read_dir(&r.base).unwrap().count(), 0);
        let again = Testing::open(&dir);
        assert_eq!(again.json()["history"].as_array().unwrap().len(), 1);
        let text = std::fs::read_to_string(dir.join(HISTORY_FILE)).unwrap();
        assert!(!text.contains(&*r.base.to_string_lossy()) && !text.contains(":\\\\") && !text.contains("/tmp"));
        again.clear_history();
        assert!(!dir.join(HISTORY_FILE).exists());
        let _ = std::fs::remove_dir_all(&r.base);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn auto_optimize_recommends_and_apply_is_atomic_and_never_stale() {
        let t = Arc::new(Testing { shrink: 4096, ..Testing::in_memory() });
        let r = runner("opt", two_mb(), false);
        t.start_optimize(r.clone(), "screen_batch", Route::Usb).unwrap();
        wait(&t);
        let v = t.json();
        assert_eq!(v["last"]["result"], "recommend", "{v}");
        let rec_id = v["recommendation"]["id"].as_str().unwrap().to_string();
        // Confirmation runs used the longer workload, never the screening one.
        let trials = r.trials.lock().unwrap().clone();
        let confirm_total = t.made(bench::spec("confirm_batch").unwrap()).total();
        assert_eq!(trials.iter().filter(|(_, b)| *b == confirm_total).count(), optimize::PAIRS * 2);
        // Nothing was saved yet.
        let target = r.target().unwrap();
        let scope = target.scope(Workload::Batch);
        let store = crate::tuning::store();
        assert_eq!(store.snapshot(&scope, &target.limits, target.peer_build).as_profile(), Profile::DEFAULT);
        // A different route, iPhone build or an old id is refused, and changes nothing (Advanced stays off).
        let other = Target { route: Route::Wifi, ..target.clone() };
        assert!(t.apply_recommendation(&rec_id, &other).is_err());
        let updated = Target { peer_build: Some(77), ..target.clone() };
        assert!(t.apply_recommendation(&rec_id, &updated).unwrap_err().contains("updated"));
        assert!(t.apply_recommendation("0", &target).is_err());
        assert!(!store.saved().advanced);
        // The right one applies and turns Advanced on in the same write.
        t.apply_recommendation(&rec_id, &target).unwrap();
        assert!(store.saved().advanced);
        assert_eq!(store.snapshot(&scope, &target.limits, target.peer_build).as_profile(), two_mb());
        // Once applied it is gone; a second Apply is refused.
        assert!(t.apply_recommendation(&rec_id, &target).is_err());
        store.restore_defaults().unwrap();
        let _ = std::fs::remove_dir_all(&r.base);
    }

    #[test]
    fn b76_14_history_is_newest_first_and_the_tab_payload_is_real() {
        // Written for Scripts/test_testing_tab.cjs (NX_WRITE_TESTING_SAMPLE): the real `runs` JSON the
        // Testing tab reads, after a benchmark and then an Auto optimize.
        let t = Arc::new(Testing { shrink: 4096, ..Testing::in_memory() });
        let r = runner("sample", two_mb(), false);
        t.start_bench(r.clone(), "screen_one", Route::Usb, None).unwrap();
        wait(&t);
        t.start_optimize(r.clone(), "screen_batch", Route::Usb).unwrap();
        wait(&t);
        let v = t.json();
        let history = v["history"].as_array().unwrap();
        assert_eq!(history.len(), 2);
        assert_eq!(history[0]["kind"], "optimize", "the newest run comes first: {v}");
        assert_eq!(history[1]["kind"], "bench");
        assert!(v["recommendation"]["id"].is_string());
        if let Ok(path) = std::env::var("NX_WRITE_TESTING_SAMPLE") {
            std::fs::write(path, serde_json::to_vec_pretty(&v).unwrap()).unwrap();
        }
        let _ = std::fs::remove_dir_all(&r.base);
    }

    #[test]
    fn a_failed_check_recommends_nothing() {
        let t = Arc::new(Testing { shrink: 4096, ..Testing::in_memory() });
        let r = runner("broken", Profile::DEFAULT, true);
        t.start_optimize(r.clone(), "screen_one", Route::Usb).unwrap();
        wait(&t);
        let v = t.json();
        assert_eq!(v["last"]["result"], "failed");
        assert!(v["recommendation"].is_null());
        assert_eq!(r.trials.lock().unwrap().len(), 1, "stopped at the first bad copy");
        let _ = std::fs::remove_dir_all(&r.base);
    }

    #[test]
    fn workloads_show_their_size_before_start() {
        let w = workloads_json();
        let quick = w.as_array().unwrap().iter().find(|v| v["id"] == "screen_batch").unwrap();
        assert_eq!(quick["confirm"], "confirm_batch");
        assert_eq!(quick["space"], 512 * MIB);
        assert!(w.as_array().unwrap().iter().any(|v| v["id"] == "full_small" && v["files"] == 500));
    }
}
