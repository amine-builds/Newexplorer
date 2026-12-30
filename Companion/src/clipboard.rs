//! Build 85: text that an iPhone sends to this PC with a tap (`POST /_nx/v1/clipboard`). Only with the word `clipboard`
//! for that iPhone, text and links only, one item for each iPhone. It waits in memory until someone presses Copy in the
//! window, for ten minutes at most, and never comes to the disk, into the log or into a report.

use std::collections::{HashMap, VecDeque};
use std::time::{Duration, Instant};

/// The word in the capabilities of both sides.
pub const FEATURE: &str = "clipboard-v1";
pub const MAX_CHARS: usize = 100_000;
pub const LIFE: Duration = Duration::from_secs(10 * 60);
/// How many of the last items are remembered by their number, so that none comes twice.
const REMEMBERED: usize = 32;

/// It has no `Debug` output on purpose, so the text can't come into a log line.
struct Item {
    id: String,
    text: String,
    at: Instant,
}

#[derive(Default)]
pub struct Clipboard {
    items: HashMap<String, Item>,
    seen: VecDeque<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Refused {
    /// Nothing in it, or not text.
    Empty,
    TooLong,
}

impl Refused {
    pub fn word(self) -> &'static str {
        match self {
            Refused::Empty => "empty",
            Refused::TooLong => "too_long",
        }
    }
}

/// What the window shows before Copy.
#[derive(Clone, PartialEq)]
pub struct Waiting {
    pub id: String,
    pub begins: String,
    pub chars: usize,
}

/// The number of an item, as its sender makes it: 16 to 64 letters and digits.
pub fn clean_id(raw: Option<&str>) -> Option<String> {
    let id = raw?.trim();
    ((16..=64).contains(&id.len()) && id.bytes().all(|b| b.is_ascii_alphanumeric())).then(|| id.to_string())
}

/// Text as it may be sent, in either direction.
pub fn check(bytes: &[u8]) -> Result<&str, Refused> {
    let text = std::str::from_utf8(bytes).map_err(|_| Refused::Empty)?;
    if text.trim().is_empty() || text.contains('\0') { return Err(Refused::Empty); }
    if text.chars().count() > MAX_CHARS { return Err(Refused::TooLong); }
    Ok(text)
}

impl Clipboard {
    /// Takes the text of one iPhone, in place of the one that still waits. The same number again changes nothing: the
    /// answer to the first one was lost.
    pub fn put(&mut self, phone: &str, id: &str, text: &str, now: Instant) {
        self.clear_old(now);
        if self.seen.iter().any(|s| s == id) { return; }
        self.seen.push_back(id.to_string());
        while self.seen.len() > REMEMBERED { self.seen.pop_front(); }
        self.items.insert(phone.to_string(), Item { id: id.to_string(), text: text.to_string(), at: now });
    }

    pub fn waiting(&mut self, phone: &str, now: Instant) -> Option<Waiting> {
        self.clear_old(now);
        self.items.get(phone).map(|i| Waiting {
            id: i.id.clone(),
            begins: i.text.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(160).collect(),
            chars: i.text.chars().count(),
        })
    }

    /// The whole text, for Copy. It stays until `taken`, so a Copy that fails loses nothing.
    pub fn text(&mut self, phone: &str, id: &str, now: Instant) -> Option<String> {
        self.clear_old(now);
        self.items.get(phone).filter(|i| i.id == id).map(|i| i.text.clone())
    }

    pub fn taken(&mut self, phone: &str, id: &str) {
        if self.items.get(phone).is_some_and(|i| i.id == id) { self.items.remove(phone); }
    }

    /// The iPhone lost the word, its trust or its link here.
    pub fn forget(&mut self, phone: &str) {
        self.items.remove(phone);
    }

    fn clear_old(&mut self, now: Instant) {
        self.items.retain(|_, i| now.saturating_duration_since(i.at) < LIFE);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ONE: &str = "0123456789abcdef";
    const TWO: &str = "fedcba9876543210";

    #[test]
    fn b85_an_item_waits_until_copy_or_ten_minutes() {
        let (mut c, t) = (Clipboard::default(), Instant::now());
        c.put("phone", ONE, "https://example.com/a\n  and more", t);
        let w = c.waiting("phone", t).unwrap();
        assert_eq!((w.id.as_str(), w.begins.as_str(), w.chars), (ONE, "https://example.com/a and more", 32));
        // Reading it doesn't take it.
        assert_eq!(c.text("phone", ONE, t).as_deref(), Some("https://example.com/a\n  and more"));
        assert!(c.waiting("phone", t + LIFE - Duration::from_secs(1)).is_some());
        assert!(c.waiting("phone", t + LIFE).is_none() && c.text("phone", ONE, t).is_none());
        c.put("phone", TWO, "again", t);
        c.taken("phone", ONE);
        assert!(c.waiting("phone", t).is_some(), "another number takes nothing");
        c.taken("phone", TWO);
        assert!(c.waiting("phone", t).is_none());
    }

    #[test]
    fn b85_none_comes_twice_and_a_new_one_takes_the_place_of_the_old() {
        let (mut c, t) = (Clipboard::default(), Instant::now());
        c.put("phone", ONE, "first", t);
        c.taken("phone", ONE);
        c.put("phone", ONE, "first", t);
        assert!(c.waiting("phone", t).is_none(), "sent again after a lost answer");
        c.put("phone", TWO, "second", t);
        c.put("phone", "aaaaaaaaaaaaaaaa", "third", t);
        assert_eq!(c.waiting("phone", t).unwrap().begins, "third");
        // Two iPhones, one item each; one of them loses its trust.
        c.put("other", "bbbbbbbbbbbbbbbb", "theirs", t);
        c.forget("phone");
        assert!(c.waiting("phone", t).is_none() && c.waiting("other", t).is_some());
        for i in 0..100 { c.put("phone", &format!("{i:016}"), "x", t); }
        assert_eq!((c.seen.len(), c.items.len()), (REMEMBERED, 2));
    }

    #[test]
    fn b85_only_text_and_no_more_than_it_may_be() {
        assert_eq!(check("ä".repeat(MAX_CHARS).as_bytes()).map(|t| t.chars().count()), Ok(MAX_CHARS));
        assert_eq!(check("ä".repeat(MAX_CHARS + 1).as_bytes()), Err(Refused::TooLong));
        for none in [&b""[..], b"  \r\n", b"\xff\xfe picture", b"a\0b"] { assert_eq!(check(none), Err(Refused::Empty)); }
        assert_eq!(clean_id(Some(" 0123456789abcdef ")).as_deref(), Some(ONE));
        for wrong in [None, Some(""), Some("short"), Some("0123456789abcde/"), Some(&"a".repeat(65) as &str)] { assert_eq!(clean_id(wrong), None); }
    }
}
