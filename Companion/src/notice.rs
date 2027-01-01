//! Build 87: a notice of Windows when a text has come and nobody has the window in front. It names the device, and never the words of the text.
//! A click opens the window with the texts.

use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Mutex;
use std::time::{Duration, Instant};

/// The window says it with each status it asks for, about every 1.5 seconds.
static IN_FRONT: Mutex<Option<Instant>> = Mutex::new(None);
/// The notice was clicked, and no window has heard of it yet.
static ASKED: AtomicBool = AtomicBool::new(false);
const LATELY: Duration = Duration::from_secs(4);

pub fn window_in_front() {
    *IN_FRONT.lock().unwrap_or_else(|p| p.into_inner()) = Some(Instant::now());
}

fn is_needed(in_front: Option<Instant>, now: Instant) -> bool {
    in_front.is_none_or(|at| now.saturating_duration_since(at) > LATELY)
}

/// The title and the line under it. Windows takes 63 and 255 characters.
fn words(device: &str) -> (String, &'static str) {
    let name: String = device.chars().map(|c| if c.is_control() { ' ' } else { c }).collect();
    let name = match name.trim() { "" => "your device", n => n };
    let all = format!("New text from {name}");
    let title = if all.encode_utf16().count() > 60 {
        let mut short = String::new();
        for c in all.chars() {
            if short.encode_utf16().count() + c.len_utf16() > 59 { break; }
            short.push(c);
        }
        short.trim_end().to_string() + "…"
    } else { all };
    (title, "Click to open it in NewExplorer.")
}

pub fn text_from(device: &str) {
    if !is_needed(*IN_FRONT.lock().unwrap_or_else(|p| p.into_inner()), Instant::now()) { return; }
    let (title, line) = words(device);
    crate::windows_tray::notice(&title, line);
}

/// Somebody has clicked the notice.
#[cfg_attr(not(windows), allow(dead_code))]
pub fn clicked() { ASKED.store(true, Ordering::SeqCst); }

/// True once: the window in front opens the texts.
pub fn take_asked() -> bool { ASKED.swap(false, Ordering::SeqCst) }

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn b87_the_notice_names_the_device_and_comes_only_while_nobody_looks() {
        assert_eq!(words("My phone"), ("New text from My phone".into(), "Click to open it in NewExplorer."));
        assert_eq!(words("  \n").0, "New text from your device");
        assert_eq!(words("a\r\nb").0, "New text from a  b");
        let long = words(&"😀".repeat(80)).0;
        assert!(long.ends_with('…') && long.encode_utf16().count() <= 63, "{long}");
        let now = Instant::now() + Duration::from_secs(60);
        assert!(is_needed(None, now));
        assert!(!is_needed(Some(now), now) && !is_needed(Some(now - LATELY), now));
        assert!(is_needed(Some(now - LATELY - Duration::from_millis(1)), now));
    }
}
