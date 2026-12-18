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

use serde_json::{json, Value};

use crate::tuning::{ChunkChoice, Limits, Profile, WorkerChoice};

/// Smallest median gain that can be recommended.
pub const MIN_GAIN: f64 = 0.05;
/// Pairs of confirmation runs for each finalist, at first and at most.
pub const PAIRS: usize = 3;
pub const MAX_PAIRS: usize = 5;
/// Finalists taken from screening.
pub const FINALISTS: usize = 2;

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
    /// Every file arrived and matched: bytes checked and the whole run's seconds.
    Done { bytes: u64, secs: f64 },
    /// Not counted, with the reason shown to the user.
    Excluded(String),
    /// A copied file was missing, extra or different. Stops the optimization.
    IntegrityFailed,
}

impl Outcome {
    pub fn score(&self) -> Option<f64> {
        match self {
            Outcome::Done { bytes, secs } if *secs > 0.0 && *bytes > 0 => Some(*bytes as f64 / secs),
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
}

pub fn judge(pairs: &[(f64, f64)]) -> Verdict {
    let gains: Vec<f64> = pairs.iter().map(|(a, b)| b / a - 1.0).collect();
    let base: Vec<f64> = pairs.iter().map(|p| p.0).collect();
    let cand: Vec<f64> = pairs.iter().map(|p| p.1).collect();
    let median_gain = median(&gains);
    let noise = relative_mad(&base).max(relative_mad(&cand));
    let faster = pairs.iter().filter(|(a, b)| b > a).count();
    let recommend = pairs.len() >= PAIRS && median_gain > MIN_GAIN.max(noise) && faster * 2 > pairs.len();
    Verdict { pairs: pairs.len(), median_gain, noise, faster, recommend }
}

impl Verdict {
    /// Close enough that more pairs could settle it.
    fn close(&self) -> bool {
        !self.recommend && self.median_gain > MIN_GAIN
    }
}

/// One run the optimizer wants next.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Step {
    pub profile: Profile,
    pub confirm: bool,
}

#[derive(Clone, Debug)]
struct Screened {
    profile: Profile,
    tries: u32,
    score: Option<f64>,
    excluded: Vec<String>,
}

#[derive(Clone, Debug)]
struct Finalist {
    profile: Profile,
    pairs: Vec<(f64, f64)>,
    /// The half of the pair already run, waiting for its other half.
    half: Option<(bool, f64)>,
    target: usize,
    misses: u32,
    excluded: Vec<String>,
    verdict: Option<Verdict>,
}

/// Where the optimization ended.
#[derive(Clone, Debug, PartialEq)]
pub enum Ending {
    /// This setting is recommended; nothing changes until Apply.
    Recommend { profile: Profile, verdict: Verdict },
    /// The current setting stays: nothing was clearly better, or there weren't enough good runs.
    Keep(String),
    /// A copied file didn't match; nothing is recommended.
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
}

/// How many runs it may take, at least and at most, for the preview before Start.
pub fn budget(candidates: usize) -> (u32, u32) {
    let screen = candidates as u32;
    let finalists = FINALISTS.min(candidates.saturating_sub(1)) as u32;
    (screen, screen * 2 + finalists * MAX_PAIRS as u32 * 2 * 2)
}

impl Optimizer {
    pub fn new(current: Profile, candidates: Vec<Profile>) -> Optimizer {
        let mut screen: Vec<Screened> = candidates.into_iter().map(|profile| Screened { profile, tries: 0, score: None, excluded: Vec::new() }).collect();
        if !screen.iter().any(|s| s.profile == current) {
            screen.insert(0, Screened { profile: current, tries: 0, score: None, excluded: Vec::new() });
        }
        Optimizer { current, screen, finals: Vec::new(), confirming: false, ending: None, runs: 0 }
    }

    pub fn runs(&self) -> u32 {
        self.runs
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
            .map(|s| Finalist { profile: s.profile, pairs: Vec::new(), half: None, target: PAIRS, misses: 0, excluded: Vec::new(), verdict: None })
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
        if !self.confirming {
            if let Some(s) = self.screen.iter().find(|s| s.score.is_none() && s.tries < 2 && (s.tries == 0 || !s.excluded.is_empty())) {
                return Some(Step { profile: s.profile, confirm: false });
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
            return Some(Step { profile: if current_now { self.current } else { f.profile }, confirm: true });
        }
        self.finish();
        None
    }

    /// The outcome of the run [`Optimizer::next`] gave.
    pub fn record(&mut self, step: Step, outcome: Outcome) {
        self.runs += 1;
        if outcome == Outcome::IntegrityFailed {
            self.ending = Some(Ending::Failed("A copied test file didn't match, so nothing is recommended. Your settings are unchanged.".into()));
            return;
        }
        if !step.confirm {
            if let Some(s) = self.screen.iter_mut().find(|s| s.profile == step.profile && s.score.is_none()) {
                s.tries += 1;
                match &outcome {
                    Outcome::Excluded(why) => s.excluded.push(why.clone()),
                    o => s.score = o.score(),
                }
            }
            return;
        }
        let current = self.current;
        let Some(f) = self.finals.iter_mut().find(|f| f.verdict.is_none()) else { return };
        let is_current = step.profile == current;
        match (outcome.score(), &outcome) {
            (None, o) => {
                // A pair with a left-out half is dropped and run again, a few times at most.
                if let Outcome::Excluded(why) = o {
                    f.excluded.push(why.clone());
                }
                f.half = None;
                f.misses += 1;
                if f.misses > MAX_PAIRS as u32 {
                    f.verdict = Some(judge(&f.pairs));
                }
            }
            (Some(score), _) => match f.half.take() {
                None => f.half = Some((is_current, score)),
                Some((ran_current, other)) => {
                    f.pairs.push(if ran_current { (other, score) } else { (score, other) });
                    if f.pairs.len() >= f.target {
                        let v = judge(&f.pairs);
                        if v.close() && f.pairs.len() < MAX_PAIRS {
                            f.target = f.pairs.len() + 1;
                        } else {
                            f.verdict = Some(v);
                        }
                    }
                }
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
            "current": s.profile == self.current, "score": s.score, "excluded": s.excluded,
        })).collect();
        let finals: Vec<Value> = self.finals.iter().map(|f| json!({
            "profile": f.profile.to_json(), "effective": effective(limits, f.profile, largest),
            "pairs": f.pairs.iter().map(|(a, b)| json!([a, b])).collect::<Vec<_>>(),
            "excluded": f.excluded,
            "verdict": f.verdict.as_ref().map(|v| json!({"pairs": v.pairs, "median_gain": v.median_gain, "noise": v.noise, "faster": v.faster, "recommend": v.recommend})),
        })).collect();
        let ending = match &self.ending {
            None => json!({"state": "running"}),
            Some(Ending::Recommend { profile, verdict }) => json!({"state": "recommend", "profile": profile.to_json(), "median_gain": verdict.median_gain, "noise": verdict.noise, "pairs": verdict.pairs, "faster": verdict.faster}),
            Some(Ending::Keep(why)) => json!({"state": "keep", "why": why}),
            Some(Ending::Failed(why)) => json!({"state": "failed", "why": why}),
            Some(Ending::Stopped) => json!({"state": "stopped"}),
        };
        json!({"current": self.current.to_json(), "screen": screen, "finalists": finals, "ending": ending, "runs": self.runs})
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
        Outcome::Done { bytes: 512 * MIB, secs: 512.0 / mb_s }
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
        assert_eq!(budget(8), (8, 16 + 2 * MAX_PAIRS as u32 * 4));
    }
}
