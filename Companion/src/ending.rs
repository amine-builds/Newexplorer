//! Build 86: why the engine ends, one record each time. After five of six updates it was gone when the window was opened next, and nothing
//! said why. The first reason that is said counts. An engine that is stopped from outside can't say anything, so a small file beside the log
//! stays behind, and the next one says it in its place.

use std::fs;
use std::path::{Path, PathBuf};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
#[cfg_attr(not(windows), allow(dead_code))]
pub enum Why {
    /// Quit in the menu of the tray.
    Quit,
    /// The new Companion has started after an update.
    Update,
    /// The person signs out of Windows, or the PC goes off or starts again.
    SignOut,
    /// Another setup has asked Windows to close the programs that use its files.
    ForSetup,
    /// Another program has closed its hidden window.
    Closed,
    /// Windows gave no window for the tray, or its messages have ended.
    NoTray,
    /// No port for the PC's files was free.
    NoPort,
    /// Said by the next one: the PC has started again since.
    PcOff,
    /// Said by the next one: stopped from outside (setup, Task Manager), or a crash.
    NoWord,
}

impl Why {
    pub fn word(self) -> &'static str {
        match self {
            Why::Quit => "quit",
            Why::Update => "update",
            Why::SignOut => "sign_out",
            Why::ForSetup => "for_setup",
            Why::Closed => "closed",
            Why::NoTray => "no_tray",
            Why::NoPort => "no_port",
            Why::PcOff => "pc_off",
            Why::NoWord => "no_word",
        }
    }
}

/// For the report.
pub fn words(word: &str) -> &'static str {
    match word {
        "quit" => "Quit in the menu of its icon",
        "update" => "after an update, the new one goes on",
        "sign_out" => "Windows signed out, went off or started again",
        "for_setup" => "a setup asked for it",
        "closed" => "another program closed it",
        "no_tray" => "Windows gave it no icon",
        "no_port" => "no port was free",
        "pc_off" => "without a word, and the PC has started again since",
        "no_word" => "without a word: stopped from outside, by a setup or Task Manager, or a crash",
        _ => "not known",
    }
}

const FILE: &str = "engine-running";

fn file() -> PathBuf { crate::nxlog::path().with_file_name(FILE) }

/// This engine runs now. Returns what the one before has left: how it ended and when it had started.
fn begin(file: &Path, pid: u32, now_ms: u64, pc_started_ms: Option<u64>) -> Option<(Why, u64)> {
    let before = fs::read_to_string(file).ok();
    if let Some(dir) = file.parent() { let _ = fs::create_dir_all(dir); }
    let _ = fs::write(file, format!("{pid} {now_ms}"));
    let started = before?.split_once(' ')?.1.trim().parse::<u64>().ok()?;
    Some((if pc_started_ms.is_some_and(|t| started < t) { Why::PcOff } else { Why::NoWord }, started))
}

/// Takes the file away, when it is this engine's own.
fn end(file: &Path, pid: u32) {
    if fs::read_to_string(file).is_ok_and(|t| t.split_once(' ').is_some_and(|(p, _)| p == pid.to_string())) { let _ = fs::remove_file(file); }
}

/// At the start, once it is sure that no other engine runs.
pub fn started() {
    let now = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis() as u64;
    if let Some((why, since)) = begin(&file(), std::process::id(), now, pc_started(now)) {
        crate::nxlog::event_now("engine_end", serde_json::json!({ "reason": why.word(), "since": since }));
    }
}

/// The record is on the disk when this returns: after some of these Windows gives no more time.
pub fn says(why: Why) {
    #[cfg(test)]
    tests::SAID.with(|s| s.borrow_mut().push(why));
    #[cfg(not(test))]
    {
        static SAID: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
        if SAID.swap(true, std::sync::atomic::Ordering::SeqCst) { return; }
        crate::nxlog::event_now("engine_end", serde_json::json!({ "reason": why.word() }));
        end(&file(), std::process::id());
    }
}

#[cfg(windows)]
fn pc_started(now_ms: u64) -> Option<u64> {
    #[link(name = "kernel32")]
    extern "system" { fn GetTickCount64() -> u64; }
    now_ms.checked_sub(unsafe { GetTickCount64() })
}
#[cfg(not(windows))]
fn pc_started(_: u64) -> Option<u64> { None }

#[cfg(test)]
pub mod tests {
    use super::*;

    thread_local! {
        /// What was said in this test.
        pub static SAID: std::cell::RefCell<Vec<Why>> = const { std::cell::RefCell::new(Vec::new()) };
    }

    #[test]
    fn b86_an_engine_that_was_stopped_from_outside_is_told_by_the_next_one() {
        let dir = std::env::temp_dir().join(format!("nx-ending-{}", crate::crypto::generate_hex_id().unwrap()));
        let file = dir.join(FILE);
        assert_eq!(begin(&file, 10, 1_000, Some(500)), None, "the first one ever");
        assert_eq!(begin(&file, 11, 9_000, Some(500)), Some((Why::NoWord, 1_000)), "stopped while the PC stayed on");
        assert_eq!(begin(&file, 12, 30_000, Some(20_000)), Some((Why::PcOff, 9_000)), "the PC has started again since");
        // This one says why it ends, so the next one has nothing to add.
        end(&file, 11);
        assert!(file.exists(), "not its own");
        end(&file, 12);
        assert_eq!(begin(&file, 13, 40_000, Some(20_000)), None);
        fs::write(&file, "half").unwrap();
        assert_eq!(begin(&file, 14, 50_000, None), None);
        assert_eq!(begin(&file, 15, 60_000, None), Some((Why::NoWord, 50_000)));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn b86_each_reason_has_its_words_and_leaves_this_pc() {
        for why in [Why::Quit, Why::Update, Why::SignOut, Why::ForSetup, Why::Closed, Why::NoTray, Why::NoPort, Why::PcOff, Why::NoWord] {
            assert_ne!(words(why.word()), words("something else"), "{why:?}");
            let kept = crate::nxlog::export_line("engine_end", "", serde_json::json!({ "reason": why.word(), "since": 5 })).unwrap();
            assert!(kept.contains(why.word()) && kept.contains("\"since\":5"), "{kept}");
        }
    }
}
