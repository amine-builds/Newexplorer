use super::*;
use std::collections::VecDeque;
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering::SeqCst};
use std::time::Instant;

thread_local! {
    /// What this test's thread has told the log about Away. The report goes by the last one.
    pub(super) static STEPS: std::cell::RefCell<Vec<(&'static str, &'static str)>> = const { std::cell::RefCell::new(Vec::new()) };
}

const NOW: u64 = 1_800_000_000;

/// A PC whose clock, network and Dynu the test turns.
pub(super) struct Pc {
    ms: AtomicU64,
    pub(super) date: AtomicU64,
    day: AtomicU64,
    home: Mutex<Option<Ipv4Addr>>,
    plugged: AtomicBool,
    broken_protector: AtomicBool,
    answers: Mutex<VecDeque<Option<&'static str>>>,
    asked: Mutex<Vec<(String, String)>>,
    asking: Mutex<()>,
}

impl Pc {
    pub(super) fn new() -> Arc<Pc> {
        Arc::new(Pc { ms: AtomicU64::new(5_000), date: AtomicU64::new(NOW), day: AtomicU64::new(20270115), home: Mutex::new(Some(HOME)),
            plugged: AtomicBool::new(true), broken_protector: AtomicBool::new(false), answers: Default::default(), asked: Default::default(), asking: Mutex::new(()) })
    }
    /// Time goes by, on both clocks.
    pub(super) fn pass(&self, seconds: u64) { self.ms.fetch_add(seconds * 1000, SeqCst); self.date.fetch_add(seconds, SeqCst); }
    fn asked(&self) -> usize { lock(&self.asked).len() }
}

const HOME: Ipv4Addr = Ipv4Addr::new(192, 0, 2, 20);

pub(super) struct Hidden(pub(super) bool);
impl Protector for Hidden {
    fn protect(&self, plain: &[u8]) -> Option<Vec<u8>> { (!self.0).then(|| plain.iter().map(|b| b ^ 0x5a).collect()) }
    fn unprotect(&self, blob: &[u8]) -> Option<Vec<u8>> { self.protect(blob) }
}

impl World for Arc<Pc> {
    fn running_ms(&self) -> u64 { self.ms.load(SeqCst) }
    fn date(&self) -> u64 { self.date.load(SeqCst) }
    fn day(&self) -> u32 { self.day.load(SeqCst) as u32 }
    fn home(&self) -> Option<Ipv4Addr> { *lock(&self.home) }
    fn has(&self, ip: Ipv4Addr) -> bool { *lock(&self.home) == Some(ip) }
    fn router(&self) -> Option<Ipv4Addr> { Some(Ipv4Addr::new(192, 168, 1, 1)) }
    fn plugged(&self) -> bool { self.plugged.load(SeqCst) }
    fn ask_dynu(&self, name: &str, hash: &str) -> Option<String> {
        lock(&self.asked).push((name.into(), hash.into()));
        let _wait = lock(&self.asking);
        lock(&self.answers).pop_front().unwrap_or(Some("nochg")).map(String::from)
    }
    fn protector(&self) -> &dyn Protector { if self.broken_protector.load(SeqCst) { &Hidden(true) } else { &Hidden(false) } }
}

/// A way in that only counts.
#[derive(Default)]
struct Way {
    open: AtomicU64,
    closed: AtomicUsize,
    says: Mutex<Option<NoWay>>,
    /// The certificates it was opened with.
    pins: Mutex<Vec<String>>,
}

impl WayIn for Way {
    fn open(&self, port: u16, own: &Own) -> Result<(), NoWay> {
        if let Some(no) = *lock(&self.says) { return Err(no); }
        assert_eq!(self.open.swap(port as u64, SeqCst), 0, "opened twice");
        lock(&self.pins).push(own.pin());
        Ok(())
    }
    fn close(&self) { self.open.store(0, SeqCst); self.closed.fetch_add(1, SeqCst); }
}

impl Way { fn is_open(&self) -> bool { self.open.load(SeqCst) != 0 } }

pub(super) fn folder(name: &str) -> PathBuf {
    let dir = std::env::temp_dir().join(format!("nx86-away-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    dir
}

/// A Companion that starts, with a way in.
fn start(pc: &Arc<Pc>, dir: &Path) -> (SharedAway, Arc<Way>) {
    let (away, way) = (Arc::new(Away::with(Box::new(pc.clone()))), Arc::new(Way::default()));
    away.use_way(way.clone());
    away.use_dir(dir);
    (away, way)
}

fn saved(dir: &Path) -> Value { serde_json::from_str(&fs::read_to_string(dir.join(FILE)).unwrap()).unwrap() }

/// The thread that watches the time looks now.
fn look(away: &Away) -> Option<Duration> { let n = away.inner().opening; away.look(n) }

fn until(what: &str, ok: impl Fn() -> bool) {
    let t = Instant::now();
    while !ok() { assert!(t.elapsed() < Duration::from_secs(20), "{what}"); thread::sleep(Duration::from_millis(5)); }
}

#[test]
fn b86_without_a_way_in_nobody_can_open_away() {
    let dir = folder("none");
    let pc = Pc::new();
    let away = Arc::new(Away::with(Box::new(pc.clone())));
    away.use_dir(&dir);
    assert_eq!(away.open(12), Err(AwayError::NotBuilt));
    for no in [away.set_port(23_456), away.set_address("203.0.113.7"), away.set_name("my-pc.example.net", "x"), away.rule_made()] {
        assert_eq!(no, Err(AwayError::NotBuilt));
    }
    assert_eq!(away.window(), json!({ "built": false }), "the window shows no card");
    assert_eq!((away.for_phone(true, true), away.for_phone(false, false)), (None, None), "the iPhone hears nothing");
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 0, "and no file is made");
    // A file of a later version that was open: closed here, and closed when that version comes back.
    fs::write(dir.join(FILE), json!({ "version": 1, "port": 28431, "end": NOW + 600, "seen": NOW, "door": "x" }).to_string()).unwrap();
    let away = Arc::new(Away::with(Box::new(pc)));
    away.use_dir(&dir);
    assert_eq!(away.left(), 0);
    assert_eq!((&saved(&dir)["end"], &saved(&dir)["port"], &saved(&dir)["door"]), (&Value::Null, &json!(28431), &json!("x")));
    // The program gives it one in one place, before it reads whether Away was open, and only to the Companion with its window.
    let code = |source: &'static str| source.split("\nmod tests {").next().unwrap();
    let main = code(include_str!("../main.rs"));
    let (way, file) = (main.find("if gui_tray_mode { away.use_way(").unwrap(), main.find("away.use_dir(").unwrap());
    assert!(way < file && main.matches("use_way(").count() == 1);
    for (name, source) in [("usb_bridge.rs", include_str!("../usb_bridge.rs")), ("server.rs", include_str!("../server.rs"))] {
        assert!(!code(source).contains("use_way("), "{name}");
    }
}

#[test]
fn b86_away_opens_for_12_hours_or_7_days_and_closes_by_itself() {
    let dir = folder("time");
    let pc = Pc::new();
    let (away, way) = start(&pc, &dir);
    assert_eq!((away.left(), way.is_open()), (0, false), "closed at the first start");
    for hours in [0, 1, 11, 13, 24, 169, u64::MAX] { assert_eq!(away.open(hours), Err(AwayError::BadTime), "{hours}"); }
    for (hours, seconds) in [(12, 12 * HOUR), (168, 7 * DAY)] {
        away.open(hours).unwrap();
        assert_eq!((away.left(), way.is_open()), (seconds, true));
        assert_eq!(away.open(hours), Err(AwayError::IsOpen));
        assert_eq!(away.window()["open"], true);
        pc.pass(seconds - 10);
        assert_eq!(look(&away), Some(Duration::from_secs(10)), "the next look is at the end, not 30 seconds later");
        assert!(way.is_open());
        pc.pass(10);
        assert_eq!((away.left(), away.window()["open"].as_bool()), (0, Some(false)), "over, before anybody looks");
        assert_eq!(look(&away), None);
        // Its own thread may be the one that closes it.
        until("closed, and saved as closed", || !way.is_open() && saved(&dir)["end"] == Value::Null);
    }
    // Close now.
    away.open(12).unwrap();
    pc.pass(60);
    away.close().unwrap();
    assert_eq!((away.left(), way.is_open(), &saved(&dir)["end"]), (0, false, &Value::Null));
    let closed = way.closed.load(SeqCst);
    away.close().unwrap();
    assert_eq!(way.closed.load(SeqCst), closed, "closing twice does nothing");
}

/// The third choice. Neither the time nor the clock of this PC ends it, only somebody.
#[test]
fn b86_always_stays_open_until_somebody_closes_it_also_after_a_restart() {
    let dir = folder("always");
    let pc = Pc::new();
    let (away, way) = start(&pc, &dir);
    away.open_always().unwrap();
    assert_eq!(STEPS.with_borrow(|s| *s.last().unwrap()), ("open", "by_hand"));
    assert_eq!((away.open(12), away.open_always()), (Err(AwayError::IsOpen), Err(AwayError::IsOpen)));
    for _ in 0..3 {
        pc.pass(30 * DAY);
        assert_eq!(look(&away), Some(LOOK_EVERY));
        assert_eq!((way.is_open(), away.window()["open"].as_bool(), away.window()["always"].as_bool()), (true, Some(true), Some(true)));
    }
    // An older app knows no "always". It hears 7 days, each time anew.
    let told = away.for_phone(true, true).unwrap();
    assert_eq!((&told["open"], &told["left"], &told["always"]), (&json!(true), &json!(7 * DAY), &json!(true)));
    // The file has an end that an older Companion doesn't believe: it stays closed there.
    let file = saved(&dir);
    assert!(file["end"].as_u64().unwrap() - file["seen"].as_u64().unwrap() > 7 * DAY);
    // The PC starts again, a year later and also with a clock that was set back.
    for date in [NOW + 365 * DAY, NOW - 300 * DAY] {
        let next = Pc::new();
        next.ms.store(0, SeqCst);
        next.date.store(date, SeqCst);
        let copy = folder("always-copy");
        fs::copy(dir.join(FILE), copy.join(FILE)).unwrap();
        let (again, way) = start(&next, &copy);
        assert_eq!((way.is_open(), again.window()["always"].as_bool(), again.window()["notice"].is_null()), (true, Some(true), true));
        assert_eq!(STEPS.with_borrow(|s| *s.last().unwrap()), ("open", "restart"));
        assert_eq!(way.open.load(SeqCst), away.inner().saved.port as u64, "at the same port");
        again.close().unwrap();
        // Closed by somebody: it stays closed.
        let (third, way) = start(&next, &copy);
        assert_eq!((third.left(), way.is_open(), &third.window()["always"]), (0, false, &json!(false)));
    }
    away.close().unwrap();
    // With an end nothing says "always".
    away.open(168).unwrap();
    assert!(away.window()["always"] == json!(false) && away.for_phone(true, true).unwrap().get("always").is_none());
    away.close().unwrap();
}

/// A new certificate came only while Away was closed, and with "always" it never is.
#[test]
fn b86_always_open_the_door_gets_its_next_certificate_and_the_iphones_hear_of_it_in_time() {
    let dir = folder("next-door");
    let pc = Pc::new();
    let (away, way) = start(&pc, &dir);
    away.open_always().unwrap();
    let pins = || lock(&way.pins).clone();
    let told = || { let t = away.for_phone(true, true).unwrap(); (t["door"].as_str().unwrap().to_string(), t["door_next"].as_str().map(str::to_string)) };
    let (first, end) = (away.own().unwrap(), away.own().unwrap().until);
    let on = |date: u64| { pc.pass(date - pc.date.load(SeqCst)); look(&away); };
    on(end - 101 * DAY);
    assert_eq!(told(), (first.pin(), None), "it still holds for long enough");
    // 100 days before the end the next one is there, and the door keeps the old one.
    on(end - 99 * DAY);
    let (now, next) = told();
    let next = next.expect("the next one");
    assert!(now == first.pin() && next != first.pin());
    on(end - 2 * DAY);
    assert_eq!((told(), pins()), ((first.pin(), Some(next.clone())), vec![first.pin()]), "nothing was closed meanwhile");
    // A restart in this time knows both.
    let copy = folder("next-door-copy");
    fs::copy(dir.join(FILE), copy.join(FILE)).unwrap();
    let (again, _) = start(&pc, &copy);
    let t = again.for_phone(true, true).unwrap();
    assert_eq!((t["door"].as_str(), t["door_next"].as_str()), (Some(first.pin().as_str()), Some(next.as_str())));
    // Closed by hand and opened again: the iPhones that were at home know this one already.
    again.close().unwrap();
    assert_eq!(again.for_phone(true, true).unwrap()["door"].as_str(), Some(next.as_str()));
    again.open(12).unwrap();
    again.close().unwrap();
    // One day before the end the door changes. Away stays open.
    on(end - DAY);
    until("the door has changed", || pins().len() == 2);
    assert_eq!((pins(), way.is_open()), (vec![first.pin(), next.clone()], true));
    assert_eq!(told(), (next.clone(), None));
    assert!(away.window()["always"] == json!(true) && away.own().unwrap().holds(pc.date.load(SeqCst)));
    look(&away);
    assert_eq!(pins().len(), 2, "once");
    away.close().unwrap();
}

/// The PC was off for a year: the old certificate is over, and no iPhone knows another one. So the old one stays for 30 days more.
#[test]
fn b86_a_certificate_that_ran_out_while_the_pc_was_off_stays_until_the_iphones_know_the_next_one() {
    let dir = folder("late-door");
    let pc = Pc::new();
    let (away, _) = start(&pc, &dir);
    away.open_always().unwrap();
    let old = away.own().unwrap();
    let later = Pc::new();
    later.date.store(old.until + 10 * DAY, SeqCst);
    let (again, way) = start(&later, &dir);
    // Its date counts after an hour.
    look(&again);
    later.pass(HOUR);
    until("the next one is made", || { look(&again); again.for_phone(true, true).unwrap()["door_next"].is_string() });
    let next = again.for_phone(true, true).unwrap()["door_next"].as_str().unwrap().to_string();
    later.pass(29 * DAY);
    look(&again);
    assert_eq!(*lock(&way.pins), [old.pin()]);
    later.pass(DAY);
    look(&again);
    until("the door has changed", || lock(&way.pins).len() == 2);
    assert_eq!(*lock(&way.pins), [old.pin(), next]);
    // When the door doesn't open again, Away is closed and says why.
    assert!(way.is_open());
    *lock(&way.says) = Some(NoWay::Failed);
    let end = again.own().unwrap().until;
    later.pass(end - DAY - later.date.load(SeqCst) - 60 * DAY);
    look(&again);
    later.pass(60 * DAY);
    look(&again);
    until("closed", || again.left() == 0);
    assert_eq!((again.window()["notice"].as_str(), &saved(&dir)["end"]), (Some(AwayError::Failed.message()), &Value::Null));
    let _ = (away.close(), again.close());
}

/// With this PC's own clock and the thread that watches it.
#[test]
fn b86_the_end_comes_without_anybody_asking() {
    let (away, way) = (Arc::new(Away::default()), Arc::new(Way::default()));
    away.use_way(way.clone());
    let t = Instant::now();
    away.start(Some(1), "by_hand").unwrap();
    assert!(way.is_open());
    until("it closes by itself", || !way.is_open());
    assert!((Duration::from_millis(900)..Duration::from_secs(3)).contains(&t.elapsed()), "{:?}", t.elapsed());
}

#[test]
fn b86_an_old_look_never_closes_a_new_opening() {
    let pc = Pc::new();
    let (away, way) = start(&pc, &folder("old"));
    away.open(12).unwrap();
    let first = away.inner().opening;
    pc.pass(12 * HOUR);
    // The time is over and nobody has looked. Opening it again closes it first.
    away.open(168).unwrap();
    assert_eq!((away.look(first), way.is_open(), way.closed.load(SeqCst)), (None, true, 1));
    assert_eq!(away.left(), 7 * DAY);
}

#[test]
fn b86_the_running_clock_counts_and_not_the_date() {
    let dir = folder("clock");
    let pc = Pc::new();
    let (away, way) = start(&pc, &dir);
    away.open(12).unwrap();
    for date in [NOW + 30 * DAY, NOW - 300 * DAY] {
        pc.date.store(date, SeqCst);
        look(&away);
        assert_eq!((away.left(), way.is_open()), (12 * HOUR, true));
        // The end in the file goes with the date, so a restart now finds the same rest.
        assert_eq!((&saved(&dir)["seen"], &saved(&dir)["end"]), (&json!(date), &json!(date + 12 * HOUR)));
    }
    // Once a minute, not at each look.
    let (_, before) = (pc.pass(59), saved(&dir));
    look(&away);
    assert_eq!(saved(&dir), before);
    pc.pass(1);
    look(&away);
    assert_eq!(saved(&dir)["seen"], json!(NOW - 300 * DAY + 60));
}

/// For the report's own test: opened for 12 hours, and after 8 hours the PC goes off. What the log hears when it starts `later`.
pub(crate) fn said_at_the_start(later: u64) -> (&'static str, &'static str) {
    let dir = folder("night");
    let pc = Pc::new();
    let (away, _) = start(&pc, &dir);
    away.open(12).unwrap();
    pc.pass(8 * HOUR);
    look(&away);
    let next = Pc::new();
    next.ms.store(0, SeqCst);
    next.date.store(NOW + 8 * HOUR + later, SeqCst);
    let copy = folder("morning");
    fs::copy(dir.join(FILE), copy.join(FILE)).unwrap();
    let (again, _) = start(&next, &copy);
    let said = STEPS.with_borrow(|s| *s.last().unwrap());
    let _ = (away.close(), again.close());
    said
}

#[test]
fn b86_after_a_restart_only_the_rest_of_the_time_is_left() {
    let dir = folder("restart");
    let pc = Pc::new();
    let (away, _) = start(&pc, &dir);
    let port = away.inner().saved.port;
    assert!(PORTS.contains(&port));
    away.open(12).unwrap();
    pc.pass(HOUR);
    look(&away);
    // The Companion ends without a word, and Windows starts again two hours later: its running clock begins at 0.
    let again = |off: i64| {
        let pc = Pc::new();
        pc.ms.store(0, SeqCst);
        pc.date.store((NOW + HOUR).checked_add_signed(off).unwrap(), SeqCst);
        let copy = folder("restart-copy");
        fs::copy(dir.join(FILE), copy.join(FILE)).unwrap();
        let (away, way) = start(&pc, &copy);
        let said = STEPS.with_borrow(|s| *s.last().unwrap());
        let out = (away.left(), way.open.load(SeqCst), away.window()["notice"].is_string(), saved(&copy)["end"].is_null(), said);
        let _ = away.close();
        out
    };
    let port = port as u64;
    assert_eq!(again(2 * HOUR as i64), (9 * HOUR, port, false, false, ("open", "restart")), "the rest, at the same port");
    assert_eq!(again(11 * HOUR as i64), (0, 0, false, true, ("closed", "over_while_off")), "its time was over, and the report hears it too");
    assert_eq!(again(400 * DAY as i64), (0, 0, false, true, ("closed", "over_while_off")));
    assert_eq!(again(-300), (11 * HOUR, port, false, false, ("open", "restart")), "a clock that was put right: never more than before");
    assert_eq!(again(-301), (0, 0, true, true, ("closed", "clock_back")), "the clock was set back: closed, and the card says why");
    // Closed before the restart: there is nothing new to say.
    away.close().unwrap();
    let before = STEPS.with_borrow(|s| s.len());
    start(&Pc::new(), &dir);
    assert_eq!(STEPS.with_borrow(|s| s.len()), before);
}

#[test]
fn b86_a_file_that_cant_be_read_or_believed_keeps_it_closed() {
    let whole = json!({ "version": 1, "port": 28431, "end": NOW + 600, "seen": NOW });
    let with = |k: &str, v: Value| { let mut o = whole.clone(); o[k] = v; o.to_string() };
    for (what, text) in [
        ("empty", String::new()), ("half", whole.to_string()[..30].to_string()), ("a list", "[]".into()), ("zeros", "\0".repeat(80)),
        ("no port", with("port", Value::Null)), ("a port of Windows", with("port", json!(443))), ("an end that is a text", with("end", json!("always"))),
        ("no date beside the end", with("seen", Value::Null)), ("longer than 7 days", with("end", json!(NOW + 8 * DAY))),
    ] {
        let dir = folder("bad");
        fs::write(dir.join(FILE), &text).unwrap();
        let (away, way) = start(&Pc::new(), &dir);
        assert_eq!((away.left(), way.is_open()), (0, false), "{what}");
        assert!(away.window()["notice"].as_str().unwrap().contains("couldn't be read"), "{what}");
        // It opens when somebody opens it, and then the card says nothing about it any more.
        away.open(12).unwrap();
        assert!(away.window()["notice"].is_null() && saved(&dir)["end"].is_u64(), "{what}");
        away.close().unwrap();
    }
}

#[test]
fn b86_what_a_later_version_saved_stays() {
    let dir = folder("later");
    fs::write(dir.join(FILE), json!({ "version": 1, "port": 28431, "end": null, "seen": 0, "door": { "certificate": "abc" }, "last_use": { "pairing": "p1", "at": NOW } }).to_string()).unwrap();
    let (away, _) = start(&Pc::new(), &dir);
    away.set_address("203.0.113.7").unwrap();
    let now = saved(&dir);
    assert_eq!((&now["door"]["certificate"], &now["address"], &now["last_use"]["pairing"]), (&json!("abc"), &json!("203.0.113.7"), &json!("p1")));
}

#[test]
fn b86_on_a_full_disk_nothing_opens_and_closed_stays_closed() {
    let dir = folder("full");
    let pc = Pc::new();
    let (away, way) = start(&pc, &dir);
    // Nothing can be written: the new file can't be made.
    let block = dir.join("away.json.tmp");
    fs::create_dir(&block).unwrap();
    assert_eq!(away.open(12), Err(AwayError::NotSaved));
    assert_eq!((away.left(), way.is_open()), (0, false));
    let port = away.inner().saved.port;
    assert_eq!((away.set_port(23_456), away.inner().saved.port), (Err(AwayError::NotSaved), port), "nothing was changed");
    fs::remove_dir(&block).unwrap();
    away.open(168).unwrap();
    fs::create_dir(&block).unwrap();
    away.close().unwrap();
    assert!(!way.is_open());
    assert!(!dir.join(FILE).exists(), "the file that says open is gone");
    // The next start: closed, with the port that the router's rule was made for.
    let (away, way) = start(&pc, &dir);
    assert_eq!((away.left(), way.is_open(), away.inner().saved.port), (0, false, port));
    fs::remove_dir(&block).unwrap();
    away.open(12).unwrap();
    assert!(dir.join(FILE).exists() && !dir.join(CLOSED_FILE).exists());
}

#[test]
fn b86_a_port_that_another_program_has_is_said_and_can_be_changed() {
    let dir = folder("port");
    let pc = Pc::new();
    let (away, way) = start(&pc, &dir);
    away.open(12).unwrap();
    assert_eq!(away.set_port(23_456), Err(AwayError::IsOpen));
    *lock(&way.says) = Some(NoWay::PortTaken);
    // While it was open the Companion ended. At the next start another program has the port.
    let (away, way) = {
        let (away, way) = (Arc::new(Away::with(Box::new(pc.clone()))), Arc::new(Way { says: Mutex::new(Some(NoWay::PortTaken)), ..Default::default() }));
        away.use_way(way.clone());
        away.use_dir(&dir);
        (away, way)
    };
    // It is tried again meanwhile (the tests of Build 87). By hand it is a new choice.
    assert_eq!((away.left(), away.window()["waits"].as_bool()), (0, Some(true)));
    assert_eq!(away.open(12), Err(AwayError::PortTaken));
    assert_eq!((away.window()["waits"].as_bool(), &saved(&dir)["end"]), (Some(false), &Value::Null));
    assert_eq!(away.window()["notice"], AwayError::PortTaken.message());
    for bad in [0, 80, 1023, 65_536, u64::MAX] { assert_eq!(away.set_port(bad), Err(AwayError::BadPort), "{bad}"); }
    away.set_port(23_456).unwrap();
    *lock(&way.says) = None;
    away.open(12).unwrap();
    assert_eq!(way.open.load(SeqCst), 23_456);
}

/// Build 87: after a restart another program has the port. Away is tried again and keeps what was chosen, also over one more restart.
/// Nothing is written at each try. Close now, another port and a new choice end the tries.
#[test]
fn b87_a_port_that_is_taken_after_a_restart_is_tried_again_until_somebody_closes_it() {
    let dir = folder("waits");
    let pc = Pc::new();
    let (away, _) = start(&pc, &dir);
    away.open_always().unwrap();
    let restart = |name: &str, from: &Path, says: Option<NoWay>| {
        let copy = folder(name);
        fs::copy(from.join(FILE), copy.join(FILE)).unwrap();
        let (away, way) = (Arc::new(Away::with(Box::new(pc.clone()))), Arc::new(Way { says: Mutex::new(says), ..Default::default() }));
        away.use_way(way.clone());
        STEPS.with_borrow_mut(|s| s.clear());
        away.use_dir(&copy);
        (away, way, copy)
    };
    let steps = || STEPS.with_borrow(|s| s.clone());
    let state = |a: &SharedAway| { let w = a.window(); (w["open"].as_bool().unwrap(), w["waits"].as_bool().unwrap(), w["always"].as_bool().unwrap()) };
    let free = |way: &Way| *lock(&way.says) = None;

    let (one, way, copy) = restart("waits-1", &dir, Some(NoWay::PortTaken));
    assert_eq!((state(&one), steps()), ((false, true, false), vec![("closed", "port_taken")]));
    assert!(one.window()["notice"].as_str().unwrap().contains("opens again by itself") && one.for_phone(true, true).unwrap()["open"] == json!(false));
    let file = fs::read(copy.join(FILE)).unwrap();
    let written = fs::metadata(copy.join(FILE)).unwrap().modified().unwrap();
    for _ in 0..20 { assert!(one.goes_on(None, false)); }
    assert_eq!((steps().len(), fs::read(copy.join(FILE)).unwrap(), fs::metadata(copy.join(FILE)).unwrap().modified().unwrap()), (1, file, written), "20 tries write nothing");
    // The PC starts once more in this time, and then the port is free.
    let (two, free_way, _) = restart("waits-2", &copy, None);
    assert_eq!((state(&two), free_way.is_open()), ((true, false, true), true));
    two.close().unwrap();
    free(&way);
    assert!(!one.goes_on(None, false));
    assert_eq!(state(&one), (true, false, true));
    one.close().unwrap();

    // Close now while it is tried: closed for good, also when the port is free and after one more restart.
    let (closed, way, copy) = restart("waits-3", &dir, Some(NoWay::PortTaken));
    closed.close().unwrap();
    free(&way);
    assert!(!closed.goes_on(None, false));
    assert_eq!((state(&closed), &saved(&copy)["end"], closed.window()["notice"].is_null()), ((false, false, false), &Value::Null, true));
    assert_eq!(steps(), [("closed", "port_taken"), ("closed", "by_hand")]);
    assert!(!restart("waits-4", &copy, None).1.is_open());

    // Another port: the router's rule has to be made first, so it stays closed.
    let (other, way, copy) = restart("waits-5", &dir, Some(NoWay::PortTaken));
    other.set_port(23_456).unwrap();
    free(&way);
    assert!(!other.goes_on(None, false));
    assert_eq!((state(&other), way.is_open(), &saved(&copy)["end"], &saved(&copy)["port"]), ((false, false, false), false, &Value::Null, &json!(23_456)));

    // Opened by hand for 12 hours: that counts, and not the "always" of before.
    let (hand, way, _) = restart("waits-6", &dir, Some(NoWay::PortTaken));
    free(&way);
    hand.open(12).unwrap();
    assert!(!hand.goes_on(None, false));
    assert_eq!((state(&hand), hand.left()), ((true, false, false), 12 * HOUR));
    hand.close().unwrap();
    away.close().unwrap();

    // With an end: it is over while it is tried. And after the last try the card says what it said before.
    away.open(12).unwrap();
    let end = Some(pc.ms.load(SeqCst) + 12 * HOUR * 1000);
    let (late, _, copy) = restart("waits-7", &dir, Some(NoWay::PortTaken));
    let (last, _, last_copy) = restart("waits-8", &dir, Some(NoWay::PortTaken));
    until("the last try", || !last.inner().waits());
    assert_eq!((last.window()["notice"].as_str(), &saved(&last_copy)["end"]), (Some(AwayError::PortTaken.message()), &Value::Null));
    pc.pass(12 * HOUR);
    late.goes_on(end, false);
    assert_eq!((state(&late), &saved(&copy)["end"]), ((false, false, false), &Value::Null));
    let _ = away.close();
}

/// Build 87: two years closed. The certificate and the next one are both too old. The fresh one takes the place of both.
#[test]
fn b87_a_fresh_certificate_ends_an_old_next_one_too() {
    let dir = folder("both-old");
    let pc = Pc::new();
    let (away, way) = start(&pc, &dir);
    away.open_always().unwrap();
    let end = away.own().unwrap().until;
    look(&away);
    pc.pass(end - 99 * DAY - pc.date.load(SeqCst));
    look(&away);
    let next = away.for_phone(true, true).unwrap()["door_next"].as_str().unwrap().to_string();
    away.close().unwrap();
    pc.pass(1000 * DAY);
    away.open_always().unwrap();
    let told = away.for_phone(true, true).unwrap();
    assert!(told.get("door_next").is_none() && told["door"].as_str() != Some(next.as_str()));
    assert!(saved(&dir).get("door_next_certificate").is_none());
    // And at the end of the fresh one the door takes one that is made then.
    let end = away.own().unwrap().until;
    for left in [99, 1] { pc.pass(end - left * DAY - pc.date.load(SeqCst)); look(&away); }
    until("the door has changed", || lock(&way.pins).len() == 3);
    assert!(away.own().unwrap().pin() != next && away.own().unwrap().holds(pc.date.load(SeqCst)));
    away.close().unwrap();
}

/// Build 87: the date of this PC is wrong for a while, as after a start with an empty battery. That makes no certificate and changes none.
/// When it was wrong for longer, the next one comes as late as one that is made with the right date.
#[test]
fn b87_a_date_that_jumps_changes_no_certificate() {
    let dir = folder("jump");
    let pc = Pc::new();
    let (away, way) = start(&pc, &dir);
    away.open_always().unwrap();
    let (first, end) = (away.own().unwrap().pin(), away.own().unwrap().until);
    let next = || away.for_phone(true, true).unwrap()["door_next"].as_str().map(str::to_string);
    look(&away);
    pc.pass(2 * HOUR);
    look(&away);
    // Five years ahead for 50 minutes, and right again.
    pc.date.fetch_add(5 * 365 * DAY, SeqCst);
    for _ in 0..5 { look(&away); pc.pass(HOUR / 6); }
    look(&away);
    assert_eq!(next(), None);
    pc.date.fetch_sub(5 * 365 * DAY, SeqCst);
    look(&away);
    // Ahead for two hours: a next one is made, for a day that is far away.
    pc.date.fetch_add(5 * 365 * DAY, SeqCst);
    look(&away);
    pc.pass(2 * HOUR);
    look(&away);
    assert!(next().is_some() && saved(&dir)["door_next_from"].as_u64().unwrap() > end + DAY);
    pc.date.fetch_sub(5 * 365 * DAY, SeqCst);
    look(&away);
    pc.pass(end - 99 * DAY - pc.date.load(SeqCst));
    look(&away);
    assert_eq!(saved(&dir)["door_next_from"].as_u64(), Some(end - DAY));
    assert_eq!(*lock(&way.pins), [first.clone()]);
    pc.pass(98 * DAY);
    look(&away);
    until("the door has changed in time", || lock(&way.pins).len() == 2);
    away.close().unwrap();
}

#[test]
fn b86_an_address_that_many_homes_share_is_said_at_once() {
    let (away, _) = start(&Pc::new(), &folder("address"));
    for shared in ["10.0.0.1", "10.255.1.2", "192.168.1.1", "172.16.0.1", "172.31.255.1", "100.64.0.1", "100.127.255.254", " 100.100.1.1 "] {
        assert_eq!(away.set_address(shared), Err(AwayError::Shared), "{shared}");
    }
    for bad in ["", "203.0.113", "203.0.113.7.8", "203.0.113.300", "127.0.0.1", "0.0.0.0", "169.254.1.1", "224.0.0.1", "255.255.255.255", "2001:db8::1", "my-pc", "http://203.0.113.7", "203.0.113.7:443", "a b.example.net", "-a.example.net"] {
        assert_eq!(away.set_address(bad), Err(AwayError::BadAddress), "{bad}");
    }
    assert_eq!(away.window()["address"], "");
    // Its neighbours are addresses of their own. A name that another service keeps up to date is good too.
    for (typed, kept) in [(" 203.0.113.7 ", "203.0.113.7"), ("172.15.0.1", "172.15.0.1"), ("172.32.0.1", "172.32.0.1"), ("100.63.0.1", "100.63.0.1"), ("100.128.0.1", "100.128.0.1"), ("9.9.9.9", "9.9.9.9"), ("My-PC.example.net.", "my-pc.example.net")] {
        away.set_address(typed).unwrap();
        assert_eq!(away.window()["address"], kept);
    }
}

#[test]
fn b86_the_update_password_is_kept_as_a_hash_that_only_this_account_can_read() {
    let dir = folder("password");
    let pc = Pc::new();
    let (away, _) = start(&pc, &dir);
    away.set_address("203.0.113.7").unwrap();
    assert_eq!(away.set_name("my-pc", "secret words"), Err(AwayError::BadName));
    assert_eq!(away.set_name("my-pc.example.net", ""), Err(AwayError::NoPassword));
    pc.broken_protector.store(true, SeqCst);
    assert_eq!(away.set_name("my-pc.example.net", "secret words"), Err(AwayError::NotProtected));
    assert_eq!(away.window()["name"], "", "nothing was changed");
    pc.broken_protector.store(false, SeqCst);
    away.set_name("My-PC.example.net", "secret words").unwrap();
    let hash = dynu::hash("secret words");
    let file = fs::read_to_string(dir.join(FILE)).unwrap();
    for (what, text) in [("the file", &file), ("the window", &away.window().to_string()), ("the iPhone", &away.for_phone(true, true).unwrap().to_string())] {
        assert!(!text.contains("secret") && !text.contains(&hash), "{what}: {text}");
    }
    assert!(!away.window().to_string().contains("name_key"));
    // A new name with the same password: it isn't typed again. The address alone: name and password are gone.
    away.set_name("other.example.net", "").unwrap();
    assert_eq!(Hidden(false).unprotect(&away.inner().saved.name_key).unwrap(), hash.as_bytes());
    away.set_address("203.0.113.8").unwrap();
    assert_eq!((&saved(&dir)["name"], &saved(&dir)["name_key"]), (&json!(""), &json!("")));
}

#[test]
fn b86_dynu_is_asked_only_while_away_is_open() {
    let pc = Pc::new();
    let (away, _) = start(&pc, &folder("dynu"));
    away.set_name("my-pc.example.net", "secret words").unwrap();
    thread::sleep(Duration::from_millis(50));
    assert_eq!((pc.asked(), away.window()["dynu"].as_str()), (0, Some("")), "closed: not asked, and nothing said about it");
    lock(&pc.answers).extend([Some("good 203.0.113.7"), None, Some("911"), Some("badauth"), Some("good")]);
    let word = || away.window()["dynu"].as_str().unwrap().to_string();
    let wake = || away.changed.notify_all();
    away.open(168).unwrap();
    until("asked at the opening", || pc.asked() == 1 && word() == "good");
    assert_eq!(lock(&pc.asked)[0], ("my-pc.example.net".to_string(), dynu::hash("secret words")));
    // 10 minutes later, not before.
    pc.pass(599);
    wake();
    thread::sleep(Duration::from_millis(50));
    assert_eq!(pc.asked(), 1);
    pc.pass(1);
    until("asked again", || { wake(); pc.asked() == 2 && word() == "no_answer" });
    assert!(away.left() > 0, "Away stays open without Dynu");
    // Another network: at once.
    *lock(&pc.home) = Some(Ipv4Addr::new(198, 51, 100, 4));
    look(&away);
    until("asked after a change of the network", || pc.asked() == 3 && word() == "later");
    // It said "come back later": now a change of the network doesn't matter.
    *lock(&pc.home) = Some(HOME);
    look(&away);
    thread::sleep(Duration::from_millis(50));
    assert_eq!(pc.asked(), 3);
    pc.pass(600);
    until("asked 10 minutes later", || { wake(); pc.asked() == 4 && word() == "bad_login" });
    // The same password again and again would only lock the name.
    pc.pass(3600);
    wake();
    thread::sleep(Duration::from_millis(50));
    assert_eq!(pc.asked(), 4);
    away.set_name("my-pc.example.net", "the right one").unwrap();
    until("asked at once with what was typed anew", || pc.asked() == 5 && word() == "good");
    away.close().unwrap();
    pc.pass(3600);
    wake();
    thread::sleep(Duration::from_millis(50));
    assert_eq!(pc.asked(), 5, "closed: never again");
}

/// "Come back later" means 10 minutes, also when Away is closed and opened again meanwhile. Another answer doesn't hold up an opening.
#[test]
fn b86_dynus_ten_minutes_count_over_closing_and_opening() {
    let pc = Pc::new();
    let (away, _) = start(&pc, &folder("again"));
    away.set_name("my-pc.example.net", "secret words").unwrap();
    lock(&pc.answers).extend([Some("911"), Some("good"), Some("good"), Some("911"), Some("good"), Some("badauth")]);
    let word = || away.window()["dynu"].as_str().unwrap().to_string();
    let quiet = |n: usize| { away.changed.notify_all(); thread::sleep(Duration::from_millis(50)); assert_eq!(pc.asked(), n); };
    let again = || { away.close().unwrap(); away.open(12).unwrap(); };
    away.open(12).unwrap();
    until("asked at the opening", || pc.asked() == 1 && word() == "later");
    pc.pass(5);
    again();
    quiet(1);
    assert_eq!(word(), "later", "and the card says why");
    pc.pass(594);
    quiet(1);
    pc.pass(1);
    until("10 minutes after the answer", || { away.changed.notify_all(); pc.asked() == 2 && word() == "good" });
    again();
    until("after a good answer at once", || pc.asked() == 3 && word() == "good");
    // Closed while the question is on its way: its answer counts for the next opening.
    away.close().unwrap();
    let slow = lock(&pc.asking);
    away.open(12).unwrap();
    until("on its way", || pc.asked() == 4);
    away.close().unwrap();
    drop(slow);
    until("the answer has come", || away.inner().dynu.word() == "later");
    away.open(12).unwrap();
    quiet(4);
    // Another name or password: at once.
    away.set_name("my-pc.example.net", "new words").unwrap();
    until("typed anew", || pc.asked() == 5 && word() == "good");
    // A final no stays one until something is typed.
    pc.pass(600);
    until("asked again", || { away.changed.notify_all(); pc.asked() == 6 && word() == "bad_login" });
    again();
    quiet(6);
    assert_eq!(word(), "bad_login");
    away.close().unwrap();
}

#[test]
fn b86_a_late_answer_counts_for_nothing() {
    let pc = Pc::new();
    let (away, _) = start(&pc, &folder("late"));
    away.set_name("old.example.net", "old").unwrap();
    lock(&pc.answers).push_back(Some("badauth"));
    let slow = lock(&pc.asking);
    away.open(12).unwrap();
    until("the first question is on its way", || pc.asked() == 1);
    // While it waits, Away can be closed at once, and opened again with another name.
    let t = Instant::now();
    away.close().unwrap();
    assert!(t.elapsed() < Duration::from_secs(1));
    away.set_name("new.example.net", "new").unwrap();
    away.open(12).unwrap();
    until("the second one too", || pc.asked() == 2);
    drop(slow);
    until("the answer to the second one", || away.window()["dynu"] != "asking");
    thread::sleep(Duration::from_millis(50));
    let last = away.window()["dynu"].as_str().unwrap().to_string();
    // One of the two questions got "badauth". It only counts when it was the second.
    let first_got_it = lock(&pc.answers).is_empty() && last == "good";
    assert!(first_got_it || last == "bad_login", "{last}");
}

#[test]
fn b86_dynus_answers_and_the_question() {
    for (answer, said) in [("good 203.0.113.7", Said::Good), ("nochg", Said::Good), ("nochg 203.0.113.7\r\n", Said::Good), ("badauth", Said::BadLogin),
        ("nohost", Said::NoSuchName), ("notfqdn", Said::NoSuchName), ("numhost", Said::NoSuchName), ("unknown", Said::NoSuchName), ("abuse", Said::Blocked),
        ("!donator", Said::Blocked), ("911", Said::Later), ("dnserr", Said::Later), ("servererror", Said::Later), ("", Said::Later), ("<html>good</html>", Said::Later)] {
        assert_eq!(dynu::read(answer), said, "{answer}");
    }
    let q = dynu::question("my-pc.example.net", &dynu::hash("x"));
    assert_eq!(q, "/nic/update?hostname=my-pc.example.net&myipv6=no&password=2d711642b726b04401627ca9fbac32f5c8530fb1903cc4db02258717921a4881");
    // In no network nobody is asked. With the first one, at once.
    let mut plan = dynu::Plan::new(None);
    assert_eq!(plan.due(0), None);
    assert!(plan.network(Some(HOME)) && plan.due(0) == Some(0) && !plan.network(Some(HOME)));
}

#[test]
fn b86_the_card_says_when_the_rule_goes_to_an_old_address() {
    let pc = Pc::new();
    let (away, _) = start(&pc, &folder("moved"));
    let says = || { let w = away.window(); (w["rule"].as_bool().unwrap(), w["home_changed"].as_bool().unwrap(), w["home"].as_str().unwrap_or("").to_string()) };
    assert_eq!(says(), (false, false, "192.0.2.20".into()), "no rule was made yet");
    away.rule_made().unwrap();
    assert_eq!(says(), (true, false, "192.0.2.20".into()));
    *lock(&pc.home) = Some(Ipv4Addr::new(192, 0, 2, 31));
    assert_eq!(says(), (true, true, "192.0.2.31".into()), "with the new one to copy into the rule");
    *lock(&pc.home) = None;
    assert_eq!(says(), (true, false, "".into()), "in no network there is nothing to say");
    *lock(&pc.home) = Some(Ipv4Addr::new(192, 0, 2, 31));
    away.rule_made().unwrap();
    assert_eq!(says(), (true, false, "192.0.2.31".into()));
}

#[test]
fn b86_what_the_iphone_hears_about_away() {
    let pc = Pc::new();
    let (away, _) = start(&pc, &folder("phone"));
    assert_eq!(away.for_phone(false, false), Some(json!({ "allowed": false })));
    away.set_port(28_431).unwrap();
    let door = away.own().unwrap().pin();
    assert_eq!(away.for_phone(true, false), Some(json!({ "allowed": true, "key": false, "open": false, "left": 0, "port": 28431, "door": door })));
    away.set_address("203.0.113.7").unwrap();
    away.open(12).unwrap();
    pc.pass(HOUR);
    assert_eq!(away.for_phone(true, true), Some(json!({ "allowed": true, "key": true, "open": true, "left": 11 * HOUR, "port": 28431, "address": "203.0.113.7", "door": door })));
    assert_eq!(away.for_phone(false, false), Some(json!({ "allowed": false })), "one that isn't allowed hears no address");
    away.set_name("my-pc.example.net", "x").unwrap();
    assert_eq!(away.for_phone(true, true).unwrap()["address"], "my-pc.example.net");
}

#[test]
fn b86_kept_out_today_and_the_last_use() {
    let dir = folder("count");
    let pc = Pc::new();
    let (away, _) = start(&pc, &dir);
    assert_eq!((&away.window()["kept_out"], &away.window()["last_use"]), (&json!(0), &Value::Null));
    away.open(168).unwrap();
    for _ in 0..12 { away.turned_away(); }
    away.used("pairing-1");
    pc.pass(60);
    look(&away);
    let (again, _) = start(&pc, &dir);
    assert_eq!((&again.window()["kept_out"], &again.window()["last_use"]), (&json!(12), &json!({ "pairing": "pairing-1", "at": NOW })), "after a restart too");
    pc.day.store(20270116, SeqCst);
    assert_eq!(again.window()["kept_out"], 0, "a new day");
    again.turned_away();
    assert_eq!(again.window()["kept_out"], 1);
}
