//! Build 86: Away. An iPhone that is allowed to gets into this PC from outside, for 12 hours, for 7 days, or always: until somebody closes
//! it, also after a restart.
//!
//! Here stands everything around the way in: its time and the closing by itself, the port, the address or the name, and what
//! the window and the iPhone are told. The way in is a part of its own (`WayIn`), so that a second one can come later without
//! building the rest again. Today there is one, the door (`away/door.rs`). Without a way in nothing listens for calls from
//! outside, `open` refuses, the window shows no card, and the iPhone hears nothing about Away. How an iPhone gets its key
//! for the door stands in `away/keys.rs`.
//!
//! All of it is kept in a file of its own, `away.json`, beside the settings. `config.json` doesn't change: an older Companion
//! that finds something there it can't read throws all of it away. Nothing here knows a line, a router or a provider.
use std::fs;
use std::io::{self, Write as _};
use std::net::Ipv4Addr;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::thread;
use std::time::Duration;

use serde_json::{json, Map, Value};

use crate::trust::Protector;

pub mod door;
pub mod dynu;
pub mod keys;
mod this_pc;

use dynu::Said;
use keys::Own;

pub type SharedAway = Arc<Away>;

const HOUR: u64 = 3600;
/// How long it may be open, in hours. The third choice is "always" (`open_always`).
pub const HOURS: [u64; 2] = [12, 7 * 24];
const DAY: u64 = 24 * HOUR;
/// What the file has as the end of "always": 31 December 9999. An older Companion takes it for longer than 7 days and stays closed.
const NO_END: u64 = 253_402_300_799;
/// While it is open, the present time is saved this often. After a restart the rest is worked out from it.
const SAVE_EVERY: u64 = 60;
/// The time, the charger and the network are looked at this often while it is open, and exactly at the end.
const LOOK_EVERY: Duration = Duration::from_secs(30);
/// The date may be this much before the last saved time. More: somebody set the clock back, and Away stays closed.
const CLOCK_MAY_BE_BACK: u64 = 5 * 60;
/// The port is chosen once from these.
const PORTS: std::ops::Range<u16> = 20_000..45_000;
/// After a restart a port that is still taken is tried again this often, once a second. "Always" is tried for 5 minutes, because nobody
/// may be there to open it again.
const PORT_AGAIN: usize = 8;
const PORT_AGAIN_ALWAYS: usize = 300;
/// While it is always open, the door takes its next certificate this long before the old one's end. If the PC was off for so long that the
/// next one was made late, the iPhones still have this much time at home to hear of it.
const DOOR_CHANGES_BEFORE: u64 = DAY;
const DOOR_NEXT_IS_KNOWN_AFTER: u64 = 30 * DAY;
/// Build 87: the date of this PC decides about the door's certificates only after it has gone along with the running clock for this long.
/// So a date that is wrong for a moment, as after a start with an empty battery, changes nothing.
const DATE_IS_STEADY_AFTER: u64 = HOUR;
const FILE: &str = "away.json";
/// The file gets this name when "closed" couldn't be written into it. Its end counts for nothing.
const CLOSED_FILE: &str = "away.closed.json";
/// What couldn't be read is put aside under this name.
const BAD_FILE: &str = "away.unreadable.json";
const FIELDS: [&str; 17] = ["version", "port", "end", "seen", "address", "name", "name_key", "home", "last_use", "kept_out",
    "door_certificate", "door_key", "door_until", "door_next_certificate", "door_next_key", "door_next_until", "door_next_from"];

/// A way in from outside. `own` is what it proves itself with. `close` comes back when nobody is in any more.
pub trait WayIn: Send + Sync {
    fn open(&self, port: u16, own: &Own) -> Result<(), NoWay>;
    fn close(&self);
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum NoWay {
    PortTaken,
    Failed,
}

/// What Away needs from this PC. The tests have one of their own, with a clock that they turn.
pub trait World: Send + Sync {
    /// A clock that only runs forward, also while the PC sleeps, in milliseconds. It counts while the Companion runs.
    fn running_ms(&self) -> u64;
    /// The date of this PC, in seconds since 1970. It counts only after a restart.
    fn date(&self) -> u64;
    /// The day where the PC stands, as 20261231.
    fn day(&self) -> u32;
    /// This PC's address in its network. None: it is in none.
    fn home(&self) -> Option<Ipv4Addr>;
    /// This PC has this address now, in one of its networks.
    fn has(&self, ip: Ipv4Addr) -> bool;
    fn router(&self) -> Option<Ipv4Addr>;
    /// The charger is in, or there is no battery.
    fn plugged(&self) -> bool;
    /// One call to Dynu. None: no answer.
    fn ask_dynu(&self, name: &str, password_hash: &str) -> Option<String>;
    fn protector(&self) -> &dyn Protector;
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AwayError {
    NotBuilt,
    BadTime,
    IsOpen,
    BadPort,
    PortTaken,
    Failed,
    NotSaved,
    ClosedNotSaved,
    Shared,
    BadAddress,
    BadName,
    NoPassword,
    NotProtected,
    /// The window answered a question that isn't asked any more.
    NoQuestion,
    /// The same number came with another key.
    OtherKey,
}

impl AwayError {
    pub fn message(self) -> &'static str {
        match self {
            AwayError::NotBuilt => "This Companion can’t open Away.",
            AwayError::BadTime => "Away opens for 12 hours, for 7 days, or always.",
            AwayError::IsOpen => "Away is open. Close it first.",
            AwayError::BadPort => "Choose a port from 1024 to 65535.",
            AwayError::PortTaken => "Another program on this PC uses this port, so Away stays closed. You can choose another one in the router help.",
            AwayError::Failed => "Windows didn't let Away open.",
            AwayError::NotSaved => "Windows couldn't save it, so nothing was changed.",
            AwayError::ClosedNotSaved => "Away is closed, but Windows couldn't save that. If it is open again after a restart, close it again.",
            AwayError::Shared => "Your provider shares one address between many homes. Calls from outside can't come in.",
            AwayError::BadAddress => "Type the address as the router shows it, such as 203.0.113.7.",
            AwayError::BadName => "Type the whole name, such as my-pc.example.net.",
            AwayError::NoPassword => "Type the update password too.",
            AwayError::NotProtected => "Windows couldn't keep the password safe, so nothing was changed.",
            AwayError::NoQuestion => "The iPhone doesn't ask any more. Tap Set up on it again.",
            AwayError::OtherKey => "This number belongs to another key.",
        }
    }
}

/// Why it closed, for the report.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Why {
    Time,
    ByHand,
    /// With its next certificate the door didn't open again.
    Door(NoWay),
}

/// What is left of its time after a restart.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Rest {
    Seconds(u64),
    Always,
}

/// Why it is closed although nobody closed it. Stands on the card until Away is opened again.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Notice {
    Unreadable,
    ClockBack,
    DidNotOpen(NoWay),
    /// Build 87: after a restart its port is still taken, and it is tried again. The file keeps its end meanwhile.
    Waits,
}

impl Notice {
    fn words(self) -> &'static str {
        match self {
            Notice::Unreadable => "What was saved about Away couldn't be read, so it stays closed. Look at the port and the address before you open it.",
            Notice::ClockBack => "The clock of this PC was set back, so Away stays closed. Open it again if you need it.",
            Notice::Waits => "Another program on this PC still uses its port. Away opens again by itself when the port is free.",
            Notice::DidNotOpen(NoWay::PortTaken) => AwayError::PortTaken.message(),
            Notice::DidNotOpen(NoWay::Failed) => AwayError::Failed.message(),
        }
    }

    fn word(self) -> &'static str {
        match self {
            Notice::Unreadable => "unreadable",
            Notice::ClockBack => "clock_back",
            Notice::DidNotOpen(NoWay::PortTaken) | Notice::Waits => "port_taken",
            Notice::DidNotOpen(NoWay::Failed) => "failed",
        }
    }
}

/// What `away.json` holds.
#[derive(Clone, Debug, Default, PartialEq)]
struct Saved {
    port: u16,
    /// Open until then. None: closed.
    end: Option<u64>,
    /// The date when `end` was saved.
    seen: u64,
    address: String,
    name: String,
    /// The hash of Dynu's update password, readable only for this Windows account.
    name_key: Vec<u8>,
    /// This PC's address in the home network that the router's rule was made for.
    home: String,
    /// Pairing and date of the last visit from outside.
    last_use: Option<(String, u64)>,
    /// The day, and how many calls the door turned away on it. Only the number.
    kept_out: (u32, u64),
    /// The door's own certificate, its key as only this Windows account can read it, and until when it holds.
    door: Option<(Vec<u8>, Vec<u8>, u64)>,
    /// The next one, and from when on the door uses it. Made while Away is always open, so that the iPhones hear of it in time.
    next_door: Option<((Vec<u8>, Vec<u8>, u64), u64)>,
    /// Fields that this version doesn't know are saved again as they are.
    other: Map<String, Value>,
}

impl Saved {
    fn read(text: &str) -> Option<Saved> {
        let v: Value = serde_json::from_str(text).ok()?;
        let o = v.as_object()?;
        let port = u16::try_from(v["port"].as_u64()?).ok().filter(|p| *p >= 1024)?;
        let words = |k: &str| v[k].as_str().unwrap_or("").to_string();
        let bytes = |k: &str| crate::crypto::base64_decode(&words(k)).filter(|b| !b.is_empty());
        let door = |k: &str| bytes(&format!("{k}_certificate")).zip(bytes(&format!("{k}_key"))).zip(v[format!("{k}_until")].as_u64()).map(|((c, key), until)| (c, key, until));
        let end = match &v["end"] {
            Value::Null => None,
            end => Some(end.as_u64()?),
        };
        Some(Saved {
            port,
            end,
            seen: v["seen"].as_u64().or(if end.is_none() { Some(0) } else { None })?,
            address: words("address"),
            name: words("name"),
            name_key: crate::crypto::base64_decode(&words("name_key")).unwrap_or_default(),
            home: words("home"),
            last_use: v["last_use"]["pairing"].as_str().zip(v["last_use"]["at"].as_u64()).map(|(p, at)| (p.to_string(), at)),
            kept_out: (v["kept_out"]["day"].as_u64().unwrap_or(0) as u32, v["kept_out"]["count"].as_u64().unwrap_or(0)),
            door: door("door"),
            next_door: door("door_next").zip(v["door_next_from"].as_u64()),
            other: o.iter().filter(|(k, _)| !FIELDS.contains(&k.as_str())).map(|(k, v)| (k.clone(), v.clone())).collect(),
        })
    }

    fn text(&self) -> String {
        let mut o = self.other.clone();
        let mut put = |k: &str, v: Value| { o.insert(k.into(), v); };
        put("version", json!(1));
        put("port", json!(self.port));
        put("end", json!(self.end));
        put("seen", json!(self.seen));
        put("address", json!(self.address));
        put("name", json!(self.name));
        put("name_key", json!(crate::crypto::base64_encode(&self.name_key)));
        put("home", json!(self.home));
        if let Some((pairing, at)) = &self.last_use { put("last_use", json!({ "pairing": pairing, "at": at })); }
        put("kept_out", json!({ "day": self.kept_out.0, "count": self.kept_out.1 }));
        if let Some((certificate, key, until)) = &self.door {
            put("door_certificate", json!(crate::crypto::base64_encode(certificate)));
            put("door_key", json!(crate::crypto::base64_encode(key)));
            put("door_until", json!(until));
        }
        if let Some(((certificate, key, until), from)) = &self.next_door {
            put("door_next_certificate", json!(crate::crypto::base64_encode(certificate)));
            put("door_next_key", json!(crate::crypto::base64_encode(key)));
            put("door_next_until", json!(until));
            put("door_next_from", json!(from));
        }
        Value::Object(o).to_string()
    }

    /// What is left after a restart. Never more than when it was saved. For "always" no clock counts.
    fn rest(&self, now: u64) -> Result<Rest, Notice> {
        let Some(end) = self.end else { return Ok(Rest::Seconds(0)) };
        if end == NO_END { return Ok(Rest::Always); }
        if now + CLOCK_MAY_BE_BACK < self.seen { return Err(Notice::ClockBack); }
        let then = end.saturating_sub(self.seen);
        if then > HOURS[1] * HOUR { return Err(Notice::Unreadable); }
        Ok(Rest::Seconds(end.saturating_sub(now).min(then)))
    }
}

struct Open {
    /// On the running clock. None: always.
    end_ms: Option<u64>,
}

impl Inner {
    fn always(&self) -> bool { self.open.as_ref().is_some_and(|o| o.end_ms.is_none()) }
    fn waits(&self) -> bool { self.notice == Some(Notice::Waits) }
}

struct Inner {
    path: Option<PathBuf>,
    saved: Saved,
    open: Option<Open>,
    /// Counts the openings, so that a thread of an earlier one touches nothing of this one.
    opening: u64,
    notice: Option<Notice>,
    dynu: dynu::Plan,
    /// The door's own certificate with its key in the clear, once it was needed. `next` is the one after it.
    own: Option<Own>,
    next: Option<Own>,
    /// How far the date is from the running clock, and since when it has been so.
    steady: Option<(i64, u64)>,
}

pub struct Away {
    world: Box<dyn World>,
    way: OnceLock<Arc<dyn WayIn>>,
    inner: Mutex<Inner>,
    /// Opening and closing go one after the other. Always taken before `inner`.
    turn: Mutex<()>,
    /// The iPhones that ask to be let in (`keys.rs`).
    asks: Mutex<keys::Asks>,
    /// The time, the name or the network may be new for the two threads.
    changed: Condvar,
}

impl Default for Away {
    /// Closed, without a file and without a way in.
    fn default() -> Self {
        Away::with(Box::new(this_pc::ThisPc))
    }
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|p| p.into_inner())
}

impl Away {
    pub fn with(world: Box<dyn World>) -> Away {
        let saved = Saved { port: new_port(), ..Default::default() };
        let inner = Inner { path: None, saved, open: None, opening: 0, notice: None, dynu: Default::default(), own: None, next: None, steady: None };
        Away { world, way: OnceLock::new(), inner: Mutex::new(inner), turn: Mutex::new(()), asks: Default::default(), changed: Condvar::new() }
    }

    fn inner(&self) -> MutexGuard<'_, Inner> { lock(&self.inner) }

    /// The way in of this version (`main.rs`). Without one Away can't be opened.
    pub fn use_way(&self, way: Arc<dyn WayIn>) { let _ = self.way.set(way); }

    pub fn built(&self) -> bool { self.way.get().is_some() }

    pub fn date(&self) -> u64 { self.world.date() }

    /// The door's own certificate. It stays the same, because every iPhone knows it. A new one comes only while Away is closed, when
    /// the old one isn't good any more (`Own::holds`) or its key can't be read. The iPhones hear of it at home. While Away is always open, the
    /// next one is made in time and the door takes it at the end of the old one (`look_at_the_door`).
    pub fn own(&self) -> Result<Own, AwayError> { self.own_while(self.left() > 0) }

    fn own_while(&self, is_open: bool) -> Result<Own, AwayError> {
        let date = self.world.date();
        let mut i = self.inner();
        self.read_doors(&mut i);
        if let Some(own) = i.own.as_ref().filter(|o| is_open || o.holds(date)) { return Ok(own.clone()); }
        // The iPhones know the next one already.
        if i.next.as_ref().is_some_and(|o| o.holds(date)) { return self.take_next(&mut i); }
        let (own, door) = self.new_door(date)?;
        // A next one that is too old itself goes too. Else the door would take it after this one.
        let before = (i.saved.door.replace(door), i.saved.next_door.take());
        if self.save(&mut i).is_err() { (i.saved.door, i.saved.next_door) = before; return Err(AwayError::NotSaved); }
        (i.own, i.next) = (Some(own.clone()), None);
        Ok(own)
    }

    fn read_doors(&self, i: &mut Inner) {
        let read = |door: &(Vec<u8>, Vec<u8>, u64)| Some(Own { certificate: door.0.clone(), key: self.world.protector().unprotect(&door.1)?, until: door.2 });
        if i.own.is_none() { i.own = i.saved.door.as_ref().and_then(read); }
        if i.next.is_none() { i.next = i.saved.next_door.as_ref().and_then(|(door, _)| read(door)); }
    }

    fn new_door(&self, date: u64) -> Result<(Own, (Vec<u8>, Vec<u8>, u64)), AwayError> {
        let own = Own::new(date).ok_or(AwayError::Failed)?;
        let key = self.world.protector().protect(&own.key).ok_or(AwayError::Failed)?;
        let door = (own.certificate.clone(), key, own.until);
        Ok((own, door))
    }

    /// The next one takes the place of the old one, in the file first.
    fn take_next(&self, i: &mut Inner) -> Result<Own, AwayError> {
        let (Some(next), Some((door, from))) = (i.next.clone(), i.saved.next_door.take()) else { return Err(AwayError::Failed) };
        let before = i.saved.door.replace(door);
        if self.save(i).is_err() {
            i.saved.next_door = std::mem::replace(&mut i.saved.door, before).map(|door| (door, from));
            return Err(AwayError::NotSaved);
        }
        (i.own, i.next) = (Some(next.clone()), None);
        Ok(next)
    }

    /// While Away is always open, nobody closes it and opens it again. So 100 days before the end of its certificate the next one is made, and
    /// the iPhones hear of it each time they are at home (`for_phone`). True: its time has come, and the door has to change.
    fn look_at_the_door(&self) -> bool {
        let (date, running) = (self.world.date(), self.world.running_ms() / 1000);
        let mut i = self.inner();
        let apart = date as i64 - running as i64;
        let since = match i.steady { Some((then, since)) if then.abs_diff(apart) < DAY => since, _ => running };
        // A clock that is set right by a few seconds again and again is still the same one.
        i.steady = Some((apart, since));
        if running - since < DATE_IS_STEADY_AFTER { return false; }
        self.read_doors(&mut i);
        let Some(until) = i.own.as_ref().filter(|o| !o.holds(date)).map(|o| o.until) else { return false };
        let from = until.saturating_sub(DOOR_CHANGES_BEFORE).max(date + DOOR_NEXT_IS_KNOWN_AFTER);
        if let Some(planned) = i.saved.next_door.as_ref().filter(|_| i.next.is_some()).map(|(_, planned)| *planned) {
            // Planned while the date was far ahead: it comes as late as one that is made today.
            if planned > from {
                if let Some(next) = i.saved.next_door.as_mut() { next.1 = from; }
                let _ = self.save(&mut i);
            }
            return planned <= date;
        }
        let Ok((next, door)) = self.new_door(date) else { return false };
        i.saved.next_door = Some((door, from));
        // Not saved: the next look makes another one, and no iPhone has heard of this one.
        if self.save(&mut i).is_err() { i.saved.next_door = None; return false; }
        i.next = Some(next);
        false
    }

    /// The way in closes for a moment and opens again with the next certificate. Whoever is in comes again with it.
    fn change_the_door(&self, opening: u64) {
        let _turn = lock(&self.turn);
        let Some(way) = self.way.get().cloned() else { return };
        {
            let mut i = self.inner();
            if i.opening != opening || i.open.is_none() || self.take_next(&mut i).is_err() { return; }
        }
        let Ok(own) = self.own_while(true) else { return };
        let port = self.inner().saved.port;
        way.close();
        let mut done = way.open(port, &own);
        for _ in 0..PORT_AGAIN {
            if done != Err(NoWay::PortTaken) { break; }
            thread::sleep(Duration::from_secs(1));
            done = way.open(port, &own);
        }
        if let Err(no) = done { self.end_now(Why::Door(no)); }
    }

    /// Keeps it in `dir` from now on. If it was open when the Companion ended, it goes on for the rest of its time.
    pub fn use_dir(self: &Arc<Self>, dir: &Path) {
        let (rest, was_open) = {
            let mut i = self.inner();
            let (saved, notice) = load(dir);
            if let Some(saved) = saved { i.saved = saved; }
            i.path = Some(dir.join(FILE));
            let rest = match (notice, i.saved.rest(self.world.date())) {
                (Some(n), _) | (None, Err(n)) => { i.notice = Some(n); Rest::Seconds(0) }
                (None, Ok(rest)) => rest,
            };
            let was_open = i.saved.end.take().is_some();
            // The port of the first start stays, because the router's rule is made for it. Without a way in no file is made.
            let missing = self.built() && !dir.join(FILE).exists();
            if missing || was_open && (rest == Rest::Seconds(0) || !self.built()) { let _ = self.save(&mut i); }
            (rest, was_open)
        };
        if rest == Rest::Seconds(0) || !self.built() {
            // The report goes by the last word. So the end is written down too when it came while the PC was off. The log writes the time of
            // now beside it, so this has a word of its own: now isn't when it was closed.
            match self.inner().notice {
                Some(n) => step("closed", n.word(), 0),
                None if was_open => step("closed", if rest == Rest::Seconds(0) { "over_while_off" } else { "by_hand" }, 0),
                None => {}
            }
            return;
        }
        let (until, again) = match rest {
            Rest::Seconds(s) => (Some(self.world.running_ms() + s * 1000), PORT_AGAIN),
            Rest::Always => (None, PORT_AGAIN_ALWAYS),
        };
        if !self.goes_on(until, true) { return; }
        // After an update the older Companion may still have the port for a moment.
        let me = self.clone();
        thread::spawn(move || {
            for _ in 0..again {
                thread::sleep(Duration::from_secs(1));
                if !me.goes_on(until, false) { return; }
            }
            let _turn = lock(&me.turn);
            me.ends_waiting(Some(Notice::DidNotOpen(NoWay::PortTaken)));
        });
    }

    /// One try after a restart. True: the port is still taken, and it is tried again. Somebody who closes it, opens it by hand or takes
    /// another port meanwhile ends that.
    fn goes_on(self: &Arc<Self>, until: Option<u64>, first: bool) -> bool {
        let _turn = lock(&self.turn);
        if !first && !self.inner().waits() { return false; }
        let left = until.map(|t| t.saturating_sub(self.world.running_ms()).div_ceil(1000));
        if left == Some(0) && self.ends_waiting(None).is_some() { step("closed", "time", 0); return false; }
        match self.start_now(left, "restart") {
            Ok(()) => false,
            Err(AwayError::PortTaken) => true,
            Err(_) => {
                let mut i = self.inner();
                i.notice = Some(Notice::DidNotOpen(NoWay::Failed));
                let _ = self.save_closed(&mut i);
                false
            }
        }
    }

    /// Needs `turn`. It isn't tried any more, and the file says closed. None: it wasn't tried. Else whether that could be saved.
    fn ends_waiting(&self, notice: Option<Notice>) -> Option<bool> {
        let mut i = self.inner();
        if !i.waits() { return None; }
        i.notice = notice;
        Some(self.save_closed(&mut i).is_ok())
    }

    // Opening and closing

    pub fn open(self: &Arc<Self>, hours: u64) -> Result<(), AwayError> {
        if !HOURS.contains(&hours) { return Err(AwayError::BadTime); }
        self.start(Some(hours * HOUR), "by_hand")
    }

    /// Until somebody closes it, also after a restart of this PC or of the Companion.
    pub fn open_always(self: &Arc<Self>) -> Result<(), AwayError> { self.start(None, "by_hand") }

    /// `seconds`: None is always.
    fn start(self: &Arc<Self>, seconds: Option<u64>, why: &'static str) -> Result<(), AwayError> {
        let _turn = lock(&self.turn);
        // By hand it is a new choice.
        self.ends_waiting(Some(Notice::DidNotOpen(NoWay::PortTaken)));
        self.start_now(seconds, why)
    }

    /// Needs `turn`.
    fn start_now(self: &Arc<Self>, seconds: Option<u64>, why: &'static str) -> Result<(), AwayError> {
        let way = self.way.get().cloned().ok_or(AwayError::NotBuilt)?;
        if self.left() > 0 { return Err(AwayError::IsOpen); }
        // Its time is over, and the thread that closes it hasn't looked yet.
        self.end_now(Why::Time);
        // After a restart it goes on, and an iPhone that is outside knows only the door of before.
        let own = self.own_while(why == "restart")?;
        let (port, waits) = {
            let mut i = self.inner();
            let (now, waits) = (self.world.date(), i.waits());
            // While it is tried again the file has its end already.
            if !waits {
                (i.saved.end, i.saved.seen) = (Some(seconds.map_or(NO_END, |s| now + s)), now);
                if self.save(&mut i).is_err() { i.saved.end = None; return Err(AwayError::NotSaved); }
            }
            (i.saved.port, waits)
        };
        if let Err(e) = way.open(port, &own) {
            if why == "restart" && e == NoWay::PortTaken {
                self.inner().notice = Some(Notice::Waits);
                if !waits { step("closed", Notice::Waits.word(), 0); }
                return Err(AwayError::PortTaken);
            }
            let _ = self.save_closed(&mut self.inner());
            step("closed", Notice::DidNotOpen(e).word(), 0);
            return Err(if e == NoWay::PortTaken { AwayError::PortTaken } else { AwayError::Failed });
        }
        let opening = {
            let mut i = self.inner();
            i.open = Some(Open { end_ms: seconds.map(|s| self.world.running_ms() + s * 1000) });
            i.opening += 1;
            i.notice = None;
            i.dynu = i.dynu.opened(self.world.home());
            i.opening
        };
        step("open", why, seconds.unwrap_or(0));
        let (time, name) = (self.clone(), self.clone());
        thread::spawn(move || time.keep_time(opening));
        thread::spawn(move || name.keep_name(opening));
        Ok(())
    }

    /// "Close now".
    pub fn close(&self) -> Result<(), AwayError> {
        let _turn = lock(&self.turn);
        let waited = self.ends_waiting(None);
        if waited.is_some() { step("closed", "by_hand", 0); }
        waited.or_else(|| self.end_now(Why::ByHand)).map_or(Ok(()), |saved| if saved { Ok(()) } else { Err(AwayError::ClosedNotSaved) })
    }

    /// Needs `turn`. First nobody counts as let in any more, then the way in is closed, then it is saved. None: it was
    /// closed. Else whether "closed" could be saved.
    fn end_now(&self, why: Why) -> Option<bool> {
        self.inner().open.take()?;
        if let Some(way) = self.way.get() { way.close(); }
        self.changed.notify_all();
        let saved = self.save_closed(&mut self.inner()).is_ok();
        step("closed", match why {
            Why::Time => "time",
            Why::ByHand => "by_hand",
            Why::Door(no) => { self.inner().notice = Some(Notice::DidNotOpen(no)); Notice::DidNotOpen(no).word() }
        }, 0);
        Some(saved)
    }

    /// The seconds that are left. 0: closed, also when its time is over and nobody has looked yet. Always open, it is the longest time that
    /// an older app knows: 7 days, each time it is asked.
    pub fn left(&self) -> u64 { self.left_ms(&self.inner()).div_ceil(1000) }

    fn left_ms(&self, i: &Inner) -> u64 {
        i.open.as_ref().map_or(0, |o| o.end_ms.map_or(HOURS[1] * HOUR * 1000, |end| end.saturating_sub(self.world.running_ms())))
    }

    /// The thread of one opening: the end, the present time in the file, and a PC that doesn't fall asleep.
    fn keep_time(&self, opening: u64) {
        let mut awake = crate::awake::Kept::default();
        while let Some(wait) = self.look(opening) {
            awake.keep(self.world.plugged());
            let i = self.inner();
            if i.opening == opening && i.open.is_some() { drop(self.changed.wait_timeout(i, wait)); }
        }
    }

    /// One look at the time. How long until the next one, or None when this opening is over.
    fn look(&self, opening: u64) -> Option<Duration> {
        let home = self.world.home();
        let mut i = self.inner();
        if i.opening != opening || i.open.is_none() { return None; }
        let left = self.left_ms(&i);
        if left == 0 {
            drop(i);
            let _turn = lock(&self.turn);
            if self.inner().opening == opening { self.end_now(Why::Time); }
            return None;
        }
        // The end as a date follows the running clock, whatever happened to the date meanwhile.
        let (now, always) = (self.world.date(), i.always());
        if now.abs_diff(i.saved.seen) >= SAVE_EVERY {
            (i.saved.end, i.saved.seen) = (Some(if always { NO_END } else { now + left.div_ceil(1000) }), now);
            let _ = self.save(&mut i);
        }
        if i.dynu.network(home) { self.changed.notify_all(); }
        drop(i);
        if always && self.look_at_the_door() { self.change_the_door(opening); }
        Some(LOOK_EVERY.min(Duration::from_millis(left)))
    }

    // The file

    fn save(&self, i: &mut Inner) -> io::Result<()> {
        let Some(path) = &i.path else { return Ok(()) };
        write_new(path, &i.saved.text())?;
        // Now this file has everything again.
        let _ = fs::remove_file(path.with_file_name(CLOSED_FILE));
        Ok(())
    }

    /// Closed has to hold after a restart too. On a full disk nothing can be written, but a file can still be renamed.
    fn save_closed(&self, i: &mut Inner) -> io::Result<()> {
        i.saved.end = None;
        self.save(i).or_else(|e| match &i.path {
            Some(path) => fs::rename(path, path.with_file_name(CLOSED_FILE)),
            None => Err(e),
        })
    }

    /// Changes something and saves it. When that fails, nothing has changed.
    fn change(&self, what: impl FnOnce(&mut Saved)) -> Result<(), AwayError> {
        if !self.built() { return Err(AwayError::NotBuilt); }
        let mut i = self.inner();
        let before = i.saved.clone();
        what(&mut i.saved);
        self.save(&mut i).map_err(|_| { i.saved = before; AwayError::NotSaved })
    }

    // Port, address and name

    /// Another port, only while it is closed. The router's rule has to be changed too.
    pub fn set_port(&self, port: u64) -> Result<(), AwayError> {
        let port = u16::try_from(port).ok().filter(|p| *p >= 1024).ok_or(AwayError::BadPort)?;
        let _turn = lock(&self.turn);
        if self.left() > 0 { return Err(AwayError::IsOpen); }
        // The router's rule isn't made for the new port yet. Somebody opens it when it is.
        if self.ends_waiting(None).is_some() { step("closed", "by_hand", 0); }
        self.change(|s| s.port = port)
    }

    /// The address as the router shows it, or a name that somebody else keeps up to date. From now on no name at Dynu.
    pub fn set_address(&self, typed: &str) -> Result<(), AwayError> {
        let address = clean_address(typed)?;
        self.change(|s| { s.address = address; s.name.clear(); s.name_key.clear(); })?;
        self.ask_again();
        Ok(())
    }

    /// The name at Dynu. Without a password the saved one stays.
    pub fn set_name(&self, name: &str, password: &str) -> Result<(), AwayError> {
        let name = clean_name(name).ok_or(AwayError::BadName)?;
        let key = if password.is_empty() {
            Some(self.inner().saved.name_key.clone()).filter(|k| !k.is_empty()).ok_or(AwayError::NoPassword)?
        } else {
            self.world.protector().protect(dynu::hash(password).as_bytes()).ok_or(AwayError::NotProtected)?
        };
        self.change(|s| { s.name = name; s.name_key = key; })?;
        self.ask_again();
        Ok(())
    }

    /// The help for the router ends with "Done": the rule goes to this PC's address of now.
    pub fn rule_made(&self) -> Result<(), AwayError> {
        let home = self.world.home().map(|ip| ip.to_string()).unwrap_or_default();
        self.change(|s| s.home = home)
    }

    pub fn router(&self) -> Option<Ipv4Addr> { self.world.router() }

    fn ask_again(&self) {
        let home = self.world.home();
        self.inner().dynu = dynu::Plan::new(home);
        self.changed.notify_all();
    }

    /// The other thread of one opening: Dynu hears where this PC is, at the opening, after a change of the network and
    /// every 10 minutes. It has a thread of its own, so that an answer that takes long holds up nothing.
    fn keep_name(&self, opening: u64) {
        loop {
            let i = self.inner();
            if i.opening != opening || i.open.is_none() { return; }
            let now = self.world.running_ms();
            let due = if i.saved.name.is_empty() { None } else { i.dynu.due(now) };
            match due {
                Some(0) => {
                    let (name, key, plan) = (i.saved.name.clone(), i.saved.name_key.clone(), i.dynu.number());
                    drop(i);
                    let said = match self.world.protector().unprotect(&key).and_then(|k| String::from_utf8(k).ok()) {
                        Some(hash) => self.world.ask_dynu(&name, &hash).map_or(Said::NoAnswer, |a| dynu::read(&a)),
                        None => Said::BadLogin,
                    };
                    let mut i = self.inner();
                    // The name was changed or Away was opened anew meanwhile: this answer is about something else. Closed meanwhile it
                    // counts all the same: after "come back later" the next opening waits too.
                    if i.dynu.said(plan, said, self.world.running_ms()) {
                        crate::nxlog::event("away_name", "", json!({ "outcome": said.word() }));
                    }
                }
                Some(wait) => drop(self.changed.wait_timeout(i, Duration::from_millis(wait.min(LOOK_EVERY.as_millis() as u64)))),
                None => drop(self.changed.wait_timeout(i, LOOK_EVERY)),
            }
        }
    }

    // What the door tells

    /// A phone came in from outside.
    pub fn used(&self, pairing: &str) {
        let at = self.world.date();
        self.inner().saved.last_use = Some((pairing.into(), at));
    }

    /// Somebody called and was turned away.
    pub fn turned_away(&self) {
        let day = self.world.day();
        let mut i = self.inner();
        if i.saved.kept_out.0 != day { i.saved.kept_out = (day, 0); }
        i.saved.kept_out.1 += 1;
    }

    // What others are told

    /// For the window on this PC.
    pub fn window(&self) -> Value {
        if !self.built() { return json!({ "built": false }); }
        let (home_now, day) = (self.world.home(), self.world.day());
        let left = self.left();
        let i = self.inner();
        let s = &i.saved;
        let moved = s.home.parse::<Ipv4Addr>().is_ok_and(|ip| home_now.is_some() && !self.world.has(ip));
        json!({
            "built": true, "open": left > 0, "left": left, "always": i.always(), "port": s.port, "address": s.address, "name": s.name,
            "dynu": if s.name.is_empty() || left == 0 { "" } else { i.dynu.word() },
            "home": home_now.map(|ip| ip.to_string()), "home_changed": moved, "rule": !s.home.is_empty(),
            "router": self.world.router().map(|ip| ip.to_string()),
            "last_use": s.last_use.as_ref().map(|(p, at)| json!({ "pairing": p, "at": at })),
            "kept_out": if s.kept_out.0 == day { s.kept_out.1 } else { 0 },
            "notice": i.notice.map(Notice::words), "waits": i.waits(),
        })
    }

    /// For one iPhone, in what this PC tells about itself. Seconds and not a time, so two clocks that differ do no harm. One
    /// that isn't allowed hears only that. `key`: this PC has a key of this iPhone. `door`: the door's own certificate, which the
    /// iPhone compares; `door_next`: the one that it takes later. Always open, `left` stands there too, for an older app. None: this version has
    /// no Away.
    pub fn for_phone(&self, allowed: bool, key: bool) -> Option<Value> {
        if !self.built() { return None; }
        if !allowed { return Some(json!({ "allowed": false })); }
        let (left, pin) = (self.left(), self.own().map(|o| o.pin()).ok());
        let i = self.inner();
        let address = if i.saved.name.is_empty() { &i.saved.address } else { &i.saved.name };
        let mut out = json!({ "allowed": true, "key": key, "open": left > 0, "left": left, "port": i.saved.port });
        if i.always() { out["always"] = json!(true); }
        if let Some(pin) = pin { out["door"] = json!(pin); }
        if let Some(next) = &i.next { out["door_next"] = json!(next.pin()); }
        if !address.is_empty() { out["address"] = json!(address); }
        Some(out)
    }
}

/// Open with nothing left: always.
fn step(state: &'static str, reason: &'static str, left: u64) {
    #[cfg(test)]
    tests::STEPS.with_borrow_mut(|s| s.push((state, reason)));
    crate::nxlog::event("away", "", json!({ "state": state, "reason": reason, "left": left, "always": state == "open" && left == 0 }));
}

/// A new file that takes the place of the old one, so there is never half a file.
fn write_new(path: &Path, text: &str) -> io::Result<()> {
    if let Some(dir) = path.parent() { fs::create_dir_all(dir)?; }
    let tmp = path.with_extension("json.tmp");
    let written = fs::File::create(&tmp).and_then(|mut f| { f.write_all(text.as_bytes())?; f.sync_all() })
        .and_then(|()| fs::rename(&tmp, path));
    if written.is_err() { let _ = fs::remove_file(&tmp); }
    written
}

/// None and no notice: there is no file yet.
fn load(dir: &Path) -> (Option<Saved>, Option<Notice>) {
    match fs::read_to_string(dir.join(FILE)) {
        Ok(text) => match Saved::read(&text) {
            Some(saved) => (Some(saved), None),
            None => {
                let _ = fs::rename(dir.join(FILE), dir.join(BAD_FILE));
                (None, Some(Notice::Unreadable))
            }
        },
        Err(e) if e.kind() == io::ErrorKind::NotFound => {
            let closed = fs::read_to_string(dir.join(CLOSED_FILE)).ok().and_then(|t| Saved::read(&t));
            (closed.map(|s| Saved { end: None, ..s }), None)
        }
        Err(_) => (None, Some(Notice::Unreadable)),
    }
}

fn new_port() -> u16 {
    let mut raw = [0u8; 4];
    let _ = crate::crypto::fill_random(&mut raw);
    PORTS.start + (u32::from_le_bytes(raw) % (PORTS.end - PORTS.start) as u32) as u16
}

/// The provider gives this address to its own router, not to one home. A call from outside never reaches it.
fn shared(ip: Ipv4Addr) -> bool {
    let [a, b, ..] = ip.octets();
    ip.is_private() || (a == 100 && (64..128).contains(&b))
}

/// The address of a line in the internet, or a whole name that leads to it.
fn clean_address(typed: &str) -> Result<String, AwayError> {
    let t = typed.trim();
    match t.parse::<Ipv4Addr>() {
        Ok(ip) if shared(ip) => Err(AwayError::Shared),
        Ok(ip) => {
            let a = ip.octets()[0];
            if a == 0 || a >= 224 || ip.is_loopback() || ip.is_link_local() { Err(AwayError::BadAddress) } else { Ok(ip.to_string()) }
        }
        Err(_) => clean_name(t).ok_or(AwayError::BadAddress),
    }
}

/// A name with at least one dot, and a last part that isn't a number.
fn clean_name(typed: &str) -> Option<String> {
    let t = typed.trim().trim_end_matches('.').to_ascii_lowercase();
    let parts: Vec<&str> = t.split('.').collect();
    let good = |p: &&str| (1..=63).contains(&p.len()) && !p.starts_with('-') && !p.ends_with('-')
        && p.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-');
    (t.len() <= 253 && parts.len() > 1 && parts.iter().all(good) && parts.last()?.bytes().any(|b| b.is_ascii_alphabetic())).then_some(t)
}

#[cfg(test)]
pub(crate) mod tests;
