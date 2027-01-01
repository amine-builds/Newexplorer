//! Build 76 (NX076-09): the iPhones this PC trusts, approved on both sides.
//!
//! An iPhone asks to pair with `POST /_nx/v1/phone-key`, giving a new pairing id and a new key. The
//! PC keeps the request as **pending**: the key is never used until someone presses Approve in the
//! Companion window, after checking that the six-digit code there is the one the iPhone shows. The
//! code is worked out on both sides from the pairing id, the key and this PC's certificate.
//!
//! Either side can revoke. The PC stops using the key at once and keeps the revocation across a
//! restart; the iPhone learns of it the next time it asks (`/_nx/v1/pairing`, with its key as proof).
//! A revoked or declined pairing and its key are kept as hashes ("tombstones"), so neither can pair
//! again: pairing again always needs a new request and a new approval.
//!
//! The public list (names, states) and the keys are saved apart. Keys are protected with Windows'
//! per-user data protection (DPAPI). When the keys can't be protected or read back, nothing is
//! trusted (fail closed): an approval that can't be saved is undone.

use std::path::{Path, PathBuf};

use serde_json::{json, Map, Value};

use crate::crypto::{constant_time_eq, to_hex, Sha256};
use crate::rules::Rules;

/// Most devices kept, in every state together.
pub const MAX_DEVICES: usize = 16;
/// Most pairing requests waiting for an answer; the oldest is dropped for a newer one.
pub const MAX_PENDING: usize = 4;
/// Most tombstones kept (two per revoked pairing: its id and its key).
const MAX_TOMBSTONES: usize = 256;
/// The file beside the settings.
pub const FILE_NAME: &str = "trusted-devices.json";
/// The Build 58-75 file, with keys in plain text. Read once, turned into "awaiting confirmation"
/// entries without keys, then deleted.
pub const LEGACY_FILE_NAME: &str = "trusted-phones.json";

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PairState {
    /// Asked by the iPhone; waits for Approve or Decline on this PC.
    Pending,
    /// Approved on both sides: the key replaces the PIN.
    Approved,
    /// Trusted by an earlier version (Build 58-75), which didn't ask this PC. Never used; the iPhone
    /// must pair again.
    Legacy,
    /// Revoked here or on the iPhone.
    Revoked,
}

impl PairState {
    pub fn word(self) -> &'static str {
        match self {
            PairState::Pending => "pending",
            PairState::Approved => "approved",
            PairState::Legacy => "legacy",
            PairState::Revoked => "revoked",
        }
    }

    fn parse(word: &str) -> Option<PairState> {
        match word {
            "pending" => Some(PairState::Pending),
            "approved" => Some(PairState::Approved),
            "legacy" => Some(PairState::Legacy),
            "revoked" => Some(PairState::Revoked),
            _ => None,
        }
    }
}

/// Build 84: what an iPhone may do only after a yes of its own on this PC. Files and the PC's details belong to the
/// pairing itself and have no word. Every iPhone begins with none of these.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Word {
    Clipboard,
    Away,
}

impl Word {
    pub const ALL: [Word; 2] = [Word::Clipboard, Word::Away];

    pub fn word(self) -> &'static str {
        match self {
            Word::Clipboard => "clipboard",
            Word::Away => "away",
        }
    }

    pub fn parse(s: &str) -> Option<Word> {
        Word::ALL.into_iter().find(|w| w.word() == s)
    }
}

/// Build 86: the certificates with which an iPhone gets in from outside, as their SHA-256 in small hex digits. While it changes its
/// key there are two, so that a lost answer never shuts it out. A Companion of Build 84 or 85 keeps the field and does nothing with it.
#[derive(Clone, Debug, Default, PartialEq)]
struct AwayKeys {
    now: Option<String>,
    /// Allowed on this PC, and the iPhone hasn't said yet that it has saved it.
    next: Option<NextKey>,
    /// The number of the last change that is finished, so that a "done" that comes twice does no harm.
    last: String,
}

#[derive(Clone, Debug, PartialEq)]
struct NextKey {
    number: String,
    certificate: Vec<u8>,
    /// When it was allowed. After `OLD_KEY_STAYS` the older one doesn't count any more.
    at: u64,
}

const OLD_KEY_STAYS: u64 = 10 * 60;

/// What stands on the list of the door: the SHA-256 of a certificate in small hex digits.
pub fn certificate_hash(der: &[u8]) -> String {
    let mut h = Sha256::new();
    h.update(der);
    h.finalize_hex()
}

impl AwayKeys {
    fn read(v: &Value) -> AwayKeys {
        let next = &v["next"];
        let certificate = next["certificate"].as_str().and_then(crate::crypto::base64_decode).filter(|c| !c.is_empty());
        AwayKeys {
            now: v["now"].as_str().filter(|h| h.len() == 64).map(str::to_string),
            next: certificate.zip(next["number"].as_str()).map(|(certificate, number)| NextKey {
                number: number.to_string(), certificate, at: next["at"].as_u64().unwrap_or(0),
            }),
            last: v["last"].as_str().unwrap_or("").to_string(),
        }
    }

    fn saved(&self) -> Value {
        json!({
            "now": self.now, "last": self.last,
            "next": self.next.as_ref().map(|n| json!({ "number": n.number, "certificate": crate::crypto::base64_encode(&n.certificate), "at": n.at })),
        })
    }

    fn is_empty(&self) -> bool { self.now.is_none() && self.next.is_none() }

    fn opens(&self, hash: &str, date: u64) -> bool {
        if self.next.as_ref().is_some_and(|n| certificate_hash(&n.certificate) == hash) { return true; }
        let old_ends = self.next.as_ref().is_some_and(|n| date.saturating_sub(n.at) >= OLD_KEY_STAYS);
        !old_ends && self.now.as_deref() == Some(hash)
    }

    /// The new key takes the place of the old one.
    fn finish(&mut self) {
        if let Some(n) = self.next.take() { (self.now, self.last) = (Some(certificate_hash(&n.certificate)), n.number); }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RevokedBy {
    ThisPc,
    Phone,
}

#[derive(Clone, Debug, PartialEq)]
pub struct Device {
    pub pairing_id: String,
    pub phone_id: String,
    pub name: String,
    pub state: PairState,
    pub revoked_by: Option<RevokedBy>,
    /// The iPhone knows of the revocation (it revoked, or it asked and was told).
    pub peer_confirmed: bool,
    /// "Disconnect": no Wi-Fi links from this iPhone and its key isn't used until "Connect".
    pub paused: bool,
    /// Kept only while it's needed: approved, pending, or revoked here until the iPhone is told.
    key: Option<String>,
    /// Build 76 review (B76-03): this iPhone's own grant to the PC share, made by this PC when it is
    /// approved. Only an approved, connected pairing's grant opens the share; revoking ends it at once.
    grant: Option<String>,
    /// Build 76 review (B76-17): approved on disk, but its key couldn't be read on this start. It is used
    /// as awaiting confirmation here and saved as approved, so its key works again once Windows can read it.
    unread: bool,
    /// Build 84: the words given to this iPhone, as they are saved. A word that this version doesn't know is kept
    /// and has no effect.
    allow: Vec<Value>,
    /// Build 85: what kind of device it is, and what runs on it. "phone" and "ios" for every one saved before.
    kind: String,
    system: String,
    /// Build 86: its keys for the way in from outside. They end with the word `away`.
    away: AwayKeys,
    /// Build 87: its places on this PC. None: it has no rules of its own, so the shared folder with everything, as before.
    rules: Option<Rules>,
    /// Build 84: fields of this iPhone that this version doesn't know. Saved again as they are.
    other: Map<String, Value>,
}

/// Build 84: the fields of a device in `trusted-devices.json` that this version knows.
const DEVICE_FIELDS: [&str; 12] = ["pairing_id", "phone_id", "name", "state", "revoked_by", "peer_confirmed", "paused", "allow", "kind", "system", "away_keys", "rules"];
/// Build 84: the fields of the whole file that this version knows.
const FILE_FIELDS: [&str; 5] = ["version", "devices", "tombstones", "secrets", "secrets_held"];

/// Build 84: everything in `v` but the fields in `known`.
fn unknown_fields(v: &Value, known: &[&str]) -> Map<String, Value> {
    v.as_object()
        .map(|o| o.iter().filter(|(k, _)| !known.contains(&k.as_str())).map(|(k, v)| (k.clone(), v.clone())).collect())
        .unwrap_or_default()
}

/// "Disconnect" was pressed. While a device has rules that an older Companion couldn't keep, that one reads "paused" always (`save`). Somebody
/// can have pressed Connect there.
fn was_paused(d: &Value) -> bool {
    let for_all = d["paused"].as_bool().unwrap_or(false);
    for_all && d["rules"]["paused"].as_bool().unwrap_or(true)
}

impl Device {
    fn may(&self, word: Word) -> bool {
        self.state == PairState::Approved && self.allow.iter().any(|w| w.as_str() == Some(word.word()))
    }

    /// The words that count now. One that this version doesn't know isn't among them.
    fn words(&self) -> Vec<Word> {
        Word::ALL.into_iter().filter(|w| self.may(*w)).collect()
    }

    /// Build 87: "Change files from outside too" belongs to this one way from outside. It is off again as soon as that way ends, and a new one
    /// begins without it.
    fn only_copies_from_outside(&mut self) {
        let Some(mut rules) = self.rules.take() else { return };
        rules.outside = false;
        self.rules = Some(rules).filter(|r| *r != Rules::default());
    }

    /// The end of a pairing takes everything with it: the words, and all that this version doesn't know.
    fn drop_allowances(&mut self) {
        self.allow.clear();
        self.away = AwayKeys::default();
        self.rules = None;
        self.other.clear();
    }
}

/// What the window shows for one device. Never holds a key.
#[derive(Clone, Debug, PartialEq)]
pub struct DeviceView {
    pub pairing_id: String,
    pub phone_id: String,
    pub name: String,
    pub state: PairState,
    pub revoked_by: Option<RevokedBy>,
    pub peer_confirmed: bool,
    pub paused: bool,
    /// The matching code, only while the request waits for an answer.
    pub code: Option<String>,
    /// Build 84: what this iPhone may do beside files.
    pub allow: Vec<Word>,
    /// Build 85: "phone", and what runs on it.
    pub kind: String,
    pub system: String,
    /// Build 86: it has a key for the way in from outside.
    pub away_key: bool,
    /// Build 87: its places on this PC.
    pub rules: Rules,
}

impl DeviceView {
    /// Build 85: trusted, not disconnected here, and with this word.
    pub fn may(&self, word: Word) -> bool {
        self.state == PairState::Approved && !self.paused && self.allow.contains(&word)
    }
}

/// What the iPhone is told about its own pairing.
#[derive(Clone, Debug, PartialEq)]
pub enum PeerView {
    Pending { code: String },
    Approved { paused: bool },
    Revoked,
    /// This PC doesn't know the pairing (never asked, forgotten, or its keys couldn't be read).
    Unknown,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum TrustError {
    /// The pairing or key was revoked or declined before, or doesn't match.
    Refused,
    /// No such pairing.
    Unknown,
    /// Not in a state that allows this.
    Invalid,
    /// Too many devices; remove one first.
    Full,
    /// The keys couldn't be saved safely, so nothing changed.
    NotSaved,
    /// Build 76 review (B76-17): a revocation, disconnect or decline holds now, but couldn't be saved.
    HeldNotSaved,
}

impl TrustError {
    pub fn message(self) -> &'static str {
        match self {
            TrustError::Refused => "This pairing was revoked or declined. Start pairing again on the iPhone.",
            TrustError::Unknown => "This device is no longer listed. Refresh the list.",
            TrustError::Invalid => "That can't be done for this device now.",
            TrustError::Full => "Too many devices are listed. Forget one you no longer use first.",
            TrustError::NotSaved => "Windows couldn't keep the device keys safely, so nothing was changed.",
            TrustError::HeldNotSaved => "Done for now, but Windows couldn't save the change. If this iPhone shows as trusted again after the Companion restarts, do it again.",
        }
    }
}

/// Keeps the keys unreadable to other Windows accounts.
pub trait Protector: Send + Sync {
    fn protect(&self, plain: &[u8]) -> Option<Vec<u8>>;
    fn unprotect(&self, blob: &[u8]) -> Option<Vec<u8>>;
}

/// Windows' per-user data protection. Off Windows there is none, so no key is ever saved.
pub struct SystemProtector;

impl Protector for SystemProtector {
    fn protect(&self, plain: &[u8]) -> Option<Vec<u8>> {
        #[cfg(windows)]
        {
            dpapi::protect(plain)
        }
        #[cfg(not(windows))]
        {
            let _ = plain;
            None
        }
    }

    fn unprotect(&self, blob: &[u8]) -> Option<Vec<u8>> {
        #[cfg(windows)]
        {
            dpapi::unprotect(blob)
        }
        #[cfg(not(windows))]
        {
            let _ = blob;
            None
        }
    }
}

/// The six digits both sides show for one pairing: SHA-256 of the pairing id, the key and the PC's
/// certificate fingerprint (64 upper-case hex digits, no colons), first four bytes, modulo a million.
pub fn pairing_code(pairing_id: &str, key: &str, fingerprint: &str) -> String {
    let fp: String = fingerprint.chars().filter(|c| *c != ':').collect::<String>().to_ascii_uppercase();
    let mut h = Sha256::new();
    h.update(format!("NX76-pair|{pairing_id}|{key}|{fp}").as_bytes());
    let d = h.finalize();
    let n = u32::from_be_bytes([d[0], d[1], d[2], d[3]]) % 1_000_000;
    format!("{n:06}")
}

/// A pairing id as the iPhone sends it: 16 to 64 letters, digits or `-`.
pub fn clean_pairing_id(raw: Option<&str>) -> Option<String> {
    let id = raw?.trim();
    let ok = (16..=64).contains(&id.len()) && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-');
    ok.then(|| id.to_string())
}

fn tomb(kind: &str, value: &str) -> String {
    let mut h = Sha256::new();
    h.update(format!("NX76-tomb|{kind}|{value}").as_bytes());
    h.finalize_hex()
}

fn same_key(a: &str, b: &str) -> bool {
    constant_time_eq(a.as_bytes(), b.as_bytes())
}

/// Build 76 review (B76-03): a grant as this PC makes it: 64 lower-case hex digits (32 random bytes).
pub fn clean_grant(raw: &str) -> Option<String> {
    let g = raw.trim();
    (g.len() == 64 && g.bytes().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))).then(|| g.to_string())
}

/// A new share grant, from the system's random source. None when there is no randomness (fail closed).
fn new_grant() -> Option<String> {
    let mut raw = [0u8; 32];
    crate::crypto::fill_random(&mut raw).ok()?;
    Some(to_hex(&raw))
}

/// Build 76 review (B76-17): a short, stable ID shown beside a device name that another listed device
/// also has: the first four letters or digits of its id, in capitals (an iPhone's id, a PC's certificate
/// fingerprint). The iPhone shows its own ID and this PC's the same way.
pub fn short_id(stable: &str) -> String {
    stable.chars().filter(char::is_ascii_alphanumeric).take(4).collect::<String>().to_ascii_uppercase()
}

/// Build 85: what the announcement in the Wi-Fi says beside the name, so an iPhone doesn't try every PC there: 16 hex
/// digits made from this PC's certificate. It is no secret and proves nothing, only the certificate itself does.
#[cfg_attr(not(windows), allow(dead_code))]
pub fn found_hint(fingerprint: &str) -> String {
    let fp: String = fingerprint.chars().filter(|c| *c != ':').collect::<String>().to_ascii_uppercase();
    let mut h = Sha256::new();
    h.update(format!("NX85-found|{fp}").as_bytes());
    to_hex(&h.finalize())[..16].to_string()
}

/// Build 76 review (B76-17): the most unreadable key blobs kept from earlier starts.
const MAX_HELD: usize = 4;

/// Build 76 review (B76-17): a change that only takes away holds in memory even when it can't be saved,
/// and the window says so instead of "nothing was changed".
fn held_not_saved(e: TrustError) -> TrustError {
    if e == TrustError::NotSaved { TrustError::HeldNotSaved } else { e }
}

/// Build 76 review (B76-03): who a share grant belongs to.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GrantOwner {
    pub pairing_id: String,
    pub phone_id: String,
}

fn from_hex(s: &str) -> Option<Vec<u8>> {
    if s.len() % 2 != 0 {
        return None;
    }
    (0..s.len()).step_by(2).map(|i| u8::from_str_radix(s.get(i..i + 2)?, 16).ok()).collect()
}

pub struct TrustStore {
    path: Option<PathBuf>,
    protector: Box<dyn Protector>,
    /// This PC's certificate fingerprint, for the matching code.
    fingerprint: String,
    devices: Vec<Device>,
    tombstones: Vec<String>,
    /// A problem the window should show, such as keys that couldn't be read back.
    pub notice: Option<&'static str>,
    /// Build 76 review (B76-17): saved key blobs this Windows account couldn't read, kept as they are
    /// and written back on every save until no entry needs them, so a passing read failure never
    /// destroys the keys.
    held: Vec<String>,
    /// Build 84: fields of the whole file that this version doesn't know. Saved again as they are.
    other: Map<String, Value>,
}

impl Default for TrustStore {
    fn default() -> Self {
        TrustStore::in_memory("")
    }
}

impl TrustStore {
    /// A list that is never saved (tests, and a PC without a settings folder).
    pub fn in_memory(fingerprint: &str) -> TrustStore {
        TrustStore {
            path: None,
            protector: Box::new(SystemProtector),
            fingerprint: fingerprint.to_string(),
            devices: Vec::new(),
            tombstones: Vec::new(),
            notice: None,
            held: Vec::new(),
            other: Map::new(),
        }
    }

    /// Reads `trusted-devices.json` in `dir`, and turns a Build 58-75 `trusted-phones.json` there into
    /// entries awaiting confirmation (its plain-text keys are never used, and the file is deleted
    /// once the new list is saved).
    pub fn load(dir: &Path, fingerprint: &str, protector: Box<dyn Protector>) -> TrustStore {
        let path = dir.join(FILE_NAME);
        let mut store = TrustStore {
            path: Some(path.clone()),
            protector,
            fingerprint: fingerprint.to_string(),
            devices: Vec::new(),
            tombstones: Vec::new(),
            notice: None,
            held: Vec::new(),
            other: Map::new(),
        };
        if let Some(v) = std::fs::read(&path).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok()) {
            store.read_saved(&v);
        }
        let legacy = dir.join(LEGACY_FILE_NAME);
        if let Some(v) = std::fs::read(&legacy).ok().and_then(|b| serde_json::from_slice::<Value>(&b).ok()) {
            store.read_legacy(&v);
            if store.save().is_ok() {
                let _ = std::fs::remove_file(&legacy);
            }
        }
        store
    }

    fn read_saved(&mut self, v: &Value) {
        self.other = unknown_fields(v, &FILE_FIELDS);
        // Build 76 review (B76-17): blobs held from an earlier start first, then the newest; a blob this
        // account can't read is kept as it is, never dropped.
        let mut blobs: Vec<String> = v["secrets_held"]
            .as_array()
            .map(|a| a.iter().filter_map(|b| b.as_str().map(str::to_string)).collect())
            .unwrap_or_default();
        blobs.extend(v["secrets"].as_str().map(str::to_string));
        let mut secrets = serde_json::Map::new();
        for hex in blobs.into_iter().filter(|h| !h.is_empty()) {
            let read = from_hex(&hex)
                .and_then(|blob| self.protector.unprotect(&blob))
                .and_then(|plain| serde_json::from_slice::<Value>(&plain).ok())
                .and_then(|v| v.as_object().cloned());
            match read {
                Some(map) => secrets.extend(map),
                None if self.held.len() < MAX_HELD && !self.held.contains(&hex) => self.held.push(hex),
                None => {}
            }
        }
        if !self.held.is_empty() {
            self.notice = Some("The saved device keys couldn't be read on this Windows account. They are kept, and work again if Windows can read them later. To use an iPhone now, pair it again.");
        }
        self.tombstones = v["tombstones"]
            .as_array()
            .map(|a| a.iter().filter_map(|t| t.as_str().map(str::to_string)).collect())
            .unwrap_or_default();
        for d in v["devices"].as_array().cloned().unwrap_or_default() {
            let (Some(pairing_id), Some(phone_id), Some(state)) = (
                d["pairing_id"].as_str().map(str::to_string),
                d["phone_id"].as_str().map(str::to_string),
                d["state"].as_str().and_then(PairState::parse),
            ) else {
                continue;
            };
            // Build 76 (03aa07f) kept the key alone; from the B76 review on, the key and the share grant.
            let saved = secrets.get(&pairing_id);
            let key = saved
                .and_then(|k| k.as_str().or_else(|| k["key"].as_str()))
                .and_then(|k| crate::phone_tunnel::clean_key(Some(k)));
            let grant = saved.and_then(|k| k["grant"].as_str()).and_then(clean_grant);
            let revoked_by = match d["revoked_by"].as_str() {
                Some("pc") => Some(RevokedBy::ThisPc),
                Some("phone") => Some(RevokedBy::Phone),
                _ => None,
            };
            let mut device = Device {
                pairing_id,
                phone_id,
                name: d["name"].as_str().unwrap_or("iPhone").to_string(),
                state,
                revoked_by,
                peer_confirmed: d["peer_confirmed"].as_bool().unwrap_or(false),
                paused: was_paused(&d),
                key,
                grant,
                unread: false,
                allow: d["allow"].as_array().cloned().unwrap_or_default(),
                kind: d["kind"].as_str().unwrap_or("phone").to_string(),
                system: d["system"].as_str().unwrap_or("ios").to_string(),
                away: AwayKeys::read(&d["away_keys"]),
                rules: d.get("rules").map(Rules::read),
                other: unknown_fields(&d, &DEVICE_FIELDS),
            };
            match device.state {
                // Fail closed: an approval whose key is gone is never used. When its key is only unreadable
                // now, it is kept as approved on disk (B76-17).
                PairState::Approved if device.key.is_none() => {
                    device.unread = !self.held.is_empty();
                    device.state = PairState::Legacy;
                }
                // A request without its key can't be answered; it is dropped.
                PairState::Pending if device.key.is_none() => continue,
                PairState::Legacy => {
                    device.key = None;
                    device.grant = None;
                }
                // Without the key the iPhone can't be told; it learns when its key is turned down.
                PairState::Revoked if device.key.is_none() => device.peer_confirmed = true,
                _ => {}
            }
            // Build 84: only an approved pairing has any, also one whose key is only unreadable now.
            if device.state != PairState::Approved && !device.unread {
                device.drop_allowances();
            }
            if self.devices.len() < MAX_DEVICES {
                self.devices.push(device);
            }
        }
    }

    fn read_legacy(&mut self, v: &Value) {
        for p in v["phones"].as_array().cloned().unwrap_or_default() {
            let Some(phone_id) = p["id"].as_str().map(str::to_string) else { continue };
            if let Some(old) = crate::phone_tunnel::clean_key(p["key"].as_str()) {
                self.add_tomb(tomb("key", &old));
            }
            if self.devices.iter().any(|d| d.phone_id == phone_id) || self.devices.len() >= MAX_DEVICES {
                continue;
            }
            self.devices.push(Device {
                pairing_id: format!("legacy-{}", &tomb("legacy", &phone_id)[..24]),
                phone_id,
                name: p["name"].as_str().unwrap_or("iPhone").to_string(),
                state: PairState::Legacy,
                revoked_by: None,
                peer_confirmed: true,
                paused: false,
                key: None,
                grant: None,
                unread: false,
                allow: Vec::new(),
                kind: "phone".into(),
                system: "ios".into(),
                away: AwayKeys::default(),
                rules: None,
                other: Map::new(),
            });
        }
    }

    /// Saves the list, with the keys protected apart from it. With keys to keep and no way to protect
    /// them, nothing is written and the caller undoes its change.
    pub fn save(&self) -> Result<(), TrustError> {
        let Some(path) = &self.path else { return Ok(()) };
        let mut secrets = serde_json::Map::new();
        for d in &self.devices {
            if d.key.is_some() || d.grant.is_some() {
                // A grant is kept only beside an approved pairing (see `grant_owner`).
                let grant = d.grant.as_ref().filter(|_| d.state == PairState::Approved);
                secrets.insert(d.pairing_id.clone(), json!({ "key": d.key, "grant": grant }));
            }
        }
        // B76-17: unreadable blobs stay on disk while an entry still waits for them.
        let held: Vec<&String> = if self.devices.iter().any(|d| d.unread && d.state == PairState::Legacy) {
            self.held.iter().collect()
        } else {
            Vec::new()
        };
        let secret_hex = if secrets.is_empty() {
            String::new()
        } else {
            let plain = Value::Object(secrets).to_string();
            let blob = self.protector.protect(plain.as_bytes()).ok_or(TrustError::NotSaved)?;
            to_hex(&blob)
        };
        let devices: Vec<Value> = self
            .devices
            .iter()
            .map(|d| {
                // B76-17: an approval whose key couldn't be read on this start stays approved on disk.
                let state = if d.unread && d.state == PairState::Legacy && !held.is_empty() { PairState::Approved } else { d.state };
                // Build 84: what this version doesn't know comes first, and its own fields go over it.
                let mut saved = Value::Object(d.other.clone());
                saved["pairing_id"] = json!(d.pairing_id);
                saved["phone_id"] = json!(d.phone_id);
                saved["name"] = json!(d.name);
                saved["state"] = json!(state.word());
                saved["revoked_by"] = json!(match d.revoked_by { Some(RevokedBy::ThisPc) => "pc", Some(RevokedBy::Phone) => "phone", None => "" });
                saved["peer_confirmed"] = json!(d.peer_confirmed);
                saved["paused"] = json!(d.paused);
                // Build 85: only what isn't an iPhone, so a list of iPhones stays as Build 84 wrote it.
                if (d.kind.as_str(), d.system.as_str()) != ("phone", "ios") {
                    saved["kind"] = json!(d.kind);
                    saved["system"] = json!(d.system);
                }
                if !d.allow.is_empty() {
                    saved["allow"] = json!(d.allow);
                }
                if !d.away.is_empty() {
                    saved["away_keys"] = d.away.saved();
                }
                if let Some(rules) = &d.rules {
                    saved["rules"] = rules.saved();
                    // Build 87: an older Companion knows no rules and would open the shared folder with everything. For it this device is
                    // disconnected, and whether it really is stands beside the rules.
                    if !rules.hold_in_an_older_companion() {
                        saved["rules"]["paused"] = json!(d.paused);
                        saved["paused"] = json!(true);
                    }
                }
                saved
            })
            .collect();
        let mut body = Value::Object(self.other.clone());
        body["version"] = json!(1);
        body["devices"] = json!(devices);
        body["tombstones"] = json!(self.tombstones);
        body["secrets"] = json!(secret_hex);
        if !held.is_empty() {
            body["secrets_held"] = json!(held);
        }
        let body = body.to_string();
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(|_| TrustError::NotSaved)?;
        }
        let tmp = path.with_extension("json.tmp");
        std::fs::write(&tmp, body).map_err(|_| TrustError::NotSaved)?;
        std::fs::rename(&tmp, path).map_err(|_| {
            let _ = std::fs::remove_file(&tmp);
            TrustError::NotSaved
        })
    }

    fn add_tomb(&mut self, t: String) {
        if !self.tombstones.contains(&t) {
            self.tombstones.push(t);
        }
        while self.tombstones.len() > MAX_TOMBSTONES {
            self.tombstones.remove(0);
        }
    }

    fn bury(&mut self, pairing_id: &str, key: Option<&str>) {
        self.add_tomb(tomb("pairing", pairing_id));
        if let Some(k) = key {
            self.add_tomb(tomb("key", k));
        }
    }

    fn buried(&self, kind: &str, value: &str) -> bool {
        let t = tomb(kind, value);
        self.tombstones.iter().any(|x| x == &t)
    }

    fn find(&self, pairing_id: &str) -> Option<usize> {
        self.devices.iter().position(|d| d.pairing_id == pairing_id)
    }

    /// The device holding this pairing, when `key` is its key.
    fn proven(&self, pairing_id: &str, key: &str) -> Option<usize> {
        let i = self.find(pairing_id)?;
        self.devices[i].key.as_deref().filter(|k| same_key(k, key)).map(|_| i)
    }

    fn code_of(&self, d: &Device) -> Option<String> {
        d.key.as_deref().map(|k| pairing_code(&d.pairing_id, k, &self.fingerprint))
    }

    /// Runs `change`; when the result can't be saved, puts everything back (fail closed).
    fn commit<T>(&mut self, change: impl FnOnce(&mut Self) -> Result<T, TrustError>) -> Result<T, TrustError> {
        let devices = self.devices.clone();
        let tombstones = self.tombstones.clone();
        let out = change(self)?;
        if let Err(e) = self.save() {
            self.devices = devices;
            self.tombstones = tombstones;
            return Err(e);
        }
        Ok(out)
    }

    /// For tests: a request of an iPhone.
    #[cfg(test)]
    pub fn offer(&mut self, pairing_id: &str, phone_id: &str, name: &str, key: &str) -> Result<PeerView, TrustError> {
        self.offer_from("ios", pairing_id, phone_id, name, key)
    }

    /// The iPhone asks to pair. Kept as pending; nothing is trusted by this.
    pub fn offer_from(&mut self, system: &str, pairing_id: &str, phone_id: &str, name: &str, key: &str) -> Result<PeerView, TrustError> {
        if self.buried("pairing", pairing_id) || self.buried("key", key) {
            return Err(TrustError::Refused);
        }
        if let Some(i) = self.find(pairing_id) {
            // The same request again (a lost answer) gets the same answer; any other key is refused.
            let d = &self.devices[i];
            if d.key.as_deref().is_none_or(|k| !same_key(k, key)) || d.phone_id != phone_id {
                return Err(TrustError::Refused);
            }
            return Ok(match d.state {
                PairState::Pending => PeerView::Pending { code: self.code_of(d).unwrap_or_default() },
                PairState::Approved => PeerView::Approved { paused: d.paused },
                _ => return Err(TrustError::Refused),
            });
        }
        if self.devices.iter().any(|d| d.key.as_deref().is_some_and(|k| same_key(k, key))) {
            return Err(TrustError::Refused);
        }
        // A newer request from the same iPhone replaces its older one.
        self.devices.retain(|d| !(d.state == PairState::Pending && d.phone_id == phone_id));
        while self.devices.iter().filter(|d| d.state == PairState::Pending).count() >= MAX_PENDING {
            let oldest = self.devices.iter().position(|d| d.state == PairState::Pending).unwrap_or(0);
            self.devices.remove(oldest);
        }
        if self.devices.len() >= MAX_DEVICES {
            // Make room by dropping the oldest entry that grants nothing and needs nothing more.
            match self.devices.iter().position(|d| d.state == PairState::Revoked && d.peer_confirmed || d.state == PairState::Legacy) {
                Some(i) => {
                    let gone = self.devices.remove(i);
                    self.add_tomb(tomb("pairing", &gone.pairing_id));
                }
                None => return Err(TrustError::Full),
            }
        }
        let device = Device {
            pairing_id: pairing_id.to_string(),
            phone_id: phone_id.to_string(),
            name: name.to_string(),
            state: PairState::Pending,
            revoked_by: None,
            peer_confirmed: false,
            paused: false,
            key: Some(key.to_string()),
            grant: None,
            unread: false,
            allow: Vec::new(),
            kind: "phone".into(),
            system: if system.is_empty() { "ios".into() } else { system.to_string() },
            away: AwayKeys::default(),
            rules: None,
            other: Map::new(),
        };
        let code = self.code_of(&device).unwrap_or_default();
        self.devices.push(device);
        // A request isn't a grant: when it can't be saved it still waits here until the window closes,
        // and Approve then fails closed.
        let _ = self.save();
        Ok(PeerView::Pending { code })
    }

    /// For tests: with everything in the shared folder, as every device had it before Build 87.
    #[cfg(test)]
    pub fn approve(&mut self, pairing_id: &str) -> Result<(), TrustError> { self.approve_with(pairing_id, crate::rules::Level::All) }

    /// Approve on this PC. Any earlier pairing of the same iPhone is replaced and its key buried. Build 87: `level` is what it may do in the
    /// shared folder.
    pub fn approve_with(&mut self, pairing_id: &str, level: crate::rules::Level) -> Result<(), TrustError> {
        let i = self.find(pairing_id).ok_or(TrustError::Unknown)?;
        if self.devices[i].state != PairState::Pending || self.devices[i].key.is_none() {
            return Err(TrustError::Invalid);
        }
        let phone_id = self.devices[i].phone_id.clone();
        self.commit(|s| {
            let old: Vec<Device> = s
                .devices
                .iter()
                .filter(|d| d.phone_id == phone_id && d.pairing_id != pairing_id && matches!(d.state, PairState::Approved | PairState::Legacy))
                .cloned()
                .collect();
            for d in &old {
                s.bury(&d.pairing_id, d.key.as_deref());
            }
            s.devices.retain(|d| !old.iter().any(|o| o.pairing_id == d.pairing_id));
            let i = s.find(pairing_id).ok_or(TrustError::Unknown)?;
            s.devices[i].state = PairState::Approved;
            s.devices[i].paused = false;
            // B76-03: this iPhone's own grant to the share, never another iPhone's or the shared password.
            s.devices[i].grant = Some(new_grant().ok_or(TrustError::NotSaved)?);
            // Build 84: a new pairing begins without any word, also when it takes the place of an older one.
            s.devices[i].drop_allowances();
            s.devices[i].rules = Some(Rules::shared(level)).filter(|r| *r != Rules::default());
            Ok(())
        })
    }

    /// Build 87: the places of an approved device, as the window sets them. A change that only takes away holds at once, whether or not it
    /// can be saved, as `revoke` does. One that gives something counts only once it is saved.
    /// `shared`: the shared folder now, because two places can lie in each other.
    pub fn set_rules(&mut self, pairing_id: &str, rules: Rules, shared: &Path) -> Result<(), TrustError> {
        let i = self.find(pairing_id).ok_or(TrustError::Unknown)?;
        if self.devices[i].state != PairState::Approved { return Err(TrustError::Invalid); }
        let new = (rules != Rules::default()).then_some(rules);
        if new.clone().unwrap_or_default().no_wider_than(&self.devices[i].rules.clone().unwrap_or_default(), shared) {
            self.devices[i].rules = new;
            return self.save().map_err(held_not_saved);
        }
        self.commit(|s| { s.devices[i].rules = new; Ok(()) })
    }

    /// Build 87: the places of the device whose grant this is. None: the grant opens nothing any more.
    pub fn rules_of(&self, pairing_id: &str, grant: &str) -> Option<Rules> {
        if !self.grant_live(pairing_id, grant) { return None; }
        self.find(pairing_id).map(|i| self.devices[i].rules.clone().unwrap_or_default())
    }

    /// Build 84: gives an approved iPhone a word. It counts only once it is saved.
    pub fn allow(&mut self, pairing_id: &str, word: Word) -> Result<(), TrustError> {
        let i = self.find(pairing_id).ok_or(TrustError::Unknown)?;
        if self.devices[i].state != PairState::Approved {
            return Err(TrustError::Invalid);
        }
        if self.devices[i].may(word) {
            return Ok(());
        }
        self.commit(|s| {
            if word == Word::Away { s.devices[i].only_copies_from_outside(); }
            s.devices[i].allow.push(json!(word.word()));
            Ok(())
        })
    }

    /// Build 84: takes a word away. Holds at once, whether or not it can be saved, as `revoke` does.
    pub fn deny(&mut self, pairing_id: &str, word: Word) -> Result<(), TrustError> {
        let i = self.find(pairing_id).ok_or(TrustError::Unknown)?;
        self.devices[i].allow.retain(|w| w.as_str() != Some(word.word()));
        if word == Word::Away {
            self.devices[i].away = AwayKeys::default();
            self.devices[i].only_copies_from_outside();
        }
        self.save().map_err(held_not_saved)
    }

    // Build 86: the iPhone's key for the way in from outside

    /// "Allow" in the window: the certificate counts together with the word, and only once both are saved.
    pub fn away_allow(&mut self, pairing_id: &str, number: &str, certificate: Vec<u8>, date: u64) -> Result<(), TrustError> {
        let i = self.find(pairing_id).ok_or(TrustError::Unknown)?;
        if self.devices[i].state != PairState::Approved { return Err(TrustError::Invalid); }
        self.commit(|s| {
            let d = &mut s.devices[i];
            d.away.next = Some(NextKey { number: number.to_string(), certificate, at: date });
            // Not for a key that takes the place of an older one: then nothing was turned off.
            if !d.may(Word::Away) {
                d.only_copies_from_outside();
                d.allow.push(json!(Word::Away.word()));
            }
            Ok(())
        })
    }

    /// The certificate of a change that was allowed, for the iPhone that asks how it stands. An empty one: that change is finished.
    pub fn away_certificate(&self, pairing_id: &str, number: &str) -> Option<Vec<u8>> {
        let d = &self.devices[self.find(pairing_id)?];
        if !d.may(Word::Away) { return None; }
        match &d.away.next {
            Some(n) if n.number == number => Some(n.certificate.clone()),
            _ if d.away.now.is_some() && d.away.last == number => Some(Vec::new()),
            _ => None,
        }
    }

    /// The iPhone has saved the certificate of this change. Now the older key goes. False: there is no such change.
    pub fn away_done(&mut self, pairing_id: &str, number: &str) -> Result<bool, TrustError> {
        let Some(i) = self.find(pairing_id) else { return Ok(false) };
        if self.away_certificate(pairing_id, number).is_none() { return Ok(false); }
        if self.devices[i].away.next.as_ref().is_none_or(|n| n.number != number) { return Ok(true); }
        self.commit(|s| { s.devices[i].away.finish(); Ok(true) })
    }

    /// The iPhone has stopped the change before its end. Without another key it has none, so the word goes too.
    pub fn away_cancel(&mut self, pairing_id: &str, number: &str) -> Result<(), TrustError> {
        let Some(i) = self.find(pairing_id) else { return Ok(()) };
        if self.devices[i].away.next.as_ref().is_none_or(|n| n.number != number) { return Ok(()); }
        self.devices[i].away.next = None;
        if self.devices[i].away.is_empty() { return self.deny(pairing_id, Word::Away); }
        self.save().map_err(held_not_saved)
    }

    /// The pairing that this certificate opens the door for now: approved, not disconnected, with the word `away`.
    pub fn away_owner(&self, hash: &str, date: u64) -> Option<String> {
        self.devices.iter().find(|d| !d.paused && d.may(Word::Away) && d.away.opens(hash, date)).map(|d| d.pairing_id.clone())
    }

    /// The iPhone came in with this certificate. With the new one the older one goes, also when the word "done" got lost.
    pub fn away_came(&mut self, pairing_id: &str, hash: &str) {
        let Some(i) = self.find(pairing_id) else { return };
        if self.devices[i].away.next.as_ref().is_some_and(|n| certificate_hash(&n.certificate) == hash) {
            let _ = self.commit(|s| { s.devices[i].away.finish(); Ok(()) });
        }
    }

    /// Decline on this PC: the request and its key never pair.
    pub fn decline(&mut self, pairing_id: &str) -> Result<(), TrustError> {
        let i = self.find(pairing_id).ok_or(TrustError::Unknown)?;
        if self.devices[i].state != PairState::Pending {
            return Err(TrustError::Invalid);
        }
        let gone = self.devices.remove(i);
        self.bury(&gone.pairing_id, gone.key.as_deref());
        // Declining only takes away; it holds in memory even when it can't be saved.
        self.save().map_err(held_not_saved)
    }

    /// Revoke on this PC. Takes effect at once, whether or not it can be saved; the key is kept only to
    /// tell the iPhone, never to reach it.
    pub fn revoke(&mut self, pairing_id: &str) -> Result<(), TrustError> {
        let i = self.find(pairing_id).ok_or(TrustError::Unknown)?;
        let d = &mut self.devices[i];
        match d.state {
            PairState::Revoked => return Ok(()),
            PairState::Pending => return self.decline(pairing_id),
            PairState::Approved | PairState::Legacy => {}
        }
        d.state = PairState::Revoked;
        d.revoked_by = Some(RevokedBy::ThisPc);
        d.paused = false;
        d.grant = None;
        d.drop_allowances();
        d.peer_confirmed = d.key.is_none();
        d.unread = false;
        let key = d.key.clone();
        let pid = d.pairing_id.clone();
        self.bury(&pid, key.as_deref());
        self.save().map_err(held_not_saved)
    }

    /// The iPhone revoked this pairing and proved it with the key. Always ends the pairing here.
    pub fn phone_revoked(&mut self, pairing_id: &str, key: &str) -> bool {
        let Some(i) = self.proven(pairing_id, key) else { return false };
        let d = &mut self.devices[i];
        if d.state == PairState::Pending {
            let gone = self.devices.remove(i);
            self.bury(&gone.pairing_id, gone.key.as_deref());
        } else {
            if d.state != PairState::Revoked {
                d.revoked_by = Some(RevokedBy::Phone);
            }
            d.state = PairState::Revoked;
            d.paused = false;
            d.peer_confirmed = true;
            d.key = None;
            d.grant = None;
            d.drop_allowances();
            let pid = d.pairing_id.clone();
            self.bury(&pid, Some(key));
        }
        let _ = self.save();
        true
    }

    /// The iPhone turned this key down (it no longer trusts this PC): the pairing ends here too.
    pub fn turned_down(&mut self, key: &str) -> bool {
        let Some(i) = self.devices.iter().position(|d| d.state == PairState::Approved && d.key.as_deref().is_some_and(|k| same_key(k, key))) else {
            return false;
        };
        let pid = self.devices[i].pairing_id.clone();
        self.phone_revoked(&pid, key)
    }

    /// What the iPhone is told about its own pairing. Telling it of a revocation counts as its
    /// confirmation, and the key is then dropped.
    pub fn status(&mut self, pairing_id: &str, key: &str) -> PeerView {
        let Some(i) = self.proven(pairing_id, key) else {
            return if self.buried("pairing", pairing_id) { PeerView::Revoked } else { PeerView::Unknown };
        };
        let d = &mut self.devices[i];
        match d.state {
            PairState::Pending => {
                let code = pairing_code(&d.pairing_id, key, &self.fingerprint);
                PeerView::Pending { code }
            }
            PairState::Approved => PeerView::Approved { paused: d.paused },
            PairState::Legacy => PeerView::Unknown,
            PairState::Revoked => {
                if !d.peer_confirmed {
                    d.peer_confirmed = true;
                    d.key = None;
                    let _ = self.save();
                }
                PeerView::Revoked
            }
        }
    }

    /// "Disconnect" (true) or "Connect" (false) for an approved device. The pairing stays.
    pub fn set_paused(&mut self, pairing_id: &str, paused: bool) -> Result<(), TrustError> {
        let i = self.find(pairing_id).ok_or(TrustError::Unknown)?;
        if self.devices[i].state != PairState::Approved {
            return Err(TrustError::Invalid);
        }
        if paused {
            // Pausing only takes away, so it holds even when it can't be saved.
            self.devices[i].paused = true;
            return self.save().map_err(held_not_saved);
        }
        self.commit(|s| {
            s.devices[i].paused = false;
            Ok(())
        })
    }

    /// Removes a revoked, declined or legacy entry from the list. An approved one must be revoked first.
    pub fn forget(&mut self, pairing_id: &str) -> Result<(), TrustError> {
        let i = self.find(pairing_id).ok_or(TrustError::Unknown)?;
        match self.devices[i].state {
            PairState::Approved => Err(TrustError::Invalid),
            PairState::Pending => self.decline(pairing_id),
            PairState::Revoked | PairState::Legacy => {
                let gone = self.devices.remove(i);
                self.bury(&gone.pairing_id, gone.key.as_deref());
                self.save()
            }
        }
    }

    /// The key to send to this iPhone in place of the PIN: only an approved, connected pairing of
    /// this iPhone, never another iPhone's and never the last one used.
    pub fn key_for(&self, phone_id: &str) -> Option<String> {
        self.devices
            .iter()
            .find(|d| d.phone_id == phone_id && d.state == PairState::Approved && !d.paused)
            .and_then(|d| d.key.clone())
    }

    /// Build 76 review (B76-11): the iPhone an approved pairing's key belongs to.
    pub fn owner_of_key(&self, key: &str) -> Option<String> {
        self.devices
            .iter()
            .find(|d| d.state == PairState::Approved && d.key.as_deref().is_some_and(|k| same_key(k, key)))
            .map(|d| d.phone_id.clone())
    }

    /// True while `key` still belongs to an approved, connected pairing. A typed PIN is never a key.
    pub fn key_in_use(&self, key: &str) -> bool {
        self.devices
            .iter()
            .any(|d| d.state == PairState::Approved && !d.paused && d.key.as_deref().is_some_and(|k| same_key(k, key)))
    }

    /// True when this iPhone was disconnected here, or revoked here and not yet told: its Wi-Fi links
    /// are turned away (it then asks `/_nx/v1/pairing` with its key).
    /// Build 76 review (B76-11): a newer request still waiting for Approve doesn't hide an older pairing
    /// that was disconnected or revoked here; the newest pairing that isn't a request decides.
    pub fn turned_away(&self, phone_id: &str) -> Option<&'static str> {
        let latest = self.devices.iter().rev().find(|d| d.phone_id == phone_id && d.state != PairState::Pending)?;
        match latest.state {
            PairState::Approved if latest.paused => Some("paused"),
            PairState::Revoked if !latest.peer_confirmed => Some("check"),
            _ => None,
        }
    }

    /// Build 76 review (B76-03): the share grant the iPhone is given with "approved", proven by its key.
    /// A pairing approved before grants existed gets one now. None unless approved here.
    pub fn share_grant(&mut self, pairing_id: &str, key: &str) -> Option<String> {
        let i = self.proven(pairing_id, key)?;
        if self.devices[i].state != PairState::Approved {
            return None;
        }
        if self.devices[i].grant.is_none() {
            let made = new_grant()?;
            self.devices[i].grant = Some(made);
            if self.save().is_err() {
                // Fail closed: a grant that isn't kept would stop working after a restart.
                self.devices[i].grant = None;
                return None;
            }
        }
        self.devices[i].grant.clone()
    }

    /// Build 76 review (B76-03): the approved, connected pairing that `presented` is the share grant of.
    /// Every grant is compared, in constant time, so the answer takes as long whichever one matches.
    pub fn grant_owner(&self, presented: &str) -> Option<GrantOwner> {
        let presented = presented.trim();
        let mut owner = None;
        for d in &self.devices {
            let Some(g) = d.grant.as_deref() else { continue };
            if constant_time_eq(g.as_bytes(), presented.as_bytes()) && d.state == PairState::Approved && !d.paused {
                owner = Some(GrantOwner { pairing_id: d.pairing_id.clone(), phone_id: d.phone_id.clone() });
            }
        }
        owner
    }

    /// Build 76 review (B76-03): true while `grant` still opens the share for this pairing (checked again
    /// during long downloads and before an upload is published).
    pub fn grant_live(&self, pairing_id: &str, grant: &str) -> bool {
        self.grant_owner(grant).is_some_and(|o| o.pairing_id == pairing_id)
    }

    /// Build 84: true while `grant` opens the share for this pairing and the iPhone has this word. Asked again
    /// during long work, so a no counts in the middle of it.
    pub fn word_live(&self, pairing_id: &str, grant: &str, word: Word) -> bool {
        self.words_of(pairing_id, grant).contains(&word)
    }

    /// Build 84: the words of the iPhone whose grant this is.
    pub fn words_of(&self, pairing_id: &str, grant: &str) -> Vec<Word> {
        if !self.grant_live(pairing_id, grant) {
            return Vec::new();
        }
        self.find(pairing_id).map(|i| self.devices[i].words()).unwrap_or_default()
    }

    /// Build 76 review (B76-03): the iPhone with this id may use the cable to the share: its newest
    /// pairing is approved and connected here.
    pub fn approved_phone(&self, phone_id: &str) -> bool {
        self.devices.iter().rev().find(|d| d.phone_id == phone_id)
            .is_some_and(|d| d.state == PairState::Approved && !d.paused)
    }

    /// Build 76 review (B76-03): this iPhone's newest pairing was revoked or is disconnected here.
    pub fn phone_shut_out(&self, phone_id: &str) -> bool {
        self.devices.iter().rev().find(|d| d.phone_id == phone_id)
            .is_some_and(|d| d.state == PairState::Revoked || (d.state == PairState::Approved && d.paused))
    }

    pub fn phone_of(&self, pairing_id: &str) -> Option<String> {
        self.find(pairing_id).map(|i| self.devices[i].phone_id.clone())
    }

    pub fn list(&self) -> Vec<DeviceView> {
        self.devices
            .iter()
            .map(|d| DeviceView {
                pairing_id: d.pairing_id.clone(),
                phone_id: d.phone_id.clone(),
                name: d.name.clone(),
                state: d.state,
                revoked_by: d.revoked_by,
                peer_confirmed: d.peer_confirmed,
                paused: d.paused,
                code: if d.state == PairState::Pending { self.code_of(d) } else { None },
                allow: d.words(),
                kind: d.kind.clone(),
                system: d.system.clone(),
                away_key: !d.away.is_empty(),
                rules: d.rules.clone().unwrap_or_default(),
            })
            .collect()
    }
}

/// Windows' per-user data protection (`CryptProtectData`), so another Windows account on this PC
/// can't read the keys. Compiled everywhere so it is type-checked; called only on Windows.
#[cfg_attr(not(windows), allow(dead_code))]
mod dpapi {
    use std::ffi::c_void;
    use std::ptr;

    #[repr(C)]
    struct DataBlob {
        cb: u32,
        pb: *mut u8,
    }

    #[cfg_attr(windows, link(name = "crypt32"))]
    extern "system" {
        fn CryptProtectData(
            data_in: *const DataBlob,
            description: *const u16,
            entropy: *const DataBlob,
            reserved: *mut c_void,
            prompt: *mut c_void,
            flags: u32,
            data_out: *mut DataBlob,
        ) -> i32;
        fn CryptUnprotectData(
            data_in: *const DataBlob,
            description: *mut *mut u16,
            entropy: *const DataBlob,
            reserved: *mut c_void,
            prompt: *mut c_void,
            flags: u32,
            data_out: *mut DataBlob,
        ) -> i32;
    }

    #[cfg_attr(windows, link(name = "kernel32"))]
    extern "system" {
        fn LocalFree(mem: *mut c_void) -> *mut c_void;
    }

    /// Never show a Windows prompt.
    const CRYPTPROTECT_UI_FORBIDDEN: u32 = 0x1;
    /// Ties the protected keys to this use, so another program's protected data isn't taken for them.
    const ENTROPY: &[u8] = b"NewExplorer Companion trusted devices v1";

    fn blob(bytes: &[u8]) -> Option<DataBlob> {
        Some(DataBlob { cb: u32::try_from(bytes.len()).ok()?, pb: bytes.as_ptr() as *mut u8 })
    }

    fn take(ok: i32, out: DataBlob) -> Option<Vec<u8>> {
        if ok == 0 || out.pb.is_null() {
            return None;
        }
        // SAFETY: on success Windows hands back `cb` bytes at `pb`, freed with LocalFree.
        let bytes = unsafe { std::slice::from_raw_parts(out.pb, out.cb as usize).to_vec() };
        unsafe { LocalFree(out.pb as *mut c_void) };
        Some(bytes)
    }

    pub fn protect(plain: &[u8]) -> Option<Vec<u8>> {
        let input = blob(plain)?;
        let entropy = blob(ENTROPY)?;
        let mut out = DataBlob { cb: 0, pb: ptr::null_mut() };
        // SAFETY: every pointer is valid for the call; `out` is filled by Windows.
        let ok = unsafe {
            CryptProtectData(&input, ptr::null(), &entropy, ptr::null_mut(), ptr::null_mut(), CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        };
        take(ok, out)
    }

    pub fn unprotect(protected: &[u8]) -> Option<Vec<u8>> {
        let input = blob(protected)?;
        let entropy = blob(ENTROPY)?;
        let mut out = DataBlob { cb: 0, pb: ptr::null_mut() };
        // SAFETY: as above.
        let ok = unsafe {
            CryptUnprotectData(&input, ptr::null_mut(), &entropy, ptr::null_mut(), ptr::null_mut(), CRYPTPROTECT_UI_FORBIDDEN, &mut out)
        };
        take(ok, out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::rules::Level;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;

    /// Stands in for DPAPI: reversible, and can be made to fail.
    struct TestProtector(Arc<AtomicBool>);
    impl Protector for TestProtector {
        fn protect(&self, plain: &[u8]) -> Option<Vec<u8>> {
            if self.0.load(Ordering::SeqCst) { None } else { Some(plain.iter().map(|b| b ^ 0x5a).collect()) }
        }
        fn unprotect(&self, blob: &[u8]) -> Option<Vec<u8>> {
            if self.0.load(Ordering::SeqCst) { None } else { Some(blob.iter().map(|b| b ^ 0x5a).collect()) }
        }
    }

    const FP: &str = "AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89:AB:CD:EF:01:23:45:67:89";
    const PID_A: &str = "pair-a-000000000000000000000001";
    const PID_A2: &str = "pair-a-000000000000000000000002";
    const PID_B: &str = "pair-b-000000000000000000000001";

    fn key(c: char) -> String {
        std::iter::repeat(c).take(43).collect()
    }

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("nx76-trust-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn store(dir: &Path, fail: &Arc<AtomicBool>) -> TrustStore {
        TrustStore::load(dir, FP, Box::new(TestProtector(fail.clone())))
    }

    #[test]
    fn b76_code_is_the_same_on_both_sides_and_tied_to_the_certificate() {
        let a = pairing_code(PID_A, &key('k'), FP);
        assert_eq!(a.len(), 6);
        assert!(a.chars().all(|c| c.is_ascii_digit()));
        // Colons and case don't matter; the certificate, the key and the pairing id do.
        assert_eq!(a, pairing_code(PID_A, &key('k'), &FP.replace(':', "").to_lowercase()));
        assert_ne!(a, pairing_code(PID_A, &key('k'), &FP.replace("AB", "AC")));
        assert_ne!(a, pairing_code(PID_A, &key('j'), FP));
        assert_ne!(a, pairing_code(PID_A2, &key('k'), FP));
        // The same value the iPhone works out (Tests/Build76TrustTests.swift checks this vector).
        assert_eq!(pairing_code("0123456789abcdef0123", "0123456789abcdefghijklmnopqrstuvwxyzABCDEFG", &"0".repeat(64)), "595457");
        assert!(clean_pairing_id(Some(PID_A)).is_some());
        assert!(clean_pairing_id(Some("short")).is_none());
        assert!(clean_pairing_id(Some("pair/with/slashes/0000000")).is_none());
    }

    #[test]
    fn b76_a_request_is_never_a_grant_until_approved_here() {
        let mut s = TrustStore::in_memory(FP);
        let v = s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        let PeerView::Pending { code } = v else { panic!("{v:?}") };
        assert_eq!(code, pairing_code(PID_A, &key('a'), FP));
        assert_eq!(s.key_for("A"), None);
        assert!(!s.key_in_use(&key('a')));
        assert_eq!(s.list()[0].code.as_deref(), Some(code.as_str()));
        // A repeated request (lost answer) gets the same answer; another key under it is refused.
        assert_eq!(s.offer(PID_A, "A", "iPhone", &key('a')), Ok(PeerView::Pending { code: code.clone() }));
        assert_eq!(s.offer(PID_A, "A", "iPhone", &key('x')), Err(TrustError::Refused));
        assert_eq!(s.offer(PID_A, "B", "iPhone", &key('a')), Err(TrustError::Refused));
        s.approve(PID_A).unwrap();
        assert_eq!(s.key_for("A"), Some(key('a')));
        assert_eq!(s.status(PID_A, &key('a')), PeerView::Approved { paused: false });
        assert_eq!(s.list()[0].code, None);
        // The wrong key proves nothing.
        assert_eq!(s.status(PID_A, &key('z')), PeerView::Unknown);
    }

    #[test]
    fn b76_identical_names_are_kept_apart_and_another_phone_id_gets_nothing() {
        let mut s = TrustStore::in_memory(FP);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        s.offer(PID_B, "B", "iPhone", &key('b')).unwrap();
        s.approve(PID_A).unwrap();
        s.approve(PID_B).unwrap();
        assert_eq!(s.key_for("A"), Some(key('a')));
        assert_eq!(s.key_for("B"), Some(key('b')));
        assert_eq!(s.key_for("C"), None);
        s.revoke(PID_A).unwrap();
        assert_eq!(s.key_for("A"), None);
        assert!(!s.key_in_use(&key('a')));
        // B is untouched.
        assert_eq!(s.key_for("B"), Some(key('b')));
        assert!(s.key_in_use(&key('b')));
    }

    #[test]
    fn b76_decline_and_revoke_never_pair_again_from_old_requests() {
        let mut s = TrustStore::in_memory(FP);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        s.decline(PID_A).unwrap();
        assert!(s.list().is_empty());
        assert_eq!(s.offer(PID_A, "A", "iPhone", &key('a')), Err(TrustError::Refused));
        assert_eq!(s.offer(PID_A2, "A", "iPhone", &key('a')), Err(TrustError::Refused));
        assert_eq!(s.status(PID_A, &key('a')), PeerView::Revoked);

        // Approved, then revoked here: the iPhone is told once, with its key as proof.
        s.offer(PID_A2, "A", "iPhone", &key('c')).unwrap();
        s.approve(PID_A2).unwrap();
        s.revoke(PID_A2).unwrap();
        assert_eq!(s.turned_away("A"), Some("check"));
        let row = &s.list()[0];
        assert_eq!((row.state, row.revoked_by, row.peer_confirmed), (PairState::Revoked, Some(RevokedBy::ThisPc), false));
        assert_eq!(s.offer(PID_A2, "A", "iPhone", &key('c')), Err(TrustError::Refused));
        assert_eq!(s.status(PID_A2, &key('c')), PeerView::Revoked);
        assert!(s.list()[0].peer_confirmed);
        assert_eq!(s.turned_away("A"), None);
        // The key is gone now; the pairing is still known as revoked.
        assert_eq!(s.status(PID_A2, &key('c')), PeerView::Revoked);
        // An approved pairing must be revoked before it can be forgotten.
        s.offer("pair-a-000000000000000000000003", "A", "iPhone", &key('d')).unwrap();
        s.approve("pair-a-000000000000000000000003").unwrap();
        assert_eq!(s.forget("pair-a-000000000000000000000003"), Err(TrustError::Invalid));
        s.forget(PID_A2).unwrap();
        assert_eq!(s.offer(PID_A2, "A", "iPhone", &key('c')), Err(TrustError::Refused));
    }

    #[test]
    fn b76_the_iphone_revokes_with_proof_and_a_turned_down_key_ends_the_pairing() {
        let mut s = TrustStore::in_memory(FP);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        s.approve(PID_A).unwrap();
        assert!(!s.phone_revoked(PID_A, &key('z')));
        assert_eq!(s.key_for("A"), Some(key('a')));
        assert!(s.phone_revoked(PID_A, &key('a')));
        assert_eq!(s.key_for("A"), None);
        let row = &s.list()[0];
        assert_eq!((row.state, row.revoked_by, row.peer_confirmed), (PairState::Revoked, Some(RevokedBy::Phone), true));

        s.offer(PID_B, "B", "iPhone", &key('b')).unwrap();
        s.approve(PID_B).unwrap();
        assert!(!s.turned_down(&key('q')));
        assert!(s.turned_down(&key('b')));
        assert_eq!(s.key_for("B"), None);
    }

    #[test]
    fn b76_a_new_pairing_is_safe_from_a_late_revocation_of_the_old_one() {
        let mut s = TrustStore::in_memory(FP);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        s.approve(PID_A).unwrap();
        s.offer(PID_A2, "A", "iPhone", &key('c')).unwrap();
        // The old pairing keeps working until the new one is approved.
        assert_eq!(s.key_for("A"), Some(key('a')));
        s.approve(PID_A2).unwrap();
        assert_eq!(s.key_for("A"), Some(key('c')));
        // A delayed revocation of the old pairing, even with its real key, changes nothing now.
        assert!(!s.phone_revoked(PID_A, &key('a')));
        assert_eq!(s.key_for("A"), Some(key('c')));
        assert_eq!(s.offer(PID_A, "A", "iPhone", &key('a')), Err(TrustError::Refused));
    }

    /// Build 76 review (B76-11): a newer request waiting for Approve doesn't hide a Disconnect or a revocation
    /// of the iPhone's earlier pairing; once the new pairing is approved, it decides.
    #[test]
    fn b76_11_a_new_request_doesnt_hide_a_disconnect_or_a_revocation() {
        let mut s = TrustStore::in_memory(FP);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        s.approve(PID_A).unwrap();
        assert_eq!(s.owner_of_key(&key('a')).as_deref(), Some("A"));
        assert_eq!(s.owner_of_key(&key('z')), None);
        s.set_paused(PID_A, true).unwrap();
        s.offer(PID_A2, "A", "iPhone", &key('c')).unwrap();
        assert_eq!(s.turned_away("A"), Some("paused"));
        s.revoke(PID_A).unwrap();
        assert_eq!(s.turned_away("A"), Some("check"));
        s.approve(PID_A2).unwrap();
        assert_eq!(s.turned_away("A"), None);
    }

    #[test]
    fn b76_disconnect_keeps_the_pairing_and_stops_using_it() {
        let mut s = TrustStore::in_memory(FP);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        s.approve(PID_A).unwrap();
        s.set_paused(PID_A, true).unwrap();
        assert_eq!(s.key_for("A"), None);
        assert!(!s.key_in_use(&key('a')));
        assert_eq!(s.turned_away("A"), Some("paused"));
        assert_eq!(s.status(PID_A, &key('a')), PeerView::Approved { paused: true });
        s.set_paused(PID_A, false).unwrap();
        assert_eq!(s.key_for("A"), Some(key('a')));
        assert_eq!(s.turned_away("A"), None);
    }

    #[test]
    fn b76_keys_are_saved_protected_and_revocation_survives_a_restart() {
        let dir = temp_dir("restart");
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = store(&dir, &fail);
        s.offer(PID_A, "A", "iPhone A", &key('a')).unwrap();
        s.approve(PID_A).unwrap();
        s.offer(PID_B, "B", "iPhone B", &key('b')).unwrap();
        s.approve(PID_B).unwrap();
        s.revoke(PID_A).unwrap();
        let text = std::fs::read_to_string(dir.join(FILE_NAME)).unwrap();
        // The public list never holds a key in plain text.
        assert!(!text.contains(&key('a')) && !text.contains(&key('b')), "{text}");

        let mut again = store(&dir, &fail);
        assert_eq!(again.key_for("A"), None);
        assert_eq!(again.key_for("B"), Some(key('b')));
        assert_eq!(again.offer(PID_A, "A", "iPhone A", &key('a')), Err(TrustError::Refused));
        // The iPhone is still told after the restart.
        assert_eq!(again.status(PID_A, &key('a')), PeerView::Revoked);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn b76_fail_closed_when_keys_cant_be_protected_or_read() {
        let dir = temp_dir("failclosed");
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = store(&dir, &fail);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        s.approve(PID_A).unwrap();
        s.offer(PID_B, "B", "iPhone", &key('b')).unwrap();
        // Windows can't protect the keys: the approval is undone, nothing is trusted.
        fail.store(true, Ordering::SeqCst);
        assert_eq!(s.approve(PID_B), Err(TrustError::NotSaved));
        assert_eq!(s.key_for("B"), None);
        assert_eq!(s.list().iter().find(|d| d.pairing_id == PID_B).unwrap().state, PairState::Pending);
        // A revocation holds at once even when it can't be saved.
        assert_eq!(s.revoke(PID_A), Err(TrustError::HeldNotSaved));
        assert_eq!(s.key_for("A"), None);
        // Keys that can't be read back (another Windows account) are never used.
        fail.store(false, Ordering::SeqCst);
        let mut fresh = store(&dir, &Arc::new(AtomicBool::new(false)));
        fresh.offer("pair-c-000000000000000000000001", "C", "iPhone", &key('c')).unwrap();
        fresh.approve("pair-c-000000000000000000000001").unwrap();
        let locked = store(&dir, &Arc::new(AtomicBool::new(true)));
        assert_eq!(locked.key_for("C"), None);
        assert!(locked.notice.is_some());
        assert_eq!(locked.list().iter().find(|d| d.phone_id == "C").unwrap().state, PairState::Legacy);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn b76_17_keys_windows_cant_read_now_are_never_wiped_by_the_next_save() {
        let dir = temp_dir("heldkeys");
        let ok = Arc::new(AtomicBool::new(false));
        let mut s = store(&dir, &ok);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        s.approve(PID_A).unwrap();
        // A start where Windows can't read the keys: fail closed, and any save keeps the blob.
        let locked = store(&dir, &Arc::new(AtomicBool::new(true)));
        assert_eq!(locked.key_for("A"), None);
        assert_eq!(locked.list()[0].state, PairState::Legacy);
        locked.save().unwrap();
        let text = std::fs::read_to_string(dir.join(FILE_NAME)).unwrap();
        assert!(text.contains("secrets_held"), "{text}");
        // Windows reads them again on the next start: the pairing works as before.
        let back = store(&dir, &ok);
        assert_eq!(back.key_for("A"), Some(key('a')));
        assert!(back.notice.is_none());
        // Revoking the unread entry ends it for good, and the held blob goes once nothing waits for it.
        let mut locked = store(&dir, &Arc::new(AtomicBool::new(true)));
        assert_eq!(locked.revoke(PID_A), Ok(()));
        let text = std::fs::read_to_string(dir.join(FILE_NAME)).unwrap();
        assert!(!text.contains("secrets_held"), "{text}");
        let after = store(&dir, &ok);
        assert_eq!(after.key_for("A"), None);
        assert_eq!(after.list()[0].state, PairState::Revoked);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn b76_17_short_id_matches_the_iphone() {
        assert_eq!(short_id("3f2a9c01-0000-4000-8000-000000000000"), "3F2A");
        assert_eq!(short_id("AB:12:CD:34"), "AB12");
        assert_eq!(short_id(""), "");
    }

    #[test]
    fn b76_17_a_revoke_that_couldnt_be_saved_says_it_holds_for_now() {
        assert!(TrustError::HeldNotSaved.message().starts_with("Done for now"));
        assert!(!TrustError::HeldNotSaved.message().contains("nothing was changed"));
    }

    #[test]
    fn b76_build75_keys_become_awaiting_confirmation_and_never_reenroll() {
        let dir = temp_dir("legacy");
        let old = key('o');
        std::fs::write(
            dir.join(LEGACY_FILE_NAME),
            json!({"phones":[{"id":"A","name":"iPhone A","key":old}]}).to_string(),
        )
        .unwrap();
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = store(&dir, &fail);
        let rows = s.list();
        assert_eq!(rows.len(), 1);
        assert_eq!((rows[0].state, rows[0].name.as_str()), (PairState::Legacy, "iPhone A"));
        assert_eq!(s.key_for("A"), None);
        // The plain-text file is gone, and its key can't pair again.
        assert!(!dir.join(LEGACY_FILE_NAME).exists());
        assert!(!std::fs::read_to_string(dir.join(FILE_NAME)).unwrap().contains(&old));
        assert_eq!(s.offer(PID_A, "A", "iPhone A", &old), Err(TrustError::Refused));
        // A new request with a new key pairs normally and replaces the legacy entry.
        s.offer(PID_A, "A", "iPhone A", &key('n')).unwrap();
        s.approve(PID_A).unwrap();
        assert_eq!(s.list().len(), 1);
        assert_eq!(s.key_for("A"), Some(key('n')));
        // Loading again doesn't bring the legacy entry back.
        let again = store(&dir, &fail);
        assert_eq!(again.list().len(), 1);
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn b76_requests_are_bounded() {
        let mut s = TrustStore::in_memory(FP);
        for n in 0..(MAX_PENDING + 3) {
            s.offer(&format!("pair-x-{n:024}"), &format!("P{n}"), "iPhone", &format!("{}{n:03}", "k".repeat(40))).unwrap();
        }
        assert_eq!(s.list().iter().filter(|d| d.state == PairState::Pending).count(), MAX_PENDING);
        // A newer request from the same iPhone replaces its older one.
        s.offer("pair-y-000000000000000000000001", "Q", "iPhone", &key('1')).unwrap();
        s.offer("pair-y-000000000000000000000002", "Q", "iPhone", &key('2')).unwrap();
        assert_eq!(s.list().iter().filter(|d| d.phone_id == "Q").count(), 1);
    }

    /// Build 76 review (B76-03): each approved pairing has its own share grant, kept protected across a
    /// restart, never in the public list, and gone with Revoke; a paused pairing's grant stops working.
    #[test]
    fn b76_03_share_grants_are_per_pairing_saved_and_end_with_revoke() {
        let dir = temp_dir("grants");
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = store(&dir, &fail);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        assert_eq!(s.share_grant(PID_A, &key('a')), None, "no grant before Approve");
        s.approve(PID_A).unwrap();
        s.offer(PID_B, "B", "iPhone", &key('b')).unwrap();
        s.approve(PID_B).unwrap();
        let ga = s.share_grant(PID_A, &key('a')).unwrap();
        let gb = s.share_grant(PID_B, &key('b')).unwrap();
        assert_ne!(ga, gb);
        assert_eq!(s.share_grant(PID_A, &key('b')), None, "the key is the proof");
        assert_eq!(s.share_grant(PID_A, &key('a')).as_deref(), Some(ga.as_str()), "the same grant each time");
        assert_eq!(s.grant_owner(&ga).map(|o| o.phone_id), Some("A".to_string()));
        assert!(s.approved_phone("A") && !s.phone_shut_out("A"));
        let text = std::fs::read_to_string(dir.join(FILE_NAME)).unwrap();
        assert!(!text.contains(&ga) && !text.contains(&gb), "{text}");

        let mut again = store(&dir, &fail);
        assert_eq!(again.share_grant(PID_A, &key('a')).as_deref(), Some(ga.as_str()), "kept across a restart");
        again.set_paused(PID_B, true).unwrap();
        assert!(again.grant_owner(&gb).is_none() && !again.grant_live(PID_B, &gb));
        assert!(again.phone_shut_out("B"));
        again.set_paused(PID_B, false).unwrap();
        assert!(again.grant_live(PID_B, &gb));
        again.revoke(PID_A).unwrap();
        assert!(again.grant_owner(&ga).is_none() && !again.grant_live(PID_A, &ga));
        assert!(again.phone_shut_out("A") && !again.approved_phone("A"));
        let third = store(&dir, &fail);
        assert!(third.grant_owner(&ga).is_none(), "revoked stays revoked after a restart");
        assert!(third.grant_live(PID_B, &gb));
        assert!(clean_grant(&ga).is_some() && clean_grant("not-a-grant").is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    fn saved(dir: &Path) -> Value {
        serde_json::from_slice(&std::fs::read(dir.join(FILE_NAME)).unwrap()).unwrap()
    }

    fn write(dir: &Path, v: &Value) {
        std::fs::write(dir.join(FILE_NAME), v.to_string()).unwrap();
    }

    fn row<'a>(v: &'a Value, pairing: &str) -> &'a Value {
        v["devices"].as_array().unwrap().iter().find(|d| d["pairing_id"] == pairing).unwrap()
    }

    fn row_mut<'a>(v: &'a mut Value, pairing: &str) -> &'a mut Value {
        v["devices"].as_array_mut().unwrap().iter_mut().find(|d| d["pairing_id"] == pairing).unwrap()
    }

    /// What Build 83 writes: only the fields that it knows.
    fn saved_by_build_83(v: &Value) -> Value {
        let keep = |v: &Value, known: &[&str]| -> Value {
            Value::Object(v.as_object().unwrap().iter().filter(|(k, _)| known.contains(&k.as_str())).map(|(k, v)| (k.clone(), v.clone())).collect())
        };
        let mut out = keep(v, &["version", "devices", "tombstones", "secrets", "secrets_held"]);
        for d in out["devices"].as_array_mut().unwrap() {
            *d = keep(d, &["pairing_id", "phone_id", "name", "state", "revoked_by", "peer_confirmed", "paused"]);
        }
        out
    }

    fn paired(dir: &Path, fail: &Arc<AtomicBool>) -> TrustStore {
        let mut s = store(dir, fail);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        s.approve(PID_A).unwrap();
        s.offer(PID_B, "B", "iPhone", &key('b')).unwrap();
        s.approve(PID_B).unwrap();
        s
    }

    fn place(folder: Option<&str>, level: Level) -> crate::rules::Place { crate::rules::Place { folder: folder.map(str::to_string), level } }

    /// What Build 86 writes after it has read this file: it keeps the fields of a device that it doesn't know.
    fn saved_by_build_86(v: &Value, press: Option<(&str, bool)>) -> Value {
        let mut out = v.clone();
        if let Some((pairing, paused)) = press { row_mut(&mut out, pairing)["paused"] = json!(paused); }
        out
    }

    /// Build 87: the saved file goes from 86 to 87, back and forth again. Nobody has more at any time than was chosen.
    #[test]
    fn b87_the_saved_rules_from_86_to_87_and_back() {
        let whole = if cfg!(windows) { r"C:\Work" } else { "/Work" };
        let dir = temp_dir("rules");
        let fail = Arc::new(AtomicBool::new(false));
        // 86: two trusted devices, without rules.
        let mut s = paired(&dir, &fail);
        assert!(row(&saved(&dir), PID_A).get("rules").is_none(), "the file of a device without rules is as before");
        let (ga, gb) = (s.share_grant(PID_A, &key('a')).unwrap(), s.share_grant(PID_B, &key('b')).unwrap());
        // 87: they keep what they had. A gets less, B keeps all and gets a folder more.
        assert_eq!(s.rules_of(PID_A, &ga), Some(Rules::default()));
        s.set_rules(PID_A, Rules { places: vec![place(None, Level::Look), place(Some(whole), Level::Add)], outside: true }, &dir).unwrap();
        s.set_rules(PID_B, Rules { places: vec![place(None, Level::All), place(Some(whole), Level::All)], outside: false }, &dir).unwrap();
        let file = saved(&dir);
        // For 86 A is disconnected: that one would open the shared folder with everything. B has no less there than here.
        assert_eq!((&row(&file, PID_A)["paused"], &row(&file, PID_B)["paused"]), (&json!(true), &json!(false)));
        // Back in 86, it is saved there, and forth again.
        write(&dir, &saved_by_build_86(&file, None));
        let s = store(&dir, &fail);
        assert!(s.grant_live(PID_A, &ga) && !s.list().iter().any(|d| d.paused), "nobody pressed Disconnect");
        assert_eq!(s.rules_of(PID_A, &ga).unwrap().places[0].level, Level::Look);
        assert_eq!(s.rules_of(PID_B, &gb).unwrap().places.len(), 2);
        // Disconnect here, then 86, then 87: still disconnected. Without its grant no rules come out.
        let mut s = s;
        s.set_paused(PID_A, true).unwrap();
        write(&dir, &saved_by_build_86(&saved(&dir), None));
        let mut s = store(&dir, &fail);
        assert!(!s.grant_live(PID_A, &ga) && s.rules_of(PID_A, &ga).is_none());
        // Connect pressed in 86 counts there for 86, and here it is connected with its own rules.
        write(&dir, &saved_by_build_86(&saved(&dir), Some((PID_A, false))));
        s = store(&dir, &fail);
        assert!(s.grant_live(PID_A, &ga));
        assert_eq!(s.rules_of(PID_A, &ga).unwrap().places[0].level, Level::Look);
        // B is disconnected in 86.
        write(&dir, &saved_by_build_86(&saved(&dir), Some((PID_B, true))));
        s = store(&dir, &fail);
        assert!(!s.grant_live(PID_B, &gb));
        // Rules that can't be read open nothing, and they don't become "everything" the next time it is saved.
        let mut broken = saved(&dir);
        row_mut(&mut broken, PID_A)["rules"] = json!({ "places": "all", "paused": false });
        write(&dir, &broken);
        s = store(&dir, &fail);
        assert!(s.rules_of(PID_A, &ga).unwrap().places.is_empty());
        s.set_paused(PID_B, true).unwrap();
        assert!(store(&dir, &fail).rules_of(PID_A, &ga).unwrap().places.is_empty());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Build 87: less counts at once, also when it can't be saved. More counts only when it is saved. A new pairing has what was chosen for it.
    #[test]
    fn b87_less_counts_at_once_and_more_when_it_is_saved() {
        let dir = temp_dir("narrow");
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = store(&dir, &fail);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        assert_eq!(s.set_rules(PID_A, Rules::shared(Level::Look), &dir), Err(TrustError::Invalid), "only an approved pairing");
        s.approve_with(PID_A, Level::Look).unwrap();
        let grant = s.share_grant(PID_A, &key('a')).unwrap();
        let now = |s: &TrustStore| s.rules_of(PID_A, &grant).unwrap();
        assert_eq!(now(&s), Rules::shared(Level::Look));
        fail.store(true, Ordering::SeqCst);
        assert_eq!(s.set_rules(PID_A, Rules::shared(Level::All), &dir), Err(TrustError::NotSaved));
        assert_eq!(now(&s), Rules::shared(Level::Look));
        fail.store(false, Ordering::SeqCst);
        s.set_rules(PID_A, Rules { outside: true, ..Rules::shared(Level::All) }, &dir).unwrap();
        fail.store(true, Ordering::SeqCst);
        for less in [Rules::shared(Level::All), Rules::shared(Level::Add), Rules { places: vec![], outside: false }] {
            assert!(matches!(s.set_rules(PID_A, less.clone(), &dir), Err(TrustError::HeldNotSaved)), "{less:?}");
            assert_eq!(now(&s), less);
        }
        fail.store(false, Ordering::SeqCst);
        // Paired once more: what the older pairing had doesn't come along.
        s.set_rules(PID_A, Rules::default(), &dir).unwrap();
        s.offer(PID_B, "A", "iPhone", &key('b')).unwrap();
        s.approve_with(PID_B, Level::Add).unwrap();
        let grant = s.share_grant(PID_B, &key('b')).unwrap();
        assert_eq!(s.rules_of(PID_B, &grant), Some(Rules::shared(Level::Add)));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Build 84: both words begin as no for every iPhone. A yes counts only when it is saved, a no at once.
    #[test]
    fn b84_a_yes_counts_when_it_is_saved_and_a_no_at_once() {
        let dir = temp_dir("words");
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = store(&dir, &fail);
        s.offer(PID_A, "A", "iPhone", &key('a')).unwrap();
        assert_eq!(s.allow(PID_A, Word::Clipboard), Err(TrustError::Invalid), "only an approved pairing");
        s.approve(PID_A).unwrap();
        let grant = s.share_grant(PID_A, &key('a')).unwrap();
        assert!(s.list()[0].allow.is_empty() && !s.word_live(PID_A, &grant, Word::Clipboard));
        assert!(row(&saved(&dir), PID_A).get("allow").is_none(), "missing while it is empty");
        assert_eq!(s.allow("pair-x-000000000000000000000001", Word::Away), Err(TrustError::Unknown));

        // A yes that can't be saved is none.
        fail.store(true, Ordering::SeqCst);
        assert_eq!(s.allow(PID_A, Word::Clipboard), Err(TrustError::NotSaved));
        assert!(!s.word_live(PID_A, &grant, Word::Clipboard));
        fail.store(false, Ordering::SeqCst);
        s.allow(PID_A, Word::Clipboard).unwrap();
        s.allow(PID_A, Word::Clipboard).unwrap();
        assert_eq!(row(&saved(&dir), PID_A)["allow"], json!(["clipboard"]));
        assert_eq!(saved(&dir)["version"], 1);
        assert!(s.word_live(PID_A, &grant, Word::Clipboard) && !s.word_live(PID_A, &grant, Word::Away));
        assert!(!s.word_live(PID_A, "another grant", Word::Clipboard) && !s.word_live(PID_B, &grant, Word::Clipboard));
        // Kept across a restart. While it is disconnected no word counts.
        let mut s = store(&dir, &fail);
        assert_eq!(s.list()[0].allow, [Word::Clipboard]);
        s.set_paused(PID_A, true).unwrap();
        assert!(!s.word_live(PID_A, &grant, Word::Clipboard));
        s.set_paused(PID_A, false).unwrap();
        assert!(s.word_live(PID_A, &grant, Word::Clipboard));
        // A no that can't be saved holds, and says so.
        s.allow(PID_A, Word::Away).unwrap();
        fail.store(true, Ordering::SeqCst);
        assert_eq!(s.deny(PID_A, Word::Clipboard), Err(TrustError::HeldNotSaved));
        assert!(!s.word_live(PID_A, &grant, Word::Clipboard) && s.word_live(PID_A, &grant, Word::Away));
        // A yes that fails afterwards doesn't bring it back.
        assert_eq!(s.allow(PID_A, Word::Clipboard), Err(TrustError::NotSaved));
        assert!(!s.word_live(PID_A, &grant, Word::Clipboard));
        fail.store(false, Ordering::SeqCst);
        s.deny(PID_A, Word::Clipboard).unwrap();
        assert_eq!(row(&saved(&dir), PID_A)["allow"], json!(["away"]));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Build 84: what this version doesn't know is saved again as it is, and has no effect.
    #[test]
    fn b84_unknown_words_and_fields_are_kept() {
        let dir = temp_dir("unknown");
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = paired(&dir, &fail);
        s.allow(PID_A, Word::Clipboard).unwrap();
        let ga = s.share_grant(PID_A, &key('a')).unwrap();
        let mut v = saved(&dir);
        v["later"] = json!({"a": [1, 2]});
        row_mut(&mut v, PID_A)["allow"] = json!(["camera", "clipboard", {"word": "away", "until": 5}]);
        row_mut(&mut v, PID_A)["away"] = json!({"cert": "AB:CD"});
        write(&dir, &v);

        let mut s = store(&dir, &fail);
        assert_eq!(s.list()[0].allow, [Word::Clipboard]);
        assert!(!s.word_live(PID_A, &ga, Word::Away), "no effect");
        s.allow(PID_B, Word::Away).unwrap();
        s.deny(PID_A, Word::Clipboard).unwrap();
        let now = saved(&dir);
        assert_eq!(now["later"], json!({"a": [1, 2]}));
        assert_eq!(row(&now, PID_A)["allow"], json!(["camera", {"word": "away", "until": 5}]));
        assert_eq!(row(&now, PID_A)["away"], json!({"cert": "AB:CD"}));
        assert_eq!(row(&now, PID_B)["allow"], json!(["away"]));
        // Its own fields win over anything with their name, and an odd list is no list.
        let mut v = now;
        row_mut(&mut v, PID_B)["allow"] = json!("away");
        write(&dir, &v);
        let s = store(&dir, &fail);
        assert!(s.list().iter().all(|d| d.allow.is_empty()));
        s.save().unwrap();
        assert!(row(&saved(&dir), PID_B).get("allow").is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Build 86: a key for the way in from outside counts only once it is saved, and ends with the word and with the pairing.
    #[test]
    fn b86_keys_for_the_way_in_from_outside_are_saved_or_nothing_changes() {
        let dir = temp_dir("awaykeys");
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = paired(&dir, &fail);
        let (one, two) = (b"certificate one".to_vec(), b"certificate two".to_vec());
        let (h1, h2) = (certificate_hash(&one), certificate_hash(&two));
        // Nothing can be saved: nobody is let in, not even until the next restart.
        let real = s.path.replace(dir.join("no/such\0folder"));
        assert!(s.away_allow(PID_A, "n1", one.clone(), 1000).is_err());
        assert!(s.away_owner(&h1, 1000).is_none() && !s.list()[0].away_key && !s.list()[0].may(Word::Away));
        s.path = real;
        s.away_allow(PID_A, "n1", one.clone(), 1000).unwrap();
        assert!(s.away_done(PID_A, "n1").unwrap());
        s.away_allow(PID_A, "n2", two.clone(), 2000).unwrap();
        // After a restart both work until the change is finished, or for 10 minutes.
        let mut s = store(&dir, &fail);
        assert_eq!((s.away_owner(&h1, 2599).as_deref(), s.away_owner(&h2, 2599).as_deref()), (Some(PID_A), Some(PID_A)));
        assert_eq!((s.away_owner(&h1, 2600), s.away_owner(&h2, 99_999).as_deref()), (None, Some(PID_A)));
        assert_eq!(s.away_certificate(PID_A, "n2"), Some(two.clone()));
        assert_eq!((s.away_certificate(PID_A, "n1"), s.away_certificate(PID_B, "n2")), (Some(Vec::new()), None), "finished, and nothing");
        assert!(s.away_owner("", 0).is_none() && s.away_owner(&certificate_hash(b"x"), 0).is_none());
        // Disconnected here: closed, and as before after "Connect".
        s.set_paused(PID_A, true).unwrap();
        assert!(s.away_owner(&h2, 2100).is_none());
        s.set_paused(PID_A, false).unwrap();
        assert!(s.away_owner(&h2, 2100).is_some());
        // The word goes, and all keys with it. The word alone brings none back.
        s.deny(PID_A, Word::Away).unwrap();
        s.allow(PID_A, Word::Away).unwrap();
        assert!(s.away_owner(&h1, 2100).is_none() && s.away_owner(&h2, 2100).is_none() && row(&saved(&dir), PID_A).get("away_keys").is_none());
        // The pairing ends, here or on the iPhone.
        s.away_allow(PID_A, "n3", one.clone(), 3000).unwrap();
        s.away_allow(PID_B, "n4", two.clone(), 3000).unwrap();
        s.revoke(PID_A).unwrap();
        s.phone_revoked(PID_B, &key('b'));
        for s in [&s, &store(&dir, &fail)] { assert!(s.away_owner(&h1, 3000).is_none() && s.away_owner(&h2, 3000).is_none()); }
        assert_eq!(s.away_allow(PID_A, "n5", one, 3000), Err(TrustError::Invalid));
        assert!(!std::fs::read_to_string(dir.join(FILE_NAME)).unwrap().contains("away_keys"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Build 87: "Change files from outside too" ends with the way from outside. Set up again, that way begins without it.
    #[test]
    fn b87_a_new_way_from_outside_begins_without_changes() {
        let dir = temp_dir("awayagain");
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = paired(&dir, &fail);
        let rules = |s: &TrustStore| s.list().into_iter().find(|d| d.pairing_id == PID_A).unwrap().rules;
        let set_up = |s: &mut TrustStore, n: &str| { s.away_allow(PID_A, n, n.as_bytes().to_vec(), 1000).unwrap(); assert!(s.away_done(PID_A, n).unwrap()); };
        let on = |places| Rules { outside: true, ..Rules::shared(places) };
        for (round, level) in [Level::All, Level::Add].into_iter().enumerate() {
            set_up(&mut s, &format!("one {round}"));
            s.set_rules(PID_A, on(level), &dir).unwrap();
            // Another key in the place of this one: Away was never off, so the switch stays.
            set_up(&mut s, &format!("two {round}"));
            assert_eq!(rules(&s), on(level));
            // Turned off. It holds at once, also when it can't be saved, and the places stay as they are.
            fail.store(round == 1, Ordering::SeqCst);
            assert_eq!(s.deny(PID_A, Word::Away).is_err(), round == 1);
            fail.store(false, Ordering::SeqCst);
            assert_eq!(rules(&s), Rules::shared(level));
            set_up(&mut s, &format!("three {round}"));
            assert_eq!(rules(&s), Rules::shared(level));
            assert_eq!(store(&dir, &fail).list().into_iter().find(|d| d.pairing_id == PID_A).unwrap().rules, Rules::shared(level));
            s.deny(PID_A, Word::Away).unwrap();
        }
        // The first Build 87 has saved "on" for a device whose Away was turned off. With Away again it is off.
        s.set_rules(PID_A, on(Level::All), &dir).unwrap();
        let mut s = store(&dir, &fail);
        assert!(rules(&s).outside);
        set_up(&mut s, "four");
        assert_eq!(rules(&s), Rules::default());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Build 87: a place with less goes, and the one that lies in it would have more then. That gives something, so it counts only once it is saved.
    #[test]
    fn b87_taking_a_place_away_gives_nothing_that_is_not_saved() {
        let dir = std::fs::canonicalize(temp_dir("overlap")).unwrap();
        let (shared, inside) = (dir.join("Work"), dir.join("Work/Plans"));
        std::fs::create_dir_all(&inside).unwrap();
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = paired(&dir, &fail);
        let folder = |p: &Path, level| crate::rules::Place { folder: Some(p.to_str().unwrap().into()), level };
        let both = Rules { places: vec![crate::rules::Place { folder: None, level: Level::Look }, folder(&inside, Level::All)], outside: false };
        let alone = Rules { places: vec![folder(&inside, Level::All)], outside: false };
        let id = alone.places[0].id();
        s.set_rules(PID_A, both.clone(), &shared).unwrap();
        let rules = |s: &TrustStore| s.list().into_iter().find(|d| d.pairing_id == PID_A).unwrap().rules;
        assert_eq!(rules(&s).at_home(&id, &shared), Level::Look);
        fail.store(true, Ordering::SeqCst);
        assert_eq!(s.set_rules(PID_A, alone.clone(), &shared), Err(TrustError::NotSaved));
        assert_eq!((rules(&s), rules(&s).at_home(&id, &shared)), (both.clone(), Level::Look));
        // Where nothing lies in each other it only takes away, and holds at once.
        assert_eq!(s.set_rules(PID_A, alone.clone(), &dir.join("Elsewhere")), Err(TrustError::HeldNotSaved));
        assert_eq!(rules(&s), alone);
        fail.store(false, Ordering::SeqCst);
        s.set_rules(PID_A, both, &shared).unwrap();
        s.set_rules(PID_A, alone, &shared).unwrap();
        assert_eq!(rules(&s).at_home(&id, &shared), Level::All);
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Build 84 → 83 → 84: if 83 has saved in between, the words are off until a new yes. If not, nothing has changed.
    #[test]
    fn b84_back_to_build_83_and_forth() {
        for saved_in_83 in [false, true] {
            let dir = temp_dir(if saved_in_83 { "to83saved" } else { "to83" });
            let fail = Arc::new(AtomicBool::new(false));
            let mut s = paired(&dir, &fail);
            s.allow(PID_A, Word::Clipboard).unwrap();
            let mut v = saved(&dir);
            v["later"] = json!(true);
            row_mut(&mut v, PID_A)["allow"] = json!(["clipboard", "camera"]);
            row_mut(&mut v, PID_A)["away"] = json!({"n": 1});
            write(&dir, &v);
            if saved_in_83 {
                write(&dir, &saved_by_build_83(&v));
            }
            let mut back = store(&dir, &fail);
            assert_eq!(back.key_for("A"), Some(key('a')), "the pairing itself is the same");
            assert_eq!(back.key_for("B"), Some(key('b')));
            assert_eq!(back.list()[0].allow, if saved_in_83 { vec![] } else { vec![Word::Clipboard] });
            back.save().unwrap();
            assert_eq!(saved(&dir), if saved_in_83 { saved_by_build_83(&v) } else { v });
            if saved_in_83 {
                back.allow(PID_A, Word::Clipboard).unwrap();
                assert_eq!(back.list()[0].allow, [Word::Clipboard]);
            }
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    /// Build 84: an iPhone whose key Windows can't read at the moment keeps its words and what isn't known. None of it counts
    /// until the key is back.
    #[test]
    fn b84_an_unread_key_keeps_the_words() {
        let dir = temp_dir("unreadwords");
        let ok = Arc::new(AtomicBool::new(false));
        let mut s = paired(&dir, &ok);
        s.allow(PID_A, Word::Clipboard).unwrap();
        s.allow(PID_A, Word::Away).unwrap();
        let grant = s.share_grant(PID_A, &key('a')).unwrap();
        let mut v = saved(&dir);
        row_mut(&mut v, PID_A)["away"] = json!({"n": 1});
        write(&dir, &v);
        let mut locked = store(&dir, &Arc::new(AtomicBool::new(true)));
        assert!(locked.list().iter().all(|d| d.allow.is_empty()), "none counts now");
        assert_eq!(locked.allow(PID_A, Word::Clipboard), Err(TrustError::Invalid));
        // A no counts for it too.
        assert_eq!(locked.deny(PID_A, Word::Away), Ok(()));
        assert_eq!(row(&saved(&dir), PID_A)["allow"], json!(["clipboard"]));
        assert_eq!(row(&saved(&dir), PID_A)["away"], json!({"n": 1}));
        let back = store(&dir, &ok);
        assert!(back.word_live(PID_A, &grant, Word::Clipboard) && !back.word_live(PID_A, &grant, Word::Away));
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Build 84: the end of a pairing takes the words and everything unknown with it, from either side, and a new pairing
    /// of the same iPhone begins without any.
    #[test]
    fn b84_the_end_of_a_pairing_takes_its_words_with_it() {
        for ended_by in ["pc", "phone", "turned down", "new pairing"] {
            let dir = temp_dir(&format!("ends-{}", ended_by.replace(' ', "-")));
            let fail = Arc::new(AtomicBool::new(false));
            let mut s = paired(&dir, &fail);
            s.allow(PID_A, Word::Clipboard).unwrap();
            s.allow(PID_B, Word::Away).unwrap();
            let mut v = saved(&dir);
            row_mut(&mut v, PID_A)["away"] = json!({"n": 1});
            write(&dir, &v);
            let mut s = store(&dir, &fail);
            let grant = s.share_grant(PID_A, &key('a')).unwrap();
            assert!(s.word_live(PID_A, &grant, Word::Clipboard));
            match ended_by {
                "pc" => s.revoke(PID_A).unwrap(),
                "phone" => assert!(s.phone_revoked(PID_A, &key('a'))),
                "turned down" => assert!(s.turned_down(&key('a'))),
                _ => {}
            }
            if ended_by != "new pairing" {
                assert!(!s.word_live(PID_A, &grant, Word::Clipboard));
                let now = saved(&dir);
                assert!(row(&now, PID_A).get("allow").is_none() && row(&now, PID_A).get("away").is_none(), "{ended_by}: {now}");
                // Neither can be given to a pairing that has ended.
                assert_eq!(s.allow(PID_A, Word::Clipboard), Err(TrustError::Invalid));
            }
            s.offer(PID_A2, "A", "iPhone", &key('n')).unwrap();
            s.approve(PID_A2).unwrap();
            let grant = s.share_grant(PID_A2, &key('n')).unwrap();
            assert!(!s.word_live(PID_A2, &grant, Word::Clipboard));
            let now = saved(&dir);
            assert!(row(&now, PID_A2).get("allow").is_none() && row(&now, PID_A2).get("away").is_none());
            assert!(!now.to_string().contains(r#""n":1"#), "{ended_by}: {now}");
            assert_eq!(row(&now, PID_B)["allow"], json!(["away"]), "another iPhone keeps its own");
            let _ = std::fs::remove_dir_all(&dir);
        }
    }

    /// Build 84: an entry that is no approved pairing any more can't bring words back from the file.
    #[test]
    fn b84_words_in_an_ended_entry_are_dropped() {
        let dir = temp_dir("endedentry");
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = paired(&dir, &fail);
        s.revoke(PID_A).unwrap();
        let mut v = saved(&dir);
        row_mut(&mut v, PID_A)["allow"] = json!(["clipboard", "camera"]);
        row_mut(&mut v, PID_A)["away"] = json!({"n": 1});
        write(&dir, &v);
        let s = store(&dir, &fail);
        s.save().unwrap();
        assert!(row(&saved(&dir), PID_A).get("allow").is_none() && row(&saved(&dir), PID_A).get("away").is_none());
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// Build 85: the same hint as in the app (`CompanionPeer.foundHint`), whatever way the fingerprint is written.
    #[test]
    fn b85_the_hint_is_the_same_on_both_sides() {
        assert_eq!(found_hint("ABCD"), "7584b40d66ea300a");
        assert_eq!(found_hint("ab:cd"), "7584b40d66ea300a");
        assert_ne!(found_hint("ABCE"), "7584b40d66ea300a");
    }

    /// Build 85: what runs on a device is kept, a new system is no reason to refuse it, and one that was saved before is
    /// an iPhone.
    #[test]
    fn b85_the_trust_keeps_the_kind_and_the_system() {
        let dir = temp_dir("b85-system");
        let fail = Arc::new(AtomicBool::new(false));
        let mut s = store(&dir, &fail);
        s.offer_from("android", PID_A, "A", "Phone", &key('a')).unwrap();
        s.offer_from("something9", PID_B, "B", "Phone", &key('b')).unwrap();
        s.approve(PID_A).unwrap();
        s.approve(PID_B).unwrap();
        let mut v = saved(&dir);
        assert_eq!((row(&v, PID_A)["kind"].as_str(), row(&v, PID_A)["system"].as_str()), (Some("phone"), Some("android")));
        assert_eq!(store(&dir, &fail).list()[1].system, "something9");
        // As Build 84 saved it: without both.
        for d in v["devices"].as_array_mut().unwrap() {
            d.as_object_mut().unwrap().remove("kind");
            d.as_object_mut().unwrap().remove("system");
        }
        write(&dir, &v);
        let old = store(&dir, &fail).list();
        assert!(old.iter().all(|d| d.kind == "phone" && d.system == "ios" && d.state == PairState::Approved));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
