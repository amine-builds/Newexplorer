//! Build 85: text that an iPhone sends to this PC with a tap (`POST /_nx/v1/clipboard`), and the other way. Only with the word `clipboard`
//! for that iPhone, text and links only. Build 87: the last ten of each direction stay for one hour. They are only in memory, and never come to
//! the disk, into the log or into a report.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

/// The word in the capabilities of both sides.
pub const FEATURE: &str = "clipboard-v1";
pub const MAX_CHARS: usize = 100_000;
pub const LIFE: Duration = Duration::from_secs(60 * 60);
/// In each direction, for all devices together.
pub const MOST: usize = 10;
/// So often, at least, somebody looks for texts whose hour is over. A PC that was asleep does it soon after it wakes up.
const LOOKS: Duration = Duration::from_secs(15);
/// How many of the last items are remembered by their number, so that none comes twice.
const REMEMBERED: usize = 32;

/// It has no `Debug` output on purpose, so the text can't come into a log line.
struct Item {
    id: String,
    phone: String,
    text: String,
    at: Instant,
    /// This PC has sent it.
    mine: bool,
    /// It has come, and nobody has looked at it or copied it.
    new: bool,
}

/// The newest one first.
pub struct Clipboard {
    items: VecDeque<Item>,
    seen: VecDeque<String>,
    life: Duration,
    /// A thread looks after the hour of each text.
    watched: bool,
}

impl Default for Clipboard {
    fn default() -> Self { Clipboard { items: VecDeque::new(), seen: VecDeque::new(), life: LIFE, watched: false } }
}

/// The list as the engine holds it. Every text goes when its hour is over, also when nobody asks for the list.
#[derive(Default)]
pub struct Kept(Arc<Mutex<Clipboard>>);

impl Kept {
    pub fn lock(&self) -> MutexGuard<'_, Clipboard> { self.0.lock().unwrap_or_else(|p| p.into_inner()) }

    /// After a text was added. One thread is enough, and it ends with the last text.
    pub fn watch(&self) {
        let mut list = self.lock();
        if list.watched || list.items.is_empty() { return; }
        let of = Arc::downgrade(&self.0);
        list.watched = std::thread::Builder::new().name("texts".into()).spawn(move || while let Some(list) = of.upgrade() {
            let mut now = list.lock().unwrap_or_else(|p| p.into_inner());
            let Some(wait) = now.next_end(Instant::now()) else { now.watched = false; return };
            drop(now);
            drop(list);
            std::thread::sleep(wait.min(LOOKS));
        }).is_ok();
    }

    /// For tests: another time than one hour, and how many texts are in memory, without asking for the list.
    #[cfg(test)]
    pub fn set_life(&self, life: Duration) { self.lock().life = life; }
    #[cfg(test)]
    pub fn held(&self) -> usize { self.lock().items.len() }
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
    pub phone: String,
    pub begins: String,
    pub chars: usize,
    pub mine: bool,
    pub new: bool,
    pub ago: Duration,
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

impl Item {
    fn shown(&self, now: Instant) -> Waiting {
        Waiting {
            id: self.id.clone(),
            phone: self.phone.clone(),
            begins: self.text.split_whitespace().collect::<Vec<_>>().join(" ").chars().take(160).collect(),
            chars: self.text.chars().count(),
            mine: self.mine,
            new: self.new,
            ago: now.saturating_duration_since(self.at),
        }
    }
}

impl Clipboard {
    /// Takes the text of an iPhone. False: the same number was here before, because the answer to the first one was lost.
    pub fn put(&mut self, phone: &str, id: &str, text: &str, now: Instant) -> bool {
        if self.seen.iter().any(|s| s == id) { return false; }
        self.seen.push_back(id.to_string());
        while self.seen.len() > REMEMBERED { self.seen.pop_front(); }
        self.add(Item { id: id.into(), phone: phone.into(), text: text.into(), at: now, mine: false, new: true }, now);
        true
    }

    /// This text has arrived on the iPhone.
    pub fn sent(&mut self, phone: &str, id: &str, text: &str, now: Instant) {
        if self.items.iter().any(|i| i.mine && i.id == id) { return; }
        self.add(Item { id: id.into(), phone: phone.into(), text: text.into(), at: now, mine: true, new: false }, now);
    }

    fn add(&mut self, item: Item, now: Instant) {
        self.clear_old(now);
        let mine = item.mine;
        self.items.push_front(item);
        let mut count = 0;
        self.items.retain(|i| i.mine != mine || { count += 1; count <= MOST });
    }

    /// The newest one of this iPhone, until somebody has copied it or looked at it. Then no older one takes its place: it is in the list.
    pub fn waiting(&mut self, phone: &str, now: Instant) -> Option<Waiting> {
        self.clear_old(now);
        self.items.iter().find(|i| !i.mine && i.phone == phone).filter(|i| i.new).map(|i| i.shown(now))
    }

    /// How many of this iPhone nobody has looked at, for the sign.
    pub fn unseen(&mut self, phone: &str, now: Instant) -> usize {
        self.clear_old(now);
        self.items.iter().filter(|i| i.new && i.phone == phone).count()
    }

    pub fn list(&mut self, now: Instant) -> Vec<Waiting> {
        self.clear_old(now);
        self.items.iter().map(|i| i.shown(now)).collect()
    }

    /// The whole text, for Copy.
    pub fn text(&mut self, phone: &str, id: &str, now: Instant) -> Option<String> {
        self.clear_old(now);
        self.items.iter().find(|i| i.phone == phone && i.id == id).map(|i| i.text.clone())
    }

    /// After Copy. It stays in the list.
    pub fn taken(&mut self, phone: &str, id: &str) {
        self.items.iter_mut().filter(|i| i.phone == phone && i.id == id).for_each(|i| i.new = false);
    }

    /// The window shows the list.
    pub fn looked_at(&mut self) { self.items.iter_mut().for_each(|i| i.new = false); }

    /// "Clear". The numbers stay, so that a second try of an iPhone brings nothing back.
    pub fn clear(&mut self) { self.items.clear(); }

    /// The iPhone lost the word, its trust or its link here.
    pub fn forget(&mut self, phone: &str) {
        self.items.retain(|i| i.phone != phone);
    }

    fn clear_old(&mut self, now: Instant) {
        self.items.retain(|i| now.saturating_duration_since(i.at) < self.life);
    }

    /// How long until the oldest one goes. What is over goes now. None: no text is left.
    fn next_end(&mut self, now: Instant) -> Option<Duration> {
        self.clear_old(now);
        self.items.iter().map(|i| self.life.saturating_sub(now.saturating_duration_since(i.at))).min()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ONE: &str = "0123456789abcdef";
    const TWO: &str = "fedcba9876543210";
    fn number(n: u32) -> String { format!("{n:016}") }

    #[test]
    fn b87_eleven_texts_leave_the_last_ten_of_each_direction() {
        let (mut c, t) = (Clipboard::default(), Instant::now());
        for n in 0..11 { assert!(c.put(if n % 2 == 0 { "phone" } else { "other" }, &number(n), &format!("in {n}"), t)); }
        for n in 20..31 { c.sent("phone", &number(n), &format!("out {n}"), t); }
        c.sent("phone", &number(30), "out 30", t);
        let list = c.list(t);
        let of = |mine: bool| list.iter().filter(|w| w.mine == mine).map(|w| w.begins.clone()).collect::<Vec<_>>();
        assert_eq!(of(false), (1..=10).rev().map(|n| format!("in {n}")).collect::<Vec<_>>());
        assert_eq!(of(true), (21..=30).rev().map(|n| format!("out {n}")).collect::<Vec<_>>());
        // Two phones: each one's newest waits, and nothing that this PC sent does.
        assert_eq!((c.waiting("phone", t).unwrap().begins, c.waiting("other", t).unwrap().begins), ("in 10".into(), "in 9".into()));
        c.looked_at();
        assert!(c.waiting("phone", t).is_none() && c.list(t).len() == 20);
    }

    #[test]
    fn b87_a_text_stays_for_one_hour_also_after_copy() {
        let (mut c, t) = (Clipboard::default(), Instant::now());
        c.put("phone", ONE, "https://example.com/a\n  and more", t);
        let w = c.waiting("phone", t).unwrap();
        assert_eq!((w.id.as_str(), w.begins.as_str(), w.chars), (ONE, "https://example.com/a and more", 32));
        // Reading it doesn't take it.
        assert_eq!(c.text("phone", ONE, t).as_deref(), Some("https://example.com/a\n  and more"));
        c.taken("phone", TWO);
        assert!(c.waiting("phone", t).is_some(), "another number takes nothing");
        c.taken("phone", ONE);
        assert!(c.waiting("phone", t).is_none());
        let last = t + LIFE - Duration::from_secs(1);
        assert!(c.text("phone", ONE, last).is_some() && c.list(last)[0].ago == LIFE - Duration::from_secs(1));
        assert!(c.text("other", ONE, last).is_none(), "by its own phone only");
        assert!(c.list(t + LIFE).is_empty() && c.text("phone", ONE, t).is_none());
    }

    #[test]
    fn b87_an_older_text_does_not_come_into_the_bar_after_copy() {
        let (mut c, t) = (Clipboard::default(), Instant::now());
        for n in 1..4 { c.put("phone", &number(n), &format!("in {n}"), t); }
        c.put("other", &number(4), "theirs", t);
        let bar = |c: &mut Clipboard, phone: &str| c.waiting(phone, t).map(|w| w.begins);
        // An older one that was copied in the list takes nothing from the newest one.
        c.taken("phone", &number(2));
        assert_eq!((bar(&mut c, "phone").as_deref(), c.unseen("phone", t)), (Some("in 3"), 2));
        c.taken("phone", &number(3));
        assert_eq!((bar(&mut c, "phone"), bar(&mut c, "other").as_deref()), (None, Some("theirs")), "each device for itself");
        assert_eq!((c.list(t).len(), c.unseen("phone", t)), (4, 1), "it is in the list, and the sign stays");
        // What this PC sends changes nothing about it.
        c.sent("other", &number(5), "mine", t);
        assert_eq!(bar(&mut c, "other").as_deref(), Some("theirs"));
        c.put("phone", &number(6), "the next one", t);
        assert_eq!(bar(&mut c, "phone").as_deref(), Some("the next one"));
        c.looked_at();
        assert_eq!((bar(&mut c, "phone"), bar(&mut c, "other"), c.unseen("phone", t)), (None, None, 0));
    }

    /// Nobody asks for the list, and the text goes all the same. A later one has its own time.
    #[test]
    fn b87_after_its_hour_a_text_is_gone_without_a_question() {
        let (kept, t) = (Kept::default(), Instant::now());
        assert_eq!(kept.lock().next_end(t), None);
        kept.lock().put("phone", ONE, "first", t);
        kept.lock().sent("phone", TWO, "mine", t + Duration::from_secs(60));
        assert_eq!(kept.lock().next_end(t + Duration::from_secs(61)), Some(LIFE - Duration::from_secs(61)));
        for (after, next, held) in [(LIFE, Some(Duration::from_secs(60)), 1), (LIFE + Duration::from_secs(60), None, 0)] {
            assert_eq!(kept.lock().next_end(t + after), next);
            assert_eq!(kept.held(), held);
        }
        // The thread, with a shorter time.
        kept.set_life(Duration::from_millis(400));
        for round in 1..3 {
            kept.lock().put("phone", &number(round), "text", Instant::now());
            kept.watch();
            kept.watch();
            assert!(kept.held() == 1 && kept.lock().watched);
            let until = Instant::now() + Duration::from_secs(10);
            while kept.lock().watched && Instant::now() < until { std::thread::sleep(Duration::from_millis(20)); }
            assert!(kept.held() == 0 && !kept.lock().watched, "round {round}");
        }
    }

    #[test]
    fn b87_clear_and_the_end_of_the_trust_take_them_at_once() {
        let (mut c, t) = (Clipboard::default(), Instant::now());
        c.put("phone", ONE, "first", t);
        c.sent("phone", &number(1), "mine", t);
        c.put("other", TWO, "theirs", t);
        c.forget("phone");
        assert_eq!(c.list(t).iter().map(|w| w.begins.as_str()).collect::<Vec<_>>(), ["theirs"], "both directions");
        c.clear();
        assert!(c.list(t).is_empty());
        // Sent again after a lost answer.
        assert!(!c.put("phone", ONE, "first", t) && !c.put("other", TWO, "theirs", t));
        assert!(c.list(t).is_empty());
        for i in 100..200 { c.put("phone", &number(i), "x", t); }
        assert_eq!((c.seen.len(), c.items.len()), (REMEMBERED, MOST));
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
