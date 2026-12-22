//! Build 76 (NX076-06): Auto optimize. Tries the settings an engine supports on real, checked copies of
//! test files, then recommends one only when it is clearly and repeatably faster than what is used now.
//!
//! The steps, all decided here and run by testing.rs:
//! 1. **Screen**: one short run of each distinct setting (settings that send the same pieces on the same
//!    number of connections for this workload count once), with one retry for a run that had to be
//!    left out. The current setting is always screened.
//! 2. **Confirm**: the two best that beat the current setting get at least 3 fresh pairs of longer runs,
//!    current and candidate one after the other, in alternating order (AB, BA, AB…), up to 5 pairs
//!    while the result is close. Screening runs are never counted here.
//! 3. **Decide**: score = checked bytes ÷ the whole time of the run. A candidate is recommended only
//!    when its median paired gain is above 5% and above the noise (the larger relative median absolute
//!    deviation of the two sides), and it was faster in most pairs. Otherwise the current setting stays.
//!
//! A run whose route changed, or that resent pieces, waited for memory, was throttled, interrupted or
//! incomplete is left out, with its reason shown. A failed check of the copied files stops everything.
//!
//! Build 76 review fixes: a candidate whose own confirmation runs were left out twice is unstable and
//! is not recommended, however fast its other pairs were (B76-09); a left-out run of the current setting
//! costs that pair only. Adaptive is recommended only when its piece size really changed during the
//! runs (B76-08). A run with no measured time is left out with a reason.

use serde_json::{json, Value};

use crate::tuning::{ChunkChoice, Limits, Profile, WorkerChoice};

/// Smallest median gain that can be recommended.
pub const MIN_GAIN: f64 = 0.05;
/// Pairs of confirmation runs for each finalist, at first and at most.
pub const PAIRS: usize = 3;
pub const MAX_PAIRS: usize = 5;
/// Finalists taken from screening.
pub const FINALISTS: usize = 2;
/// Left-out confirmation runs of a finalist's own setting that make it unstable (B76-09).
pub const UNSTABLE_AFTER: u32 = 2;
/// Left-out confirmation runs, of either side, after which a finalist is judged on the pairs it has.
pub const MAX_MISSES: u32 = MAX_PAIRS as u32;

/// What a setting does with this workload: the piece size each file is really sent in ("whole" when
/// every file fits in one piece) and the connections it really uses.
pub fn effective(limits: &Limits, profile: Profile, largest: u64) -> String {
    let workers = match profile.workers {
        WorkerChoice::Default => limits.default_workers,
        WorkerChoice::Fixed(w) => w,
    } as u64;
    let piece = match profile.chunk {
        ChunkChoice::Adaptive => return format!("adaptive/{workers}"),
        ChunkChoice::Default => limits.default_chunk,
        ChunkChoice::Fixed(c) => c,
    };
    let pieces = largest.div_ceil(piece.max(1)).max(1);
    let piece_word = if pieces == 1 { "whole".to_string() } else { piece.to_string() };
    format!("{piece_word}/{}", workers.min(pieces))
}

/// Every distinct setting to screen, the current one first. Equivalent settings are tried once, keeping
/// the first (so the current or the default one stands for its group).
pub fn candidates(limits: &Limits, current: Profile, largest: u64, files: usize) -> Vec<Profile> {
    let mut all = vec![current, Profile::DEFAULT];
    for &c in &limits.chunks {
        for &w in &limits.workers {
            all.push(Profile { chunk: ChunkChoice::Fixed(c), workers: WorkerChoice::Fixed(w) });
        }
    }
    // Adaptive changes size only between files, so only a batch can use it.
    if limits.adaptive && files > 1 {
        for &w in &limits.workers {
            all.push(Profile { chunk: ChunkChoice::Adaptive, workers: WorkerChoice::Fixed(w) });
        }
    }
    let mut seen = std::collections::HashSet::new();
    all.into_iter().filter(|p| seen.insert(effective(limits, *p, largest))).collect()
}

/// How one run ended.
#[derive(Clone, Debug, PartialEq)]
pub enum Outcome {
    /// Every file arrived and matched: bytes checked, the whole run's seconds, and whether an
    /// adaptive piece size changed during it.
    Done { bytes: u64, secs: f64, adapted: bool },
    /// Not counted, with the reason shown to the user.
    Excluded(String),
    /// A copied file was missing, extra or different. Stops the optimization.
    IntegrityFailed,
    /// Build 79 (NX079-08): the other side refused the test itself (its folder, a file, the final name), with
    /// the reason. It says nothing about the setting, so it ends the series instead of being tried again.
    Refused(String),
}

impl Outcome {
    pub fn score(&self) -> Option<f64> {
        match self {
            Outcome::Done { bytes, secs, .. } if *secs > 0.0 && *bytes > 0 => Some(*bytes as f64 / secs),
            _ => None,
        }
    }
}

fn median(v: &[f64]) -> f64 {
    if v.is_empty() {
        return 0.0;
    }
    let mut s = v.to_vec();
    s.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let n = s.len();
    if n % 2 == 1 { s[n / 2] } else { (s[n / 2 - 1] + s[n / 2]) / 2.0 }
}

/// Median absolute deviation divided by the median.
pub fn relative_mad(v: &[f64]) -> f64 {
    let m = median(v);
    if m <= 0.0 {
        return 0.0;
    }
    let dev: Vec<f64> = v.iter().map(|x| (x - m).abs()).collect();
    median(&dev) / m
}

/// The decision on one candidate from its confirmation pairs (current score, candidate score).
#[derive(Clone, Debug, PartialEq)]
pub struct Verdict {
    pub pairs: usize,
    pub median_gain: f64,
    pub noise: f64,
    pub faster: usize,
    pub recommend: bool,
    /// Why it isn't recommended although its numbers might say so (unstable, or Adaptive that never
    /// changed size).
    pub why: Option<String>,
}

pub fn judge(pairs: &[(f64, f64)]) -> Verdict {
    let gains: Vec<f64> = pairs.iter().map(|(a, b)| b / a - 1.0).collect();
    let base: Vec<f64> = pairs.iter().map(|p| p.0).collect();
    let cand: Vec<f64> = pairs.iter().map(|p| p.1).collect();
    let median_gain = median(&gains);
    let noise = relative_mad(&base).max(relative_mad(&cand));
    let faster = pairs.iter().filter(|(a, b)| b > a).count();
    let recommend = pairs.len() >= PAIRS && median_gain > MIN_GAIN.max(noise) && faster * 2 > pairs.len();
    Verdict { pairs: pairs.len(), median_gain, noise, faster, recommend, why: None }
}

impl Verdict {
    /// Close enough that more pairs could settle it.
    fn close(&self) -> bool {
        !self.recommend && self.median_gain > MIN_GAIN
    }

    fn refused(mut self, why: &str) -> Verdict {
        self.recommend = false;
        self.why = Some(why.to_string());
        self
    }
}

// Build 80 (NX080-06): a search ends as soon as it can't succeed, and its runs fit the measured speed. The iPhone
// (TransferBench.swift) decides the same way with the same words; a test compares them.

/// The current setting was left out twice in the quick runs (or in the speed check): nothing can be compared.
pub const CURRENT_NO_GOOD: &str = "The current setting had no good run in two tries, so nothing could be compared. Your settings are unchanged.";
/// Below this (bytes per second) the search ends at once; below `SMALL_BELOW` it uses small sizes. MB is 1,000,000 bytes.
pub const TOO_SLOW_BELOW: f64 = 2_000_000.0;
pub const SMALL_BELOW: f64 = 10_000_000.0;
/// Each run's own start and end, on top of its bytes, in the time left.
pub const SECONDS_PER_RUN: f64 = 2.0;

pub fn too_slow(bytes_per_sec: f64) -> String {
    format!("This connection is too slow for the test ({:.1} MB/s), and these settings can't make it faster. Use the USB cable or better Wi-Fi.", bytes_per_sec / 1_000_000.0)
}

/// The sizes of the quick and confirmation runs.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Sizes {
    /// Today's: 1 × 128 MiB or 16 × 16 MiB, then 1 × 512 MiB or 32 × 16 MiB.
    Normal,
    /// From 2 to below 10 MB/s: 1 × 32 MiB or 8 × 4 MiB, then 1 × 64 MiB or 16 × 4 MiB.
    Small,
}

/// What the measured speed means: `None` too slow for the test.
pub fn sizes_for(bytes_per_sec: f64) -> Option<Sizes> {
    if bytes_per_sec < TOO_SLOW_BELOW {
        None
    } else if bytes_per_sec < SMALL_BELOW {
        Some(Sizes::Small)
    } else {
        Some(Sizes::Normal)
    }
}

/// Whole minutes left, rounded up: the runs still possible at the measured speed plus 2 s each, corrected by how long
/// the runs so far really took against what was expected for them.
pub fn minutes_left(bytes_per_sec: f64, quick_bytes: u64, confirm_bytes: u64, left: (u32, u32), real_secs: f64, expected_secs: f64) -> u32 {
    if bytes_per_sec <= 0.0 || left == (0, 0) {
        return 0;
    }
    let bytes = quick_bytes as f64 * left.0 as f64 + confirm_bytes as f64 * left.1 as f64;
    let secs = bytes / bytes_per_sec + SECONDS_PER_RUN * (left.0 + left.1) as f64;
    let factor = if real_secs > 0.0 && expected_secs > 0.0 { real_secs / expected_secs } else { 1.0 };
    (secs * factor / 60.0).ceil().max(0.0) as u32
}

/// The time one run of `bytes` is expected to take at the measured speed.
pub fn expected_secs(bytes_per_sec: f64, bytes: u64) -> f64 {
    if bytes_per_sec <= 0.0 { 0.0 } else { bytes as f64 / bytes_per_sec + SECONDS_PER_RUN }
}

/// The piece size and connections of a setting, as the status line says them: "2 MB × 4", "adaptive × 4".
pub fn setting_words(limits: &Limits, profile: Profile) -> String {
    let workers = match profile.workers {
        WorkerChoice::Default => limits.default_workers,
        WorkerChoice::Fixed(w) => w,
    };
    let piece = match profile.chunk {
        ChunkChoice::Adaptive => return format!("adaptive × {workers}"),
        ChunkChoice::Default => limits.default_chunk,
        ChunkChoice::Fixed(c) => c,
    };
    let mib = crate::tuning::MIB;
    let size = if piece >= mib && piece % mib == 0 { format!("{} MB", piece / mib) } else { format!("{} KB", piece / 1024) };
    format!("{size} × {workers}")
}

/// "Run 3 of up to 15 · quick · 2 MB × 4 · about 6 min left". The speed check is no run.
pub fn status_line(step: Step, run: u32, up_to: u32, setting: &str, minutes: Option<u32>) -> String {
    let left = match minutes {
        Some(m) if m > 0 => format!(" · about {m} min left"),
        _ => String::new(),
    };
    if step.measure {
        return format!("Measuring the speed · 16 MB · {setting}{left}");
    }
    format!("Run {run} of up to {up_to} · {} · {setting}{left}", if step.confirm { "confirming" } else { "quick" })
}

pub const UNSTABLE: &str = "Unstable: runs of this setting had to be left out, so it isn't recommended.";
pub const NEVER_ADAPTED: &str = "Adaptive never changed the piece size in these runs, so it isn't recommended.";
pub const NO_TIME: &str = "No time was measured for this run.";

/// One run the optimizer wants next.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Step {
    pub profile: Profile,
    pub confirm: bool,
    /// Build 80 (NX080-06 c): the speed check before the quick runs, with the current setting.
    pub measure: bool,
}

#[derive(Clone, Debug)]
struct Screened {
    profile: Profile,
    tries: u32,
    score: Option<f64>,
    excluded: Vec<String>,
    adapted: bool,
}

#[derive(Clone, Debug)]
struct Finalist {
    profile: Profile,
    pairs: Vec<(f64, f64)>,
    /// The half of the pair already run, waiting for its other half.
    half: Option<(bool, f64)>,
    target: usize,
    /// Left-out runs: of the finalist's own setting, and of the current setting (B76-09).
    candidate_misses: u32,
    baseline_misses: u32,
    excluded: Vec<String>,
    /// An adaptive piece size changed in at least one of this setting's runs.
    adapted: bool,
    verdict: Option<Verdict>,
}

impl Finalist {
    fn misses(&self) -> u32 {
        self.candidate_misses + self.baseline_misses
    }

    /// The verdict on the pairs so far, refused when the setting was unstable or Adaptive never adapted.
    fn decide(&self) -> Verdict {
        let v = judge(&self.pairs);
        if self.candidate_misses >= UNSTABLE_AFTER {
            v.refused(UNSTABLE)
        } else if self.profile.chunk == crate::tuning::ChunkChoice::Adaptive && !self.adapted {
            v.refused(NEVER_ADAPTED)
        } else {
            v
        }
    }
}

/// Where the optimization ended.
#[derive(Clone, Debug, PartialEq)]
pub enum Ending {
    /// This setting is recommended; nothing changes until Apply.
    Recommend { profile: Profile, verdict: Verdict },
    /// The current setting stays: nothing was clearly better, or there weren't enough good runs.
    Keep(String),
    /// A copied file didn't match, or the other side refused the test; nothing is recommended.
    Failed(String),
    Stopped,
}

/// Runs the steps above. Ask [`Optimizer::next`] for a run, do it, and give its [`Outcome`] to
/// [`Optimizer::record`] until `next` returns None; then [`Optimizer::ending`] says what was found.
pub struct Optimizer {
    current: Profile,
    screen: Vec<Screened>,
    finals: Vec<Finalist>,
    confirming: bool,
    ending: Option<Ending>,
    runs: u32,
    /// Build 80 (NX080-06 c): the speed check is still to come, with the candidates for small sizes.
    measuring: Option<Vec<Profile>>,
    measure_tries: u32,
    speed: Option<f64>,
    sizes: Sizes,
}

/// How many runs it may take, at least and at most, for the preview before Start (B76-09: the most it
/// can really run). Screening: up to two runs per setting. Each finalist: up to [`MAX_PAIRS`] whole
/// pairs, plus up to [`MAX_MISSES`] left-out runs, each of which can also cost the good half of its pair.
pub fn budget(candidates: usize) -> (u32, u32) {
    let screen = candidates as u32;
    let finalists = FINALISTS.min(candidates.saturating_sub(1)) as u32;
    (screen, screen * 2 + finalists * (2 * MAX_PAIRS as u32 + 2 * MAX_MISSES))
}

impl Optimizer {
    pub fn new(current: Profile, candidates: Vec<Profile>) -> Optimizer {
        let mut screen: Vec<Screened> = candidates.into_iter().map(|profile| Screened { profile, tries: 0, score: None, excluded: Vec::new(), adapted: false }).collect();
        if !screen.iter().any(|s| s.profile == current) {
            screen.insert(0, Screened { profile: current, tries: 0, score: None, excluded: Vec::new(), adapted: false });
        }
        Optimizer { current, screen, finals: Vec::new(), confirming: false, ending: None, runs: 0, measuring: None, measure_tries: 0, speed: None, sizes: Sizes::Normal }
    }

    /// Build 80 (NX080-06 c): measures the speed first with one 16 MiB copy of the current setting (twice at most),
    /// then runs with `normal` or, from 2 to below 10 MB/s, with `small`, the candidates for the small sizes.
    pub fn with_speed_check(current: Profile, normal: Vec<Profile>, small: Vec<Profile>) -> Optimizer {
        let mut opt = Optimizer::new(current, normal);
        opt.measuring = Some(small);
        opt
    }

    pub fn runs(&self) -> u32 {
        self.runs
    }

    /// The measured speed in bytes per second, once the speed check is done.
    pub fn speed(&self) -> Option<f64> {
        self.speed
    }

    pub fn sizes(&self) -> Sizes {
        self.sizes
    }

    /// The most runs still possible: (quick, confirming). Zero once it has ended.
    pub fn runs_left(&self) -> (u32, u32) {
        if self.ending.is_some() {
            return (0, 0);
        }
        let per_finalist = 2 * MAX_PAIRS as u32 + 2 * MAX_MISSES;
        if !self.confirming {
            let quick: u32 = self.screen.iter().filter(|s| s.score.is_none()).map(|s| match s.tries {
                0 => 2,
                1 if !s.excluded.is_empty() => 1,
                _ => 0,
            }).sum();
            let finalists = FINALISTS.min(self.screen.len().saturating_sub(1)) as u32;
            return (quick, finalists * per_finalist);
        }
        let confirm = self.finals.iter().filter(|f| f.verdict.is_none()).map(|f| {
            let whole = 2 * MAX_PAIRS.saturating_sub(f.pairs.len()) as u32;
            let misses = 2 * MAX_MISSES.saturating_sub(f.misses());
            (whole + misses).saturating_sub(f.half.is_some() as u32)
        }).sum();
        (0, confirm)
    }

    fn baseline_score(&self) -> Option<f64> {
        self.screen.iter().find(|s| s.profile == self.current).and_then(|s| s.score)
    }

    fn start_confirming(&mut self) {
        self.confirming = true;
        let Some(base) = self.baseline_score() else {
            self.ending = Some(Ending::Keep("The current setting had no good run, so nothing could be compared.".into()));
            return;
        };
        let mut better: Vec<&Screened> = self.screen.iter().filter(|s| s.profile != self.current && s.score.is_some_and(|x| x > base)).collect();
        better.sort_by(|a, b| b.score.partial_cmp(&a.score).unwrap_or(std::cmp::Ordering::Equal));
        self.finals = better.into_iter().take(FINALISTS)
            .map(|s| Finalist { profile: s.profile, pairs: Vec::new(), half: None, target: PAIRS, candidate_misses: 0, baseline_misses: 0, excluded: Vec::new(), adapted: s.adapted, verdict: None })
            .collect();
        if self.finals.is_empty() {
            self.ending = Some(Ending::Keep("Nothing was faster than the current setting in the quick runs.".into()));
        }
    }

    /// The next run, or None when finished.
    pub fn next(&mut self) -> Option<Step> {
        if self.ending.is_some() {
            return None;
        }
        if self.measuring.is_some() {
            return Some(Step { profile: self.current, confirm: false, measure: true });
        }
        if !self.confirming {
            if let Some(s) = self.screen.iter().find(|s| s.score.is_none() && s.tries < 2 && (s.tries == 0 || !s.excluded.is_empty())) {
                return Some(Step { profile: s.profile, confirm: false, measure: false });
            }
            self.start_confirming();
            if self.ending.is_some() {
                return None;
            }
        }
        for f in &self.finals {
            if f.verdict.is_some() {
                continue;
            }
            // Pairs alternate: current first in even pairs, the candidate first in odd ones.
            let n = f.pairs.len();
            let current_first = n % 2 == 0;
            let current_now = match f.half {
                None => current_first,
                Some((ran_current, _)) => !ran_current,
            };
            return Some(Step { profile: if current_now { self.current } else { f.profile }, confirm: true, measure: false });
        }
        self.finish();
        None
    }

    /// The outcome of the run [`Optimizer::next`] gave.
    pub fn record(&mut self, step: Step, outcome: Outcome) {
        if step.measure {
            self.record_speed(outcome);
            return;
        }
        self.runs += 1;
        // A finished run with no measured time can't be scored: left out, with its reason.
        let outcome = match outcome {
            Outcome::Done { .. } if outcome.score().is_none() => Outcome::Excluded(NO_TIME.into()),
            o => o,
        };
        let adapted = matches!(outcome, Outcome::Done { adapted: true, .. });
        if outcome == Outcome::IntegrityFailed {
            self.ending = Some(Ending::Failed("A copied test file didn't match, so nothing is recommended. Your settings are unchanged.".into()));
            return;
        }
        // Build 79 (NX079-08): every other setting would be refused the same way, so no more runs are made.
        if let Outcome::Refused(why) = &outcome {
            self.ending = Some(Ending::Failed(format!("{why} Nothing is recommended. Your settings are unchanged.")));
            return;
        }
        if !step.confirm {
            let current = self.current;
            if let Some(s) = self.screen.iter_mut().find(|s| s.profile == step.profile && s.score.is_none()) {
                s.tries += 1;
                match &outcome {
                    Outcome::Excluded(why) => s.excluded.push(why.clone()),
                    o => {
                        s.score = o.score();
                        s.adapted |= adapted;
                    }
                }
                // Build 80 (NX080-06 b): the current setting left out twice can't be compared with anything.
                if s.profile == current && s.score.is_none() && s.tries >= 2 {
                    self.ending = Some(Ending::Keep(CURRENT_NO_GOOD.into()));
                }
            }
            return;
        }
        let current = self.current;
        let Some(f) = self.finals.iter_mut().find(|f| f.verdict.is_none()) else { return };
        let is_current = step.profile == current;
        match (outcome.score(), &outcome) {
            (None, o) => {
                // A pair with a left-out half is dropped and run again, a few times at most. Left-out
                // runs of the candidate's own setting make it unstable; the current setting's cost
                // only that pair.
                if let Outcome::Excluded(why) = o {
                    f.excluded.push(if is_current { format!("Current setting: {why}") } else { why.clone() });
                }
                f.half = None;
                if is_current {
                    f.baseline_misses += 1;
                } else {
                    f.candidate_misses += 1;
                }
                if f.candidate_misses >= UNSTABLE_AFTER || f.misses() >= MAX_MISSES {
                    f.verdict = Some(f.decide());
                }
            }
            (Some(score), _) => {
                if !is_current {
                    f.adapted |= adapted;
                }
                match f.half.take() {
                    None => f.half = Some((is_current, score)),
                    Some((ran_current, other)) => {
                        f.pairs.push(if ran_current { (other, score) } else { (score, other) });
                        if f.pairs.len() >= f.target {
                            let v = f.decide();
                            if v.close() && v.why.is_none() && f.pairs.len() < MAX_PAIRS {
                                f.target = f.pairs.len() + 1;
                            } else {
                                f.verdict = Some(v);
                            }
                        }
                    }
                }
            }
        }
    }

    /// The speed check's outcome. A good one sets the sizes, or ends the search below 2 MB/s; a second left-out one
    /// ends it under rule b. A failed check of the file or a refusal ends it as in any run.
    fn record_speed(&mut self, outcome: Outcome) {
        self.measure_tries += 1;
        match outcome {
            Outcome::IntegrityFailed => {
                self.ending = Some(Ending::Failed("A copied test file didn't match, so nothing is recommended. Your settings are unchanged.".into()));
            }
            Outcome::Refused(why) => {
                self.ending = Some(Ending::Failed(format!("{why} Nothing is recommended. Your settings are unchanged.")));
            }
            o => match o.score() {
                Some(speed) => {
                    let small = self.measuring.take().unwrap_or_default();
                    self.speed = Some(speed);
                    match sizes_for(speed) {
                        None => self.ending = Some(Ending::Keep(too_slow(speed))),
                        Some(Sizes::Small) => {
                            self.sizes = Sizes::Small;
                            if !small.is_empty() {
                                let current = self.current;
                                let mut screen: Vec<Screened> = small.into_iter().map(|profile| Screened { profile, tries: 0, score: None, excluded: Vec::new(), adapted: false }).collect();
                                if !screen.iter().any(|s| s.profile == current) {
                                    screen.insert(0, Screened { profile: current, tries: 0, score: None, excluded: Vec::new(), adapted: false });
                                }
                                self.screen = screen;
                            }
                        }
                        Some(Sizes::Normal) => {}
                    }
                }
                None if self.measure_tries >= 2 => {
                    self.measuring = None;
                    self.ending = Some(Ending::Keep(CURRENT_NO_GOOD.into()));
                }
                None => {}
            },
        }
    }

    fn finish(&mut self) {
        let best = self.finals.iter()
            .filter_map(|f| f.verdict.as_ref().filter(|v| v.recommend).map(|v| (f.profile, v.clone())))
            .max_by(|a, b| a.1.median_gain.partial_cmp(&b.1.median_gain).unwrap_or(std::cmp::Ordering::Equal));
        self.ending = Some(match best {
            Some((profile, verdict)) => Ending::Recommend { profile, verdict },
            None if self.finals.iter().any(|f| f.pairs.len() < PAIRS) => Ending::Keep("There weren't enough good runs to be sure. Your settings are unchanged.".into()),
            None => Ending::Keep("Nothing was clearly faster than the current setting. Your settings are unchanged.".into()),
        });
    }

    pub fn stop(&mut self) {
        if self.ending.is_none() {
            self.ending = Some(Ending::Stopped);
        }
    }

    pub fn ending(&self) -> Option<&Ending> {
        self.ending.as_ref()
    }

    /// Everything measured, for the Testing tab: each screened setting, each finalist's pairs and
    /// verdict, and every run left out with its reason.
    pub fn to_json(&self, limits: &Limits, largest: u64) -> Value {
        let screen: Vec<Value> = self.screen.iter().map(|s| json!({
            "profile": s.profile.to_json(), "effective": effective(limits, s.profile, largest),
            "current": s.profile == self.current, "score": s.score, "excluded": s.excluded, "adapted": s.adapted,
        })).collect();
        let finals: Vec<Value> = self.finals.iter().map(|f| json!({
            "profile": f.profile.to_json(), "effective": effective(limits, f.profile, largest),
            "pairs": f.pairs.iter().map(|(a, b)| json!([a, b])).collect::<Vec<_>>(),
            "excluded": f.excluded,
            "adapted": f.adapted,
            "verdict": f.verdict.as_ref().map(|v| json!({"pairs": v.pairs, "median_gain": v.median_gain, "noise": v.noise, "faster": v.faster, "recommend": v.recommend, "why": v.why})),
        })).collect();
        let ending = match &self.ending {
            None => json!({"state": "running"}),
            Some(Ending::Recommend { profile, verdict }) => json!({"state": "recommend", "profile": profile.to_json(), "median_gain": verdict.median_gain, "noise": verdict.noise, "pairs": verdict.pairs, "faster": verdict.faster}),
            Some(Ending::Keep(why)) => json!({"state": "keep", "why": why}),
            Some(Ending::Failed(why)) => json!({"state": "failed", "why": why}),
            Some(Ending::Stopped) => json!({"state": "stopped"}),
        };
        json!({"current": self.current.to_json(), "screen": screen, "finalists": finals, "ending": ending, "runs": self.runs,
               "speed": self.speed, "sizes": match self.sizes { Sizes::Normal => "normal", Sizes::Small => "small" }})
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::tuning::{limits_for, ENGINE_PC_UPLOAD_V2, MIB};

    fn v2() -> Limits {
        limits_for(ENGINE_PC_UPLOAD_V2, &|f| f == "upload-v2")
    }

    fn fixed(c: u64, w: u32) -> Profile {
        Profile { chunk: ChunkChoice::Fixed(c * MIB), workers: WorkerChoice::Fixed(w) }
    }

    /// Runs the optimizer against a made-up speed for each setting, with a little noise.
    fn drive(opt: &mut Optimizer, speed: &dyn Fn(Profile, u32) -> Outcome) -> u32 {
        let mut n = 0;
        while let Some(step) = opt.next() {
            n += 1;
            assert!(n < 200, "runs forever");
            let out = speed(step.profile, n);
            opt.record(step, out);
        }
        n
    }

    fn done(mb_s: f64) -> Outcome {
        Outcome::Done { bytes: 512 * MIB, secs: 512.0 / mb_s, adapted: false }
    }

    /// NX079-08: a refusal ends the series at once, in the quick runs and in the confirmation, and never
    /// recommends anything; a left-out run still only costs that run.
    #[test]
    fn b79_a_refused_test_ends_the_series_after_one_run() {
        let l = v2();
        let mut opt = Optimizer::new(Profile::DEFAULT, candidates(&l, Profile::DEFAULT, 16 * MIB, 32));
        assert_eq!(drive(&mut opt, &|_, _| Outcome::Refused("The iPhone refused the test copy (HTTP 403).".into())), 1);
        let Some(Ending::Failed(why)) = opt.ending() else { panic!("{:?}", opt.ending()) };
        assert!(why.starts_with("The iPhone refused the test copy (HTTP 403).") && why.contains("Nothing is recommended"));

        let mut opt = Optimizer::new(Profile::DEFAULT, candidates(&l, Profile::DEFAULT, 16 * MIB, 32));
        let quick = opt.screen.len() as u32;
        let runs = drive(&mut opt, &|p, n| if n > quick + 1 { Outcome::Refused("Refused.".into()) } else { done(if p == fixed(2, 4) { 130.0 } else { 100.0 }) });
        assert_eq!(runs, quick + 2);
        assert!(matches!(opt.ending(), Some(Ending::Failed(_))));
    }

    #[test]
    fn equivalent_settings_are_tried_once() {
        let l = v2();
        // One 2 MB file fits in one piece of 2 or 4 MB: those (and their connection counts) are the same.
        let small = candidates(&l, Profile::DEFAULT, 2 * MIB, 1);
        let keys: Vec<String> = small.iter().map(|p| effective(&l, *p, 2 * MIB)).collect();
        assert_eq!(keys, vec!["whole/1".to_string(), "1048576/2".to_string()]);
        // A large batch keeps every pair and adds Adaptive; the default comes first.
        let big = candidates(&l, Profile::DEFAULT, 16 * MIB, 32);
        assert_eq!(big[0], Profile::DEFAULT);
        assert!(big.iter().any(|p| p.chunk == ChunkChoice::Adaptive));
        // Fixed 4 MB on 4 connections is the default, so it isn't tried twice.
        assert!(!big.contains(&fixed(4, 4)));
        assert_eq!(big.len(), 1 + 5 + 2);
        // One file can't use Adaptive.
        assert!(!candidates(&l, Profile::DEFAULT, 512 * MIB, 1).iter().any(|p| p.chunk == ChunkChoice::Adaptive));
    }

    #[test]
    fn a_clear_gain_is_recommended_after_fresh_alternating_pairs() {
        let l = v2();
        let mut opt = Optimizer::new(Profile::DEFAULT, candidates(&l, Profile::DEFAULT, 16 * MIB, 32));
        let runs = drive(&mut opt, &|p, n| {
            let jitter = 1.0 + ((n % 3) as f64 - 1.0) * 0.01;
            done(if p == fixed(2, 4) { 130.0 } else if p == Profile::DEFAULT { 100.0 } else { 90.0 } * jitter)
        });
        let Some(Ending::Recommend { profile, verdict }) = opt.ending() else { panic!("{:?}", opt.ending()) };
        assert_eq!(*profile, fixed(2, 4));
        assert!(verdict.pairs >= PAIRS && verdict.median_gain > 0.25);
        // Screening once each, then 3 pairs for the one finalist that beat the default.
        assert_eq!(runs as usize, 8 + PAIRS * 2);
    }

    #[test]
    fn pairs_alternate_which_side_runs_first() {
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        let mut confirm_order = Vec::new();
        while let Some(step) = opt.next() {
            if step.confirm {
                confirm_order.push(step.profile == Profile::DEFAULT);
            }
            opt.record(step, done(if step.profile == Profile::DEFAULT { 100.0 } else { 120.0 }));
        }
        assert_eq!(confirm_order, vec![true, false, false, true, true, false]);
    }

    #[test]
    fn gains_within_the_noise_or_under_five_percent_keep_the_current_setting() {
        // 4% faster every time: under 5%.
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        drive(&mut opt, &|p, _| done(if p == Profile::DEFAULT { 100.0 } else { 104.0 }));
        assert!(matches!(opt.ending(), Some(Ending::Keep(_))));
        // 10% faster on median but the runs swing by 30%: the noise is larger than the gain.
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        let swings = [100.0, 140.0, 70.0, 130.0, 75.0, 135.0, 72.0, 128.0, 78.0, 140.0, 71.0, 132.0];
        drive(&mut opt, &|p, n| {
            let base = swings[(n as usize) % swings.len()];
            done(if p == Profile::DEFAULT { base } else { base * 1.10 })
        });
        assert!(matches!(opt.ending(), Some(Ending::Keep(_))), "{:?}", opt.ending());
        // Exact verdict rules.
        let v = judge(&[(100.0, 110.0), (100.0, 111.0), (100.0, 95.0)]);
        assert!(v.recommend, "median +10%, faster in 2 of 3: {v:?}");
        let v = judge(&[(100.0, 120.0), (100.0, 99.0), (100.0, 98.0)]);
        assert!(!v.recommend, "faster in only 1 of 3");
        assert!(!judge(&[(100.0, 120.0), (100.0, 120.0)]).recommend, "needs 3 pairs");
    }

    #[test]
    fn a_setting_already_applied_is_beaten_only_by_an_improvement_over_it() {
        // The applied 2 MB setting is the baseline; the default is slower and never recommended back.
        let current = fixed(2, 4);
        let l = v2();
        let mut opt = Optimizer::new(current, candidates(&l, current, 16 * MIB, 32));
        drive(&mut opt, &|p, _| done(if p == current { 120.0 } else if p == Profile::DEFAULT { 100.0 } else { 90.0 }));
        assert!(matches!(opt.ending(), Some(Ending::Keep(_))));
    }

    #[test]
    fn left_out_runs_are_retried_shown_and_never_counted() {
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        drive(&mut opt, &|p, n| {
            if p == fixed(2, 4) && n == 2 { return Outcome::Excluded("The route changed.".into()) }
            if n == 5 { return Outcome::Excluded("Pieces were sent again.".into()) }
            done(if p == Profile::DEFAULT { 100.0 } else { 125.0 })
        });
        let v = opt.to_json(&v2(), 16 * MIB);
        assert_eq!(v["screen"][1]["excluded"][0], "The route changed.");
        assert_eq!(v["finalists"][0]["excluded"][0], "Pieces were sent again.");
        assert!(matches!(opt.ending(), Some(Ending::Recommend { .. })));
        assert_eq!(v["finalists"][0]["pairs"].as_array().unwrap().len(), PAIRS);
    }

    #[test]
    fn a_failed_check_stops_everything_and_too_few_runs_keep_settings() {
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        let runs = drive(&mut opt, &|p, _| if p == fixed(2, 4) { Outcome::IntegrityFailed } else { done(100.0) });
        assert_eq!(runs, 2);
        assert!(matches!(opt.ending(), Some(Ending::Failed(_))));
        // Every candidate run left out: nothing can be compared.
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        drive(&mut opt, &|_, _| Outcome::Excluded("Interrupted.".into()));
        assert!(matches!(opt.ending(), Some(Ending::Keep(_))));
        // Stop ends it at once.
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        let s = opt.next().unwrap();
        opt.record(s, done(100.0));
        opt.stop();
        assert_eq!(opt.next(), None);
        assert_eq!(opt.ending(), Some(&Ending::Stopped));
        assert_eq!(budget(8), (8, 16 + 2 * (2 * MAX_PAIRS as u32 + 2 * MAX_MISSES)));
    }

    #[test]
    fn b76_09_an_unstable_candidate_is_not_recommended_but_a_baseline_hiccup_is_forgiven() {
        // The candidate is 30% faster whenever it runs, but two of its own confirmation runs are left out.
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        let mut cand_confirm = 0;
        while let Some(step) = opt.next() {
            let out = if step.profile == fixed(2, 4) && step.confirm {
                cand_confirm += 1;
                if cand_confirm == 2 || cand_confirm == 4 { Outcome::Excluded("Some pieces had to be sent again.".into()) } else { done(130.0) }
            } else {
                done(if step.profile == Profile::DEFAULT { 100.0 } else { 130.0 })
            };
            opt.record(step, out);
        }
        assert!(matches!(opt.ending(), Some(Ending::Keep(_))), "{:?}", opt.ending());
        let v = opt.to_json(&v2(), 16 * MIB);
        assert_eq!(v["finalists"][0]["verdict"]["why"], UNSTABLE);
        assert_eq!(v["finalists"][0]["verdict"]["recommend"], false);
        // The same candidate with two left-out runs of the current setting is still recommended.
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        let mut base_confirm = 0;
        while let Some(step) = opt.next() {
            let out = if step.profile == Profile::DEFAULT && step.confirm {
                base_confirm += 1;
                if base_confirm == 1 || base_confirm == 3 { Outcome::Excluded("The route changed.".into()) } else { done(100.0) }
            } else {
                done(if step.profile == Profile::DEFAULT { 100.0 } else { 130.0 })
            };
            opt.record(step, out);
        }
        assert!(matches!(opt.ending(), Some(Ending::Recommend { .. })), "{:?}", opt.ending());
        let v = opt.to_json(&v2(), 16 * MIB);
        assert_eq!(v["finalists"][0]["excluded"][0], "Current setting: The route changed.");
    }

    #[test]
    fn b76_09_a_run_with_no_time_is_left_out_with_a_reason() {
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        let s = opt.next().unwrap();
        opt.record(s, Outcome::Done { bytes: MIB, secs: 0.0, adapted: false });
        let v = opt.to_json(&v2(), 16 * MIB);
        assert_eq!(v["screen"][0]["excluded"][0], NO_TIME);
        assert!(v["screen"][0]["score"].is_null());
        // It gets its one retry.
        assert_eq!(opt.next().unwrap().profile, Profile::DEFAULT);
    }

    #[test]
    fn b76_09_the_preview_budget_is_never_exceeded() {
        // Every pattern of left-out runs (a cheap pseudo-random walk) stays within budget().
        for seed in 0..400u64 {
            let l = v2();
            let cands = candidates(&l, Profile::DEFAULT, 16 * MIB, 32);
            let (_, max) = budget(cands.len());
            let mut opt = Optimizer::new(Profile::DEFAULT, cands);
            let x = std::cell::Cell::new(seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407));
            let n = drive(&mut opt, &|p, _| {
                x.set(x.get().wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407));
                if (x.get() >> 33) % 3 == 0 { return Outcome::Excluded("Left out.".into()) }
                done(if p == fixed(1, 4) { 140.0 } else if p == fixed(2, 4) { 135.0 } else { 100.0 })
            });
            assert!(n <= max, "seed {seed}: {n} runs, budget {max}");
        }
    }

    #[test]
    fn b76_08_adaptive_is_recommended_only_when_it_adapted() {
        let adaptive = Profile { chunk: ChunkChoice::Adaptive, workers: WorkerChoice::Fixed(4) };
        for adapted in [false, true] {
            let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, adaptive]);
            drive(&mut opt, &|p, _| if p == adaptive {
                Outcome::Done { bytes: 512 * MIB, secs: 512.0 / 120.0, adapted }
            } else {
                done(100.0)
            });
            if adapted {
                assert!(matches!(opt.ending(), Some(Ending::Recommend { .. })), "{:?}", opt.ending());
            } else {
                assert!(matches!(opt.ending(), Some(Ending::Keep(_))), "{:?}", opt.ending());
                assert_eq!(opt.to_json(&v2(), 16 * MIB)["finalists"][0]["verdict"]["why"], NEVER_ADAPTED);
            }
        }
    }

    #[test]
    fn b76_04_the_tab_payload_is_the_real_shape() {
        // Written for Scripts/test_testing_tab.cjs: the real JSON the Testing tab reads. Clean rows have
        // `excluded: []`; a retried row lists its reasons.
        let mut opt = Optimizer::new(Profile::DEFAULT, vec![Profile::DEFAULT, fixed(2, 4)]);
        drive(&mut opt, &|p, n| {
            if p == fixed(2, 4) && n == 2 { return Outcome::Excluded("The route changed.".into()) }
            done(if p == Profile::DEFAULT { 100.0 } else { 125.0 })
        });
        let v = opt.to_json(&v2(), 16 * MIB);
        assert_eq!(v["screen"][0]["excluded"], json!([]));
        assert_eq!(v["screen"][1]["excluded"], json!(["The route changed."]));
        assert!(v["screen"][1]["score"].as_f64().is_some());
        if let Ok(path) = std::env::var("NX_WRITE_OPTIMIZE_SAMPLE") {
            std::fs::write(path, serde_json::to_vec_pretty(&v).unwrap()).unwrap();
        }
    }

    // MARK: Build 80 (NX080-06)

    fn left_out() -> Outcome {
        Outcome::Excluded("Some pieces had to be sent again.".into())
    }

    /// b: two left-out runs of the current setting end the search after 2 runs; one left out and one good carry on.
    #[test]
    fn b80_two_left_out_runs_of_the_current_setting_end_it() {
        let l = v2();
        let mut opt = Optimizer::new(Profile::DEFAULT, candidates(&l, Profile::DEFAULT, 16 * MIB, 16));
        let n = drive(&mut opt, &|p, _| if p == Profile::DEFAULT { left_out() } else { done(40.0) });
        assert_eq!((n, opt.runs()), (2, 2));
        assert_eq!(opt.ending(), Some(&Ending::Keep(CURRENT_NO_GOOD.into())));
        assert_eq!(opt.runs_left(), (0, 0));
        let mut opt = Optimizer::new(Profile::DEFAULT, candidates(&l, Profile::DEFAULT, 16 * MIB, 16));
        let n = drive(&mut opt, &|p, n| if p == Profile::DEFAULT && n == 1 { left_out() } else { done(40.0) });
        assert!(n > 2, "one left out and one good carry on");
        assert_ne!(opt.ending(), Some(&Ending::Keep(CURRENT_NO_GOOD.into())));
    }

    /// c: the speed check comes first, isn't a run, and sets the sizes; the edges of the three ranges.
    #[test]
    fn b80_the_speed_check_picks_the_sizes() {
        assert_eq!(sizes_for(1_999_999.0), None);
        assert_eq!(sizes_for(2_000_000.0), Some(Sizes::Small));
        assert_eq!(sizes_for(9_999_999.0), Some(Sizes::Small));
        assert_eq!(sizes_for(10_000_000.0), Some(Sizes::Normal));
        let l = v2();
        let normal = candidates(&l, Profile::DEFAULT, 16 * MIB, 16);
        let small = candidates(&l, Profile::DEFAULT, 4 * MIB, 8);
        assert!(small.len() < normal.len(), "4 MiB files leave fewer settings to tell apart");
        let at = |mb_s: f64| Outcome::Done { bytes: 16 * MIB, secs: 16.0 * MIB as f64 / (mb_s * 1_000_000.0), adapted: false };
        // Too slow: it ends after the check, with the speed in the words.
        let mut opt = Optimizer::with_speed_check(Profile::DEFAULT, normal.clone(), small.clone());
        let first = opt.next().unwrap();
        assert!(first.measure && first.profile == Profile::DEFAULT && !first.confirm);
        opt.record(first, at(0.8));
        assert_eq!(opt.next(), None);
        assert_eq!(opt.runs(), 0, "the speed check isn't a run");
        assert_eq!(opt.ending(), Some(&Ending::Keep(too_slow(800_000.0))));
        assert_eq!(too_slow(800_000.0), "This connection is too slow for the test (0.8 MB/s), and these settings can't make it faster. Use the USB cable or better Wi-Fi.");
        // Small: the small candidates are screened.
        let mut opt = Optimizer::with_speed_check(Profile::DEFAULT, normal.clone(), small.clone());
        let check = opt.next().unwrap();
        opt.record(check, at(5.0));
        assert_eq!(opt.sizes(), Sizes::Small);
        assert_eq!(opt.runs_left().0 as usize, 2 * small.len());
        assert!(!opt.next().unwrap().measure);
        // Normal: today's sizes and candidates.
        let mut opt = Optimizer::with_speed_check(Profile::DEFAULT, normal.clone(), small.clone());
        let check = opt.next().unwrap();
        opt.record(check, at(50.0));
        assert_eq!(opt.sizes(), Sizes::Normal);
        assert_eq!(opt.runs_left().0 as usize, 2 * normal.len());
        // A left-out check is tried once more; twice left out ends it under rule b, with no run made.
        let mut opt = Optimizer::with_speed_check(Profile::DEFAULT, normal.clone(), small);
        for _ in 0..2 {
            let check = opt.next().unwrap();
            assert!(check.measure);
            opt.record(check, left_out());
        }
        assert_eq!((opt.next(), opt.runs()), (None, 0));
        assert_eq!(opt.ending(), Some(&Ending::Keep(CURRENT_NO_GOOD.into())));
    }

    /// d: the time left falls to zero over a search of equal runs, and the status line says what runs.
    #[test]
    fn b80_the_time_left_falls_to_zero() {
        let l = v2();
        let normal = candidates(&l, Profile::DEFAULT, 16 * MIB, 16);
        let mut opt = Optimizer::with_speed_check(Profile::DEFAULT, normal.clone(), normal);
        let (quick, long) = (256 * MIB, 512 * MIB);
        let speed = 40_000_000.0;
        let (mut real, mut expected, mut last) = (0.0, 0.0, u32::MAX);
        let mut lines = Vec::new();
        while let Some(step) = opt.next() {
            let left = opt.runs_left();
            let minutes = opt.speed().map(|s| minutes_left(s, quick, long, left, real, expected));
            lines.push(status_line(step, opt.runs() + 1, opt.runs() + left.0 + left.1, &setting_words(&l, step.profile), minutes));
            if let Some(m) = minutes {
                assert!(m <= last, "{m} after {last}");
                last = m;
            }
            let bytes = if step.measure { 16 * MIB } else if step.confirm { long } else { quick };
            if !step.measure {
                real += bytes as f64 / speed + 2.0;
                expected += expected_secs(speed, bytes);
            }
            opt.record(step, Outcome::Done { bytes, secs: bytes as f64 / speed, adapted: false });
        }
        assert_eq!(opt.runs_left(), (0, 0));
        assert_eq!(minutes_left(speed, quick, long, opt.runs_left(), real, expected), 0);
        assert!(matches!(opt.ending(), Some(Ending::Keep(_))), "equal runs: nothing is faster");
        assert_eq!(lines[0], "Measuring the speed · 16 MB · 4 MB × 4");
        assert!(lines[1].starts_with("Run 1 of up to ") && lines[1].contains(" · quick · 4 MB × 4 · about "), "{}", lines[1]);
        // Real runs that took twice as long double the estimate.
        assert_eq!(minutes_left(1_000_000.0, 60_000_000, 0, (1, 0), 0.0, 0.0), 2);
        assert_eq!(minutes_left(1_000_000.0, 60_000_000, 0, (1, 0), 20.0, 10.0), 3);
        assert_eq!(setting_words(&l, Profile { chunk: ChunkChoice::Fixed(2 * MIB), workers: WorkerChoice::Fixed(4) }), "2 MB × 4");
        assert_eq!(setting_words(&l, Profile { chunk: ChunkChoice::Adaptive, workers: WorkerChoice::Fixed(2) }), "adaptive × 2");
    }

    /// The iPhone decides with the same words (TransferBench.swift).
    #[test]
    fn b80_both_apps_say_the_same() {
        let phone = include_str!("../../App/TransferBench.swift");
        for words in [CURRENT_NO_GOOD, "This connection is too slow for the test (", " MB/s), and these settings can't make it faster. Use the USB cable or better Wi-Fi.",
                      "Measuring the speed · 16 MB · ", " · about ", " min left", " · confirming", " · quick", "Run "] {
            assert!(phone.contains(words), "the iPhone doesn't say: {words}");
        }
        for (name, value) in [("tooSlowBelow", TOO_SLOW_BELOW), ("smallBelow", SMALL_BELOW), ("secondsPerRun", SECONDS_PER_RUN)] {
            assert!(phone.contains(&format!("static let {name}: Double = {value:.0}")) || phone.contains(&format!("static let {name}: Double = {}", value as u64)), "{name}");
        }
    }
}
