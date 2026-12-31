//! Build 85: a running copy keeps this PC awake, on battery too.
//!
//! Every place where bytes of a copy move calls `bytes_moved`. At most once in 30 seconds that sets Windows' idle clock back, as
//! a key press does. No lasting request is made (ES_CONTINUOUS, PowerSetRequest): with Modern Standby, Windows ends one on
//! battery 5 minutes after the sleep time. So nothing has to be taken back either. A copy that has ended, waits or stands still
//! moves no bytes, and from then on the PC sleeps after its own time. A closed lid and Sleep in the Start menu work as always.
//!
//! Build 86: while Away is open and the charger is in, this PC doesn't fall asleep (`Kept`). That is a lasting request, so
//! nothing has to happen for it, and it is only made with the charger in.
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::OnceLock;
use std::time::Instant;

const EVERY_MS: u64 = 30_000;

struct Awake {
    /// When the clock was last set back, in milliseconds. NEVER: not yet.
    last: AtomicU64,
}

const NEVER: u64 = u64::MAX;
static AWAKE: Awake = Awake { last: AtomicU64::new(NEVER) };

impl Awake {
    /// Bytes moved at `now`. True for one caller in 30 seconds, who sets the clock back.
    fn due(&self, now: u64) -> bool {
        let last = self.last.load(Ordering::Relaxed);
        (last == NEVER || now.saturating_sub(last) >= EVERY_MS)
            && self.last.compare_exchange(last, now, Ordering::Relaxed, Ordering::Relaxed).is_ok()
    }
}

/// Bytes of a copy have just moved, in either direction. Call it from nowhere else.
pub fn bytes_moved() {
    #[cfg(test)]
    CALLS.with(|c| c.set(c.get() + 1));
    static START: OnceLock<Instant> = OnceLock::new();
    let now = START.get_or_init(Instant::now).elapsed().as_millis() as u64;
    if AWAKE.due(now) { set_idle_clock_back(); }
}

const ES_SYSTEM_REQUIRED: u32 = 0x0000_0001;
const ES_CONTINUOUS: u32 = 0x8000_0000;

/// Build 86: keeps this PC awake from the thread that has it, for as long as it says so. The request belongs to that thread and
/// ends with it.
#[derive(Default)]
pub struct Kept {
    on: bool,
    /// Another thread couldn't take the request back.
    _here: std::marker::PhantomData<*const ()>,
}

impl Kept {
    pub fn keep(&mut self, on: bool) {
        if self.on != on && ask_windows(ES_CONTINUOUS | if on { ES_SYSTEM_REQUIRED } else { 0 }) { self.on = on; }
    }
}

impl Drop for Kept {
    fn drop(&mut self) { self.keep(false); }
}

#[cfg(windows)]
fn ask_windows(flags: u32) -> bool {
    #[link(name = "kernel32")]
    extern "system" {
        fn SetThreadExecutionState(flags: u32) -> u32;
    }
    unsafe { SetThreadExecutionState(flags) != 0 }
}

#[cfg(all(not(windows), not(test)))]
fn ask_windows(_flags: u32) -> bool { true }

#[cfg(all(not(windows), test))]
fn ask_windows(flags: u32) -> bool { ASKED.with(|a| a.borrow_mut().push(flags)); true }

#[cfg(windows)]
fn set_idle_clock_back() {
    static SAID: std::sync::Once = std::sync::Once::new();
    if !ask_windows(ES_SYSTEM_REQUIRED) {
        SAID.call_once(|| crate::nxlog::log("Windows didn't set its idle clock back during a copy"));
    }
}

#[cfg(not(windows))]
fn set_idle_clock_back() {}

#[cfg(test)]
thread_local! {
    static CALLS: std::cell::Cell<usize> = const { std::cell::Cell::new(0) };
    #[cfg(not(windows))]
    static ASKED: std::cell::RefCell<Vec<u32>> = const { std::cell::RefCell::new(Vec::new()) };
}

/// How often `work` said on this thread that bytes of a copy moved.
#[cfg(test)]
pub fn calls_during(work: impl FnOnce()) -> usize {
    let before = CALLS.with(|c| c.get());
    work();
    CALLS.with(|c| c.get()) - before
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn b85_the_idle_clock_is_set_back_every_30_seconds_and_only_while_bytes_move() {
        let awake = Awake { last: AtomicU64::new(NEVER) };
        let back = |times: &[u64]| times.iter().copied().filter(|t| awake.due(*t)).collect::<Vec<_>>();
        // Ten seconds of copying after the start: once, with the first bytes.
        assert_eq!(back(&[0, 40, 1_000, 5_000, 10_000]), [0]);
        // A copy of two minutes: every 30 seconds, not with every piece.
        let two_minutes: Vec<u64> = (0..1200).map(|i| 10_100 + i * 100).collect();
        assert_eq!(back(&two_minutes), [30_000, 60_000, 90_000, 120_000]);
        // It stands still or has ended: nobody calls, so nothing happens. The next copy sets it back with its first bytes.
        assert_eq!(back(&[900_000, 900_050]), [900_000]);
    }

    #[test]
    fn b85_two_copies_at_once_set_it_back_once() {
        let awake = Awake { last: AtomicU64::new(NEVER) };
        let hits = AtomicU64::new(0);
        std::thread::scope(|s| {
            for _ in 0..8 { s.spawn(|| for t in 0..1000u64 { if awake.due(30_000 + t % 7) { hits.fetch_add(1, Ordering::Relaxed); } }); }
        });
        assert_eq!(hits.load(Ordering::Relaxed), 1);
    }

    /// A new way to copy has to say so too. Going to the iPhone, a file is counted by the iPhone itself (`PhoneTransfers`).
    #[test]
    fn b85_every_way_to_copy_says_that_bytes_move() {
        for (what, source, places) in [
            ("an upload in pieces", include_str!("fs_ops.rs"), 1),
            ("an upload in one request, and the iPhone's own count", include_str!("server.rs"), 2),
            ("a copy inside this PC for the iPhone", include_str!("server_copy.rs"), 1),
            ("a copy or move in the window", include_str!("pc_files.rs"), 1),
            ("Send to iPhone in pieces and whole, and iPhone files saved as a ZIP", include_str!("usb_bridge.rs"), 3),
            ("Save to PC", include_str!("usb_bridge/save_run.rs"), 1),
        ] {
            let code = source.split("\nmod tests {").next().unwrap();
            assert_eq!(code.matches("crate::awake::bytes_moved()").count(), places, "{what}");
        }
    }

    /// Windows takes the call. Whether the PC stays awake can only be seen on one that runs on battery.
    #[test]
    fn b86_a_lasting_request_is_made_once_and_taken_back() {
        let mut kept = Kept::default();
        // The charger comes in, stays in, goes out, comes in again, and Away closes.
        for on in [true, true, false, false, true] { kept.keep(on); assert_eq!(kept.on, on); }
        drop(kept);
        // One that never asked has nothing to take back.
        drop(Kept::default());
        #[cfg(not(windows))]
        assert_eq!(ASKED.with(|a| a.take()), [0x8000_0001, 0x8000_0000, 0x8000_0001, 0x8000_0000]);
    }

    #[test]
    fn b85_the_call_works() {
        set_idle_clock_back();
        assert_eq!(calls_during(|| { bytes_moved(); bytes_moved(); }), 2);
    }
}
