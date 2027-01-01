//! The Wi-Fi link to the iPhone ("Let my PC browse over Wi-Fi").
//!
//! NewExplorer's own server on the iPhone listens only on the iPhone's loopback, which the PC reaches
//! through the USB cable. Over Wi-Fi the iPhone dials out instead: it opens a few HTTPS connections
//! to this Companion (`POST /_nx/v1/phone-tunnel`, with the usual token, TLS pinned to this PC's
//! certificate) and leaves them waiting here. When the dashboard needs the iPhone, it takes one
//! waiting connection: the PC sends `G`, the iPhone connects to its own server and answers `K`, and
//! from then on the bytes pass through unchanged, exactly as they would over the cable.
//!
//! A TLS connection can't leave the thread that accepted it, so that thread keeps it and passes the
//! bytes to and from a local socket pair; the dashboard gets the other end as an ordinary stream.

use std::collections::HashMap;
use std::io::{self, Read, Write};
use std::net::{IpAddr, Shutdown, TcpListener, TcpStream};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, SyncSender};
use std::sync::{Arc, Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use crate::tls::Conn;
use crate::trust::{DeviceView, PeerView, TrustError, TrustStore, Word};

/// A waiting connection is closed after this long unused; the iPhone opens a fresh one.
pub(crate) const IDLE_LIMIT: Duration = Duration::from_secs(50);
/// How long the iPhone has to answer `G` with `K`.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(4);
/// An iPhone still counts as connected this long after its last connection closed, so the
/// dashboard doesn't flicker while it replaces one.
const PRESENT_GRACE: Duration = Duration::from_secs(12);
/// Build 85: the same while the cable is in too. The iPhone sends a new connection right after each one that was used, so this is plenty.
const LINKED_GRACE: Duration = Duration::from_secs(3);
/// Most waiting connections kept for one iPhone; extra ones are refused.
pub(crate) const MAX_IDLE_PER_PHONE: usize = 10;
/// When every waiting connection is in use, how long `open` waits for the iPhone to send a new
/// one before giving up, so a burst of requests (like a page of photo thumbnails) doesn't fail.
pub(crate) const OPEN_WAIT: Duration = Duration::from_secs(6);
/// Extra time `open` may spend trying waiting connections that turn out stale.
const STALE_ALLOWANCE: Duration = Duration::from_secs(6);
/// Build 63: this many waiting connections failing in a row means the iPhone can't answer right
/// now (asleep, or its server stopped) while it keeps sending new ones. Before, every request
/// retried them as fast as they came, hundreds a second, until the engine stopped.
const STALE_LIMIT: u32 = 3;
/// Build 63: how long requests fail at once after that, so the iPhone gets a moment to recover.
const COOL_DOWN: Duration = Duration::from_secs(2);
/// Build 63: a short pause before trying the next waiting connection.
const STALE_PAUSE: Duration = Duration::from_millis(150);

pub type SharedPhoneTunnels = Arc<PhoneTunnels>;

/// Who is on the other end of a tunnel, from the request's `X-NX-Phone-*` headers.
#[derive(Clone, Debug, Default)]
pub struct PhoneInfo {
    pub id: String,
    pub name: String,
    pub version: String,
    /// The iPhone's key for this PC ("Trust this PC", build 58), from `X-NX-Phone-Key`. The PC
    /// sends it to the iPhone in place of the pairing PIN.
    pub key: Option<String>,
    /// Build 85: what runs on it: "ios", later "android". An app before Build 85 doesn't say, and is an iPhone.
    pub system: String,
}

/// A key as the iPhone sends it: 32 to 128 letters, digits, `-` or `_`.
pub fn clean_key(raw: Option<&str>) -> Option<String> {
    let key = raw?.trim();
    let ok = (32..=128).contains(&key.len()) && key.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_');
    ok.then(|| key.to_string())
}

type Reply = SyncSender<Option<TcpStream>>;

struct Waiting {
    tunnel: u64,
    phone: String,
    ask: SyncSender<Reply>,
}

struct Phone {
    name: String,
    version: String,
    idle: usize,
    busy: usize,
    last_seen: Instant,
}

#[derive(Default)]
struct Inner {
    waiting: Vec<Waiting>,
    phones: HashMap<String, Phone>,
    next_tunnel: u64,
    /// Build 63: waiting connections that failed in a row, across all requests.
    stale_streak: u32,
    /// Build 63: after several failures in a row, requests fail at once until then.
    cool_until: Option<Instant>,
    /// Build 76 (NX076-09): waiting connections ended by a revocation or Disconnect, already
    /// taken off the counts.
    cut: Vec<u64>,
    /// Build 76 review (B76-11): connections passing bytes now, with the iPhone each one belongs to and
    /// this side's socket, so a revocation or Disconnect can end them mid-transfer.
    active: Vec<(u64, String, TcpStream)>,
    /// Build 76 review (B76-11): busy connections a revocation or Disconnect ended; their end doesn't
    /// count as the iPhone being seen.
    cut_busy: Vec<u64>,
}

/// Build 87: why the places of a device weren't changed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum RulesError { Place(crate::rules::NoPlace), Trust(TrustError) }

impl RulesError {
    pub fn words(self) -> &'static str {
        match self { RulesError::Place(no) => no.words(), RulesError::Trust(no) => no.message() }
    }
}

type OnCut = Box<dyn Fn(&str) + Send + Sync>;

#[derive(Default)]
pub struct PhoneTunnels {
    on_cut: Mutex<Option<OnCut>>,
    inner: Mutex<Inner>,
    /// Signalled whenever the iPhone sends a new waiting connection.
    arrived: Condvar,
    /// Devices on Wi-Fi that browsed this PC (NewExplorer's Browse PC), by address, with the time
    /// of their last request, so the dashboard can show that the iPhone is connected.
    visitors: Mutex<HashMap<IpAddr, Instant>>,
    /// Build 76 (NX076-09): the iPhones this PC trusts, approved on both sides.
    trust: Mutex<TrustStore>,
    /// Build 76 review (B76-03): the grant for one cable session of an iPhone that isn't paired, made
    /// only while the Companion window is unlocked with that iPhone's PIN. It works only over the cable
    /// and ends when the PIN is cleared, the iPhone leaves the cable or another one is plugged in.
    usb_session: Mutex<Option<UsbSession>>,
    /// Build 76 review (B76-03): the iPhone whose PIN the Companion window was unlocked with over the cable.
    usb_unlocked: Mutex<Option<String>>,
    /// Build 85: text from an iPhone that waits for Copy in the window. In memory only.
    clipboard: crate::clipboard::Kept,
}

#[derive(Clone, Debug, PartialEq)]
struct UsbSession {
    phone_id: String,
    grant: String,
}

/// How long after its last request a device still shows as browsing this PC over Wi-Fi.
/// NewExplorer sends a small request about every 15 seconds while it shows this PC, so this covers
/// two missed ones and the label goes away soon after the iPhone stops browsing or locks.
pub(crate) const VISITOR_GRACE: Duration = Duration::from_secs(40);

/// An iPhone that can be reached over Wi-Fi now.
#[derive(Clone, Debug, PartialEq)]
pub struct PresentPhone {
    /// Build 75 (NX075-03): the iPhone's own id (`X-NX-Phone-Id`), the same one it gives over the cable.
    pub id: String,
    pub name: String,
    pub version: String,
}

impl PhoneTunnels {
    pub fn new() -> SharedPhoneTunnels {
        Arc::new(Self::default())
    }

    /// Build 76 (NX076-09): keeps the trusted iPhones in `dir` from now on, starting with the ones
    /// saved there. `fingerprint` is this PC's certificate, for the matching code.
    pub fn use_trust_store(&self, dir: &std::path::Path, fingerprint: &str) {
        let store = TrustStore::load(dir, fingerprint, Box::new(crate::trust::SystemProtector));
        if let Some(notice) = store.notice {
            crate::nxlog::log(notice);
        }
        *self.trust() = store;
    }

    /// For tests: as `use_trust_store`, with a protection that every system has.
    #[cfg(test)]
    pub fn use_trust_with(&self, dir: &std::path::Path, protector: Box<dyn crate::trust::Protector>) {
        *self.trust() = TrustStore::load(dir, "", protector);
    }

    /// For tests: a store with a known certificate fingerprint, never saved.
    #[cfg(test)]
    pub fn use_trust_in_memory(&self, fingerprint: &str) {
        *self.trust() = TrustStore::in_memory(fingerprint);
    }

    fn trust(&self) -> std::sync::MutexGuard<'_, TrustStore> {
        self.trust.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// The iPhone asks to pair (`POST /_nx/v1/phone-key`). Kept as pending; nothing is trusted by it.
    pub fn offer_pairing(&self, pairing_id: &str, phone: &PhoneInfo) -> Result<PeerView, TrustError> {
        let key = phone.key.as_deref().ok_or(TrustError::Invalid)?;
        let out = self.trust().offer_from(&phone.system, pairing_id, &phone.id, &phone.name, key);
        if matches!(out, Ok(PeerView::Pending { .. })) {
            crate::nxlog::log("An iPhone asked to pair; waiting for approval in the Companion window");
        }
        out
    }

    /// What the iPhone is told about its own pairing, with its key as proof.
    pub fn pairing_status(&self, pairing_id: &str, key: &str) -> PeerView {
        self.trust().status(pairing_id, key)
    }

    /// The iPhone revoked its pairing (with its key as proof): its links here end now.
    pub fn phone_revoked(&self, pairing_id: &str, key: &str) -> bool {
        let phone = self.trust().phone_of(pairing_id);
        let done = self.trust().phone_revoked(pairing_id, key);
        if done {
            crate::nxlog::log("An iPhone revoked its trust in this PC");
            if let Some(phone) = phone {
                self.cut_phone(&phone);
            }
        }
        done
    }

    /// A change made in the Companion window: approve, decline, revoke, disconnect, connect or forget.
    pub fn change_trust(&self, action: &str, pairing_id: &str) -> Result<(), TrustError> {
        let phone = self.trust().phone_of(pairing_id).ok_or(TrustError::Unknown)?;
        let out = {
            let mut t = self.trust();
            match action {
                #[cfg(test)]
                "approve" => t.approve(pairing_id),
                "decline" => t.decline(pairing_id),
                "revoke" => t.revoke(pairing_id),
                "disconnect" => t.set_paused(pairing_id, true),
                "connect" => t.set_paused(pairing_id, false),
                "forget" => t.forget(pairing_id),
                _ => Err(TrustError::Invalid),
            }
        };
        // Revoking or disconnecting takes effect at once, even when it couldn't be saved.
        if matches!(action, "revoke" | "disconnect") {
            self.cut_phone(&phone);
        }
        crate::nxlog::log(&format!("Trusted devices: {action} {}", if out.is_ok() { "done" } else { "failed" }));
        out
    }

    /// Approve in the window. Build 87: with the level that was chosen there for the shared folder.
    pub fn approve(&self, pairing_id: &str, level: crate::rules::Level) -> Result<(), TrustError> {
        let out = self.trust().approve_with(pairing_id, level);
        crate::nxlog::log(&format!("Trusted devices: approve {}", if out.is_ok() { "done" } else { "failed" }));
        out
    }

    /// Build 84: `allow` or `deny` one word for one iPhone, only from the Companion window. Another word gets the
    /// answer for an unknown action.
    pub fn change_word(&self, action: &str, pairing_id: &str, word: &str) -> Result<(), TrustError> {
        let out = {
            let mut t = self.trust();
            t.phone_of(pairing_id).ok_or(TrustError::Unknown)?;
            match (action, Word::parse(word)) {
                ("allow", Some(word)) => t.allow(pairing_id, word),
                ("deny", Some(word)) => t.deny(pairing_id, word),
                _ => Err(TrustError::Invalid),
            }
        };
        // Build 85: without the word nothing of this iPhone's text stays, also when the change couldn't be saved.
        if action == "deny" && word == Word::Clipboard.word() {
            if let Some(phone) = self.phone_of_pairing(pairing_id) { self.clipboard().forget(&phone); }
        }
        crate::nxlog::log(&format!("Trusted devices: a permission {}", if out.is_ok() { "changed" } else { "couldn't be changed" }));
        out
    }

    /// Build 84: the words of the iPhone whose share grant this is.
    pub fn words_of(&self, pairing_id: &str, grant: &str) -> Vec<Word> {
        self.trust().words_of(pairing_id, grant)
    }

    /// Build 84: true while this grant and this word still count, for work that takes a while. Build 85: a text that comes in slowly.
    pub fn word_live(&self, pairing_id: &str, grant: &str, word: Word) -> bool {
        self.trust().word_live(pairing_id, grant, word)
    }

    /// Build 87: the places of the device whose share grant this is. None: the grant opens nothing any more.
    pub fn rules_of(&self, pairing_id: &str, grant: &str) -> Option<crate::rules::Rules> { self.trust().rules_of(pairing_id, grant) }

    /// Build 87: one change of a device's places, only from the Companion window. `shared`: the shared folder now.
    pub fn change_rules(&self, pairing_id: &str, shared: &std::path::Path, change: impl FnOnce(&mut crate::rules::Rules) -> Result<(), crate::rules::NoPlace>) -> Result<(), RulesError> {
        let out = (|| {
            let mut t = self.trust();
            let mut rules = t.list().into_iter().find(|d| d.pairing_id == pairing_id).ok_or(RulesError::Trust(TrustError::Unknown))?.rules;
            change(&mut rules).map_err(RulesError::Place)?;
            t.set_rules(pairing_id, rules, shared).map_err(RulesError::Trust)
        })();
        crate::nxlog::log(&format!("Trusted devices: the folders {}", if out.is_ok() { "changed" } else { "couldn't be changed" }));
        out
    }

    // Build 86: the key for the way in from outside (`trust.rs`)

    pub fn away_allow(&self, pairing_id: &str, number: &str, certificate: Vec<u8>, date: u64) -> Result<(), TrustError> {
        self.trust().away_allow(pairing_id, number, certificate, date)
    }

    pub fn away_certificate(&self, pairing_id: &str, number: &str) -> Option<Vec<u8>> {
        self.trust().away_certificate(pairing_id, number)
    }

    pub fn away_done(&self, pairing_id: &str, number: &str) -> Result<bool, TrustError> {
        self.trust().away_done(pairing_id, number)
    }

    pub fn away_cancel(&self, pairing_id: &str, number: &str) -> Result<(), TrustError> {
        self.trust().away_cancel(pairing_id, number)
    }

    pub fn away_owner(&self, hash: &str, date: u64) -> Option<String> { self.trust().away_owner(hash, date) }

    pub fn away_came(&self, pairing_id: &str, hash: &str) { self.trust().away_came(pairing_id, hash) }

    pub fn has_away_key(&self, pairing_id: &str) -> bool { self.trust().list().iter().any(|d| d.pairing_id == pairing_id && d.away_key) }

    /// True while this iPhone's pairing is approved and not disconnected here.
    pub fn is_connected(&self, pairing_id: &str) -> bool {
        self.trust().list().iter().any(|d| d.pairing_id == pairing_id && d.state == crate::trust::PairState::Approved && !d.paused)
    }

    fn clipboard(&self) -> std::sync::MutexGuard<'_, crate::clipboard::Clipboard> {
        self.clipboard.lock()
    }

    /// Build 85: text from this pairing's iPhone. The word was checked before the text was read. It is asked for again here, because the
    /// text can have come slowly. False: it was switched off or the trust has ended, and nothing of the text stays.
    /// Build 87: a new one is told to Windows (`notice`), with the name of the iPhone and without its words.
    pub fn text_from_phone(&self, pairing_id: &str, grant: &str, id: &str, text: &str) -> bool {
        let Some(phone) = self.phone_of_pairing(pairing_id) else { return false };
        // With the clipboard held: whoever takes the word away now clears it right after this.
        let mut clipboard = self.clipboard();
        let may = self.word_live(pairing_id, grant, Word::Clipboard);
        let new = may && clipboard.put(&phone, id, text, Instant::now());
        drop(clipboard);
        self.clipboard.watch();
        if new { crate::notice::text_from(&self.trust().list().iter().find(|d| d.pairing_id == pairing_id).map(|d| d.name.clone()).unwrap_or_default()); }
        may
    }

    /// Build 85: what the window shows of a text that waits for Copy.
    pub fn text_waiting(&self, phone_id: &str) -> Option<crate::clipboard::Waiting> {
        self.clipboard().waiting(phone_id, Instant::now())
    }
    pub fn texts_unseen(&self, phone_id: &str) -> usize { self.clipboard().unseen(phone_id, Instant::now()) }

    /// Build 87: this PC's text has arrived on the iPhone. Not when the word or the trust has ended meanwhile.
    pub fn text_to_phone(&self, pairing_id: &str, id: &str, text: &str) {
        let Some(phone) = self.phone_of_pairing(pairing_id) else { return };
        let mut clipboard = self.clipboard();
        if self.trust().list().iter().any(|d| d.pairing_id == pairing_id && d.may(Word::Clipboard)) { clipboard.sent(&phone, id, text, Instant::now()); }
        drop(clipboard);
        self.clipboard.watch();
    }

    /// For tests: the list itself.
    #[cfg(test)]
    pub fn texts_kept(&self) -> &crate::clipboard::Kept { &self.clipboard }

    /// The last ones of both directions, the newest first.
    pub fn texts(&self) -> Vec<crate::clipboard::Waiting> { self.clipboard().list(Instant::now()) }
    pub fn texts_looked_at(&self) { self.clipboard().looked_at(); }
    pub fn texts_clear(&self) { self.clipboard().clear(); }

    pub fn text_to_copy(&self, phone_id: &str, id: &str) -> Option<String> {
        self.clipboard().text(phone_id, id, Instant::now())
    }

    pub fn text_taken(&self, phone_id: &str, id: &str) {
        self.clipboard().taken(phone_id, id);
    }

    /// Build 76 review (B76-03): the share grant given with "approved" (`/_nx/v1/pairing`).
    pub fn share_grant(&self, pairing_id: &str, key: &str) -> Option<String> {
        self.trust().share_grant(pairing_id, key)
    }

    /// Build 76 review (B76-03): the approved, connected pairing whose share grant this is.
    pub fn grant_owner(&self, presented: &str) -> Option<crate::trust::GrantOwner> {
        crate::trust::clean_grant(presented)?;
        self.trust().grant_owner(presented)
    }

    /// Build 76 review (B76-03): true while this grant still opens the share for its pairing.
    pub fn grant_live(&self, pairing_id: &str, grant: &str) -> bool {
        self.trust().grant_live(pairing_id, grant)
    }

    /// Build 76 review (B76-03): keeps the cable session's grant in step with the Companion window. With
    /// `phone` (an iPhone on the cable, not paired here, while the window is unlocked with its PIN) the
    /// same grant is kept for as long as that stays true; anything else ends it. Returns the grant.
    pub fn sync_usb_session(&self, phone: Option<&str>) -> Option<String> {
        let unlocked = self.usb_unlocked.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let mut slot = self.usb_session.lock().unwrap_or_else(|p| p.into_inner());
        // A paired iPhone uses its own grant; one revoked or disconnected here gets no cable session.
        let wanted = phone.filter(|id| {
            let t = self.trust();
            !id.is_empty() && unlocked.as_deref() == Some(*id) && !t.approved_phone(id) && !t.phone_shut_out(id)
        });
        match (wanted, slot.as_ref()) {
            (None, _) => {
                *slot = None;
                None
            }
            (Some(id), Some(s)) if s.phone_id == id => Some(s.grant.clone()),
            (Some(id), _) => {
                let mut raw = [0u8; 32];
                *slot = crate::crypto::fill_random(&mut raw)
                    .ok()
                    .map(|_| UsbSession { phone_id: id.to_string(), grant: crate::crypto::to_hex(&raw) });
                slot.as_ref().map(|s| s.grant.clone())
            }
        }
    }

    /// Build 76 review (B76-03): the Companion window was unlocked with the PIN of `phone` on the cable,
    /// or the PIN was cleared (`None`). The cable session follows at the next `sync_usb_session`.
    pub fn set_usb_unlocked(&self, phone: Option<String>) {
        *self.usb_unlocked.lock().unwrap_or_else(|p| p.into_inner()) = phone;
        if self.usb_unlocked.lock().unwrap_or_else(|p| p.into_inner()).is_none() {
            *self.usb_session.lock().unwrap_or_else(|p| p.into_inner()) = None;
        }
    }

    /// Build 76 review (B76-11): the iPhone the Companion window was unlocked for with its PIN over the cable.
    pub fn usb_unlocked_phone(&self) -> Option<String> {
        self.usb_unlocked.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }

    /// Build 76 review (B76-11): the iPhone a pairing belongs to.
    pub fn phone_of_pairing(&self, pairing_id: &str) -> Option<String> {
        self.trust().phone_of(pairing_id)
    }

    /// Build 76 review (B76-03): the cable session's grant now, if there is one.
    pub fn usb_session_grant(&self) -> Option<String> {
        self.usb_session.lock().unwrap_or_else(|p| p.into_inner()).as_ref().map(|s| s.grant.clone())
    }

    /// Build 76 review (B76-03): true when `presented` is the cable session's grant now.
    pub fn usb_session_live(&self, presented: &str) -> bool {
        let presented = presented.trim();
        self.usb_session
            .lock()
            .unwrap_or_else(|p| p.into_inner())
            .as_ref()
            .is_some_and(|s| crate::crypto::constant_time_eq(s.grant.as_bytes(), presented.as_bytes()))
    }

    /// The trusted devices, for the Companion window. Never holds a key.
    pub fn trusted_devices(&self) -> (Vec<DeviceView>, Option<&'static str>) {
        let t = self.trust();
        (t.list(), t.notice)
    }

    /// The key to send in place of the PIN to the iPhone with this id: only an approved, connected
    /// pairing of that iPhone. Never another iPhone's, and never the last one used.
    pub fn key_for(&self, phone_id: &str) -> Option<String> {
        self.trust().key_for(phone_id)
    }

    /// True when `pin` is a key that no longer belongs to an approved, connected pairing, so work that
    /// started with it stops before it changes anything else. A typed PIN is never withdrawn.
    pub fn key_withdrawn(&self, pin: &str) -> bool {
        clean_key(Some(pin)).is_some() && !self.trust().key_in_use(pin)
    }

    /// The iPhone turned this key down (it no longer trusts this PC): the pairing ends here too, so
    /// the dashboard asks for the PIN again.
    /// Build 76 review (B76-11): only when the answer can have come from the key's own iPhone: none is on
    /// Wi-Fi (the cable), or it is the one the Wi-Fi requests go to. Another iPhone's refusal never ends a
    /// pairing; the pairing check settles it.
    pub fn key_turned_down(&self, key: &str) {
        let Some(owner) = self.trust().owner_of_key(key) else { return };
        if self.present_phone().is_some_and(|p| p.id != owner) {
            crate::nxlog::log("A key was turned down while another iPhone was on Wi-Fi; the pairing is kept");
            return;
        }
        let ended = self.trust().turned_down(key);
        if ended {
            // As after Revoke trust in the window: its links end, and no text of it waits any more.
            self.cut_phone(&owner);
            crate::nxlog::log("A trusted iPhone turned down its key; the PIN is needed again");
        }
    }

    /// B76-11: this iPhone's Wi-Fi links are turned away now (revoked here or disconnected).
    fn withdrawn(&self, phone_id: &str) -> bool {
        self.turned_away(phone_id).is_some()
    }

    /// Why this iPhone's Wi-Fi links are turned away now: "paused" (Disconnect in the window) or
    /// "check" (revoked here; it should ask `/_nx/v1/pairing`).
    pub fn turned_away(&self, phone_id: &str) -> Option<&'static str> {
        self.trust().turned_away(phone_id)
    }

    pub fn on_cut(&self, callback: OnCut) {
        *self.on_cut.lock().unwrap() = Some(callback);
    }

    /// Ends this iPhone's Wi-Fi connections, so nothing more goes through them.
    /// Build 76 review (B76-11): the ones passing bytes end too, and the iPhone no longer shows as
    /// connected (no 12 s grace, no wait for its next connection).
    fn cut_phone(&self, phone_id: &str) {
        self.clipboard().forget(phone_id);
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        let mut cut = Vec::new();
        inner.waiting.retain(|w| {
            let mine = w.phone == phone_id;
            if mine {
                cut.push(w.tunnel);
            }
            !mine
        });
        let mut ended = Vec::new();
        for (tunnel, phone, sock) in inner.active.iter() {
            if phone == phone_id {
                let _ = sock.shutdown(Shutdown::Both);
                ended.push(*tunnel);
            }
        }
        if let Some(p) = inner.phones.get_mut(phone_id) {
            p.idle = p.idle.saturating_sub(cut.len());
            if let Some(gone) = Instant::now().checked_sub(PRESENT_GRACE * 2) {
                p.last_seen = gone;
            }
        }
        inner.cut.extend(cut);
        inner.cut_busy.extend(ended);
        drop(inner);
        self.arrived.notify_all();
        // Notify the window for withdrawals initiated at either end, never a transport drop.
        if let Some(notify) = self.on_cut.lock().unwrap().as_ref() {
            notify(phone_id);
        }
    }

    /// B76-11: a connection starts passing bytes (`sock` is a copy of this side's end).
    fn track(&self, tunnel: u64, phone: &str, sock: TcpStream) {
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        inner.active.push((tunnel, phone.to_string(), sock));
    }

    /// B76-11: the connection stopped passing bytes. True when a revocation or Disconnect ended it.
    fn untrack(&self, tunnel: u64) -> bool {
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        inner.active.retain(|(t, _, _)| *t != tunnel);
        match inner.cut_busy.iter().position(|t| *t == tunnel) {
            Some(i) => {
                inner.cut_busy.remove(i);
                true
            }
            None => false,
        }
    }

    /// Notes an accepted request from another device on the network.
    pub fn visited(&self, ip: IpAddr) {
        let mut visitors = self.visitors.lock().unwrap_or_else(|p| p.into_inner());
        visitors.retain(|_, seen| seen.elapsed() < VISITOR_GRACE);
        visitors.insert(ip, Instant::now());
    }

    /// The devices that browsed this PC over Wi-Fi in the last moments, most recent first.
    pub fn recent_visitors(&self) -> Vec<IpAddr> {
        let visitors = self.visitors.lock().unwrap_or_else(|p| p.into_inner());
        let mut recent: Vec<(IpAddr, Instant)> = visitors
            .iter()
            .filter(|(_, seen)| seen.elapsed() < VISITOR_GRACE)
            .map(|(ip, seen)| (*ip, *seen))
            .collect();
        recent.sort_by(|a, b| b.1.cmp(&a.1));
        recent.into_iter().map(|(ip, _)| ip).collect()
    }

    /// The iPhone to use over Wi-Fi: the one seen most recently that still has a connection here.
    pub fn present_phone(&self) -> Option<PresentPhone> {
        let inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        inner
            .phones
            .iter()
            .filter(|(_, p)| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < PRESENT_GRACE)
            .max_by_key(|(_, p)| p.last_seen)
            .map(|(id, p)| PresentPhone { id: id.clone(), name: p.name.clone(), version: p.version.clone() })
    }

    /// For tests: this iPhone was here over Wi-Fi a moment ago, or left long ago.
    #[cfg(test)]
    pub fn seen_for_tests(&self, phone: &PhoneInfo, here: bool) {
        let last_seen = if here { Instant::now() } else { Instant::now().checked_sub(PRESENT_GRACE * 2).unwrap() };
        self.inner.lock().unwrap().phones.insert(phone.id.clone(), Phone { name: phone.name.clone(), version: phone.version.clone(), idle: 0, busy: 0, last_seen });
    }

    /// Build 85: this iPhone, while it is here over Wi-Fi.
    pub fn present_as(&self, phone_id: &str) -> Option<PresentPhone> {
        let inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        inner.phones.get(phone_id).filter(|p| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < PRESENT_GRACE)
            .map(|p| PresentPhone { id: phone_id.to_string(), name: p.name.clone(), version: p.version.clone() })
    }

    /// Build 85: the version of the app of this iPhone, while it is here over Wi-Fi.
    pub fn version_of(&self, phone_id: &str) -> Option<String> {
        self.present_as(phone_id).map(|p| p.version)
    }

    /// How many iPhones are connected over Wi-Fi.
    pub fn present_count(&self) -> usize {
        let inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        inner
            .phones
            .values()
            .filter(|p| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < PRESENT_GRACE)
            .count()
    }

    /// Takes a waiting connection and asks the iPhone to connect it to its own server. Tries the
    /// waiting connections newest first, since an older one is likelier to have gone stale.
    pub fn open(&self) -> Option<TcpStream> {
        self.open_within(OPEN_WAIT)
    }

    /// Like `open`, waiting up to `wait` for a free connection while an iPhone is connected.
    pub fn open_within(&self, wait: Duration) -> Option<TcpStream> {
        self.open_matching(wait, None)
    }

    /// Build 75 (NX075-05): a connection from this iPhone only (by its id), never from another one,
    /// so a transfer moved from the cable to Wi-Fi reaches the same iPhone.
    pub fn open_from(&self, phone_id: &str) -> Option<TcpStream> {
        self.open_matching(OPEN_WAIT, Some(phone_id))
    }

    /// Build 85: the same, for a tap that somebody waits for.
    pub fn open_soon_from(&self, phone_id: &str) -> Option<TcpStream> {
        self.open_matching(LINKED_GRACE, Some(phone_id))
    }

    /// Build 75 (NX075-05): this iPhone has connections here now.
    pub fn is_present(&self, phone_id: &str) -> bool {
        let inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        inner.phones.get(phone_id).is_some_and(|p| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < PRESENT_GRACE)
    }

    /// Build 85: this iPhone has a connection here, or had one until a moment ago. For Wi-Fi that was chosen with the cable in: when it
    /// goes, the cable is there and isn't kept waiting.
    pub fn is_linked(&self, phone_id: &str) -> bool {
        let inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        inner.phones.get(phone_id).is_some_and(|p| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < LINKED_GRACE)
    }

    /// Presence includes a grace interval for routing. During that interval
    /// the last HTTP answer is stale if there are no tunnels left.
    pub fn has_tunnel(&self, id: &str) -> bool {
        self.inner.lock().unwrap_or_else(|p| p.into_inner()).phones.get(id)
            .is_some_and(|p| p.idle > 0 || p.busy > 0)
    }

    fn open_matching(&self, wait: Duration, only: Option<&str>) -> Option<TcpStream> {
        // Build 76 review (B76-11): the iPhone is picked by its id, never by its name, and a request for
        // one iPhone never goes to another: two iPhones can have the same name.
        let preferred: Option<String> = match only {
            Some(id) => Some(id.to_string()),
            None => self.present_phone().map(|p| p.id),
        };
        let only = preferred.as_deref();
        let deadline = Instant::now() + wait;
        if self.cooling() {
            return None;
        }
        loop {
            let next = {
                let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
                let index = loop {
                    let pick = match only {
                        Some(id) => inner.waiting.iter().rposition(|w| w.phone == id),
                        None => inner.waiting.len().checked_sub(1),
                    };
                    if let Some(index) = pick {
                        break index;
                    }
                    // Wait only while an iPhone is connected: it sends a fresh connection right after
                    // each one is used. With no iPhone there is nothing to wait for.
                    let phone_here = inner
                        .phones
                        .iter()
                        .filter(|(id, _)| only.is_none_or(|o| o == id.as_str()))
                        .any(|(_, p)| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < PRESENT_GRACE);
                    let now = Instant::now();
                    if !phone_here || now >= deadline {
                        return None;
                    }
                    inner = self.arrived.wait_timeout(inner, deadline - now).unwrap_or_else(|p| p.into_inner()).0;
                };
                let w = inner.waiting.remove(index);
                if let Some(p) = inner.phones.get_mut(&w.phone) {
                    p.idle = p.idle.saturating_sub(1);
                    p.busy += 1;
                }
                w
            };
            let (reply_tx, reply_rx) = mpsc::sync_channel(1);
            // If that connection's thread has just ended, the send fails or the reply is dropped;
            // either way the thread itself records the end.
            if next.ask.send(reply_tx).is_err() {
                continue;
            }
            match reply_rx.recv_timeout(HANDSHAKE_TIMEOUT + Duration::from_secs(1)) {
                Ok(Some(stream)) => {
                    self.inner.lock().unwrap_or_else(|p| p.into_inner()).stale_streak = 0;
                    return Some(stream);
                }
                _ => {
                    // That connection was stale; its thread records the end. Several stale ones in
                    // a row (the iPhone went to sleep) must not keep the dashboard waiting long,
                    // and must not be retried as fast as the iPhone sends them.
                    if self.stale() || Instant::now() >= deadline + STALE_ALLOWANCE {
                        return None;
                    }
                    thread::sleep(STALE_PAUSE);
                    continue;
                }
            }
        }
    }

    /// True while requests should fail at once (build 63).
    pub(crate) fn cooling(&self) -> bool {
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        match inner.cool_until {
            Some(until) if Instant::now() < until => true,
            Some(_) => {
                inner.cool_until = None;
                false
            }
            None => false,
        }
    }

    /// Counts a waiting connection that didn't answer. True when the iPhone has failed several in
    /// a row: requests then fail at once for a moment, and the log gets one line, not hundreds.
    fn stale(&self) -> bool {
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        if inner.cool_until.is_some_and(|until| Instant::now() < until) {
            return true;
        }
        inner.stale_streak += 1;
        if inner.stale_streak < STALE_LIMIT {
            return false;
        }
        inner.stale_streak = 0;
        inner.cool_until = Some(Instant::now() + COOL_DOWN);
        drop(inner);
        crate::nxlog::log(&format!(
            "Wi-Fi link: {STALE_LIMIT} waiting iPhone connections in a row didn't answer; iPhone requests pause for {} s",
            COOL_DOWN.as_secs()
        ));
        true
    }

    fn register(&self, phone: &PhoneInfo) -> Option<(u64, Receiver<Reply>)> {
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        let entry = inner.phones.entry(phone.id.clone()).or_insert_with(|| Phone {
            name: String::new(),
            version: String::new(),
            idle: 0,
            busy: 0,
            last_seen: Instant::now(),
        });
        if entry.idle >= MAX_IDLE_PER_PHONE {
            return None;
        }
        entry.name = phone.name.clone();
        entry.version = phone.version.clone();
        entry.idle += 1;
        entry.last_seen = Instant::now();
        inner.next_tunnel += 1;
        let tunnel = inner.next_tunnel;
        let (ask_tx, ask_rx) = mpsc::sync_channel(1);
        inner.waiting.push(Waiting { tunnel, phone: phone.id.clone(), ask: ask_tx });
        drop(inner);
        self.arrived.notify_all();
        Some((tunnel, ask_rx))
    }

    /// A waiting connection's thread is ending without passing any bytes. If `open` took it in
    /// the meantime, it was counted as busy by then.
    fn dropped(&self, tunnel: u64, phone: &str) {
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(i) = inner.cut.iter().position(|t| *t == tunnel) {
            inner.cut.remove(i);
            Self::forget_gone(&mut inner);
            return;
        }
        let was_waiting = match inner.waiting.iter().position(|w| w.tunnel == tunnel) {
            Some(index) => {
                inner.waiting.remove(index);
                true
            }
            None => false,
        };
        if let Some(p) = inner.phones.get_mut(phone) {
            if was_waiting {
                p.idle = p.idle.saturating_sub(1);
            } else {
                p.busy = p.busy.saturating_sub(1);
            }
            p.last_seen = Instant::now();
        }
        Self::forget_gone(&mut inner);
    }

    /// A connection that was taken by `open` has ended (used, or failed the handshake). `seen` is false
    /// for one a revocation or Disconnect ended (B76-11): the iPhone isn't shown as connected again by it.
    fn finished(&self, phone: &str, seen: bool) {
        let mut inner = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        if let Some(p) = inner.phones.get_mut(phone) {
            p.busy = p.busy.saturating_sub(1);
            if seen {
                p.last_seen = Instant::now();
            }
        }
        Self::forget_gone(&mut inner);
    }

    fn forget_gone(inner: &mut Inner) {
        inner
            .phones
            .retain(|_, p| p.idle > 0 || p.busy > 0 || p.last_seen.elapsed() < PRESENT_GRACE * 10);
    }
}

/// Build 85: the system as the phone says it. One that this Companion doesn't know is kept as it is and is never a
/// reason to refuse anything.
pub fn clean_system(raw: Option<&str>) -> String {
    let word = raw.unwrap_or("").trim().to_ascii_lowercase();
    let ok = !word.is_empty() && word.len() <= 16 && word.bytes().all(|b| b.is_ascii_alphanumeric());
    if ok { word } else { "ios".to_string() }
}

/// Reads the phone's details from the tunnel request's headers. The name is percent-encoded,
/// since an iPhone's name can hold any character.
pub fn phone_info(id: Option<&str>, name: Option<&str>, version: Option<&str>) -> Option<PhoneInfo> {
    let clean = |s: &str, max: usize| -> String {
        let decoded = crate::protocol::percent_decode(s.trim()).unwrap_or_else(|| s.trim().to_string());
        decoded.chars().filter(|c| !c.is_control()).take(max).collect()
    };
    let id = clean(id?, 64);
    if id.is_empty() {
        return None;
    }
    let name = name.map(|n| clean(n, 80)).filter(|n| !n.is_empty()).unwrap_or_else(|| "iPhone".to_string());
    let version = version.map(|v| clean(v, 24)).unwrap_or_default();
    Some(PhoneInfo { id, name, version, key: None, system: "ios".to_string() })
}

/// Keeps an accepted tunnel connection waiting until it's needed, then passes bytes through.
/// Runs on the connection's own thread and returns when the tunnel is done.
pub(crate) fn park(mut conn: Conn, tunnels: &PhoneTunnels, phone: &PhoneInfo) {
    let Some((tunnel, asks)) = tunnels.register(phone) else {
        conn.finish();
        return;
    };
    let since = Instant::now();
    let reply = loop {
        match asks.recv_timeout(Duration::from_millis(400)) {
            Ok(reply) => break Some(reply),
            Err(RecvTimeoutError::Disconnected) => break None,
            Err(RecvTimeoutError::Timeout) => {
                if since.elapsed() >= IDLE_LIMIT || conn.with_socket(peer_left) {
                    break None;
                }
            }
        }
    };
    let Some(reply) = reply else {
        tunnels.dropped(tunnel, &phone.id);
        conn.finish();
        return;
    };
    let ready = handshake(&mut conn).and_then(|()| local_pair().map_err(|_| "bridge"));
    match ready {
        Ok((ours, theirs)) => {
            // B76-11: kept so a revocation or Disconnect can end this transfer.
            if let Ok(copy) = ours.try_clone() {
                tunnels.track(tunnel, &phone.id, copy);
            }
            if tunnels.withdrawn(&phone.id) {
                let _ = ours.shutdown(Shutdown::Both);
                let _ = reply.send(None);
            } else if reply.send(Some(theirs)).is_ok() {
                pump(&mut conn, ours);
            }
        }
        Err(kind) => {
            crate::nxlog::event("tunnel_failed", "", serde_json::json!({"kind": kind}));
            let _ = reply.send(None);
        }
    }
    let was_cut = tunnels.untrack(tunnel);
    tunnels.finished(&phone.id, !was_cut);
    conn.finish();
}

/// True when the iPhone has closed the waiting connection (or sent anything, which it shouldn't).
fn peer_left(sock: &TcpStream) -> bool {
    if sock.set_nonblocking(true).is_err() {
        return true;
    }
    let mut probe = [0u8; 1];
    let left = match sock.peek(&mut probe) {
        Ok(_) => true, // 0 = closed; data = a TLS alert or something unexpected
        Err(e) => e.kind() != io::ErrorKind::WouldBlock,
    };
    let _ = sock.set_nonblocking(false);
    left
}

fn handshake(conn: &mut Conn) -> Result<(), &'static str> {
    conn.with_socket(|sock| -> io::Result<()> {
        sock.set_write_timeout(Some(HANDSHAKE_TIMEOUT))?;
        sock.set_read_timeout(Some(HANDSHAKE_TIMEOUT))
    }).map_err(|_| "socket")?;
    conn.write_all(b"G").and_then(|_| conn.flush()).map_err(|_| "send")?;
    let mut answer = [0u8; 1];
    conn.read_exact(&mut answer).map_err(|e| match e.kind() {
        io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock => "timeout",
        _ => "closed",
    })?;
    match answer[0] {
        b'K' => Ok(()),
        b'N' => Err("local_refused"),
        _ => Err("protocol"),
    }
}

/// Two connected local sockets. The dashboard gets one; this thread keeps the other.
fn local_pair() -> io::Result<(TcpStream, TcpStream)> {
    let listener = TcpListener::bind("127.0.0.1:0")?;
    let theirs = TcpStream::connect(listener.local_addr()?)?;
    let expected = theirs.local_addr()?;
    listener.set_nonblocking(true)?;
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        match listener.accept() {
            Ok((ours, from)) if from == expected => {
                ours.set_nonblocking(false)?;
                let _ = ours.set_nodelay(true);
                let _ = theirs.set_nodelay(true);
                return Ok((ours, theirs));
            }
            Ok(_) => continue, // someone else; ignore
            Err(e) if e.kind() == io::ErrorKind::WouldBlock && Instant::now() < deadline => {
                thread::sleep(Duration::from_millis(1));
            }
            Err(e) => return Err(e),
        }
    }
}

/// Build 75: how long the PC may keep sending after the iPhone finished its side.
const POST_FIN_DRAIN: Duration = Duration::from_secs(2);

/// Passes bytes both ways until both sides are done. Both sockets are read without waiting, and
/// written with waiting, so a full buffer on one side slows the other instead of losing data.
/// Build 75 (NX075-02, F-10): when neither side has anything, the thread waits on the kernel for
/// either socket to become readable (`poll`, or `WSAPoll` on Windows) instead of sleeping, so a byte
/// that arrives is passed on within microseconds. A TLS connection's buffered plaintext is always read
/// before waiting, because a read returns it without touching the socket.
/// When one side finishes sending, the other side's writing half is closed (`Shutdown::Write`) and the
/// answer still in flight keeps flowing until that side finishes too.
fn pump(conn: &mut Conn, local: TcpStream) {
    conn.with_socket(|sock| {
        let _ = sock.set_read_timeout(None);
        let _ = sock.set_write_timeout(Some(Duration::from_secs(120)));
    });
    let _ = local.set_write_timeout(Some(Duration::from_secs(120)));
    let mut local_reader = match local.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    };
    let mut local_writer = local;
    let mut buf = vec![0u8; 64 * 1024];
    let mut pc_done = false;
    let mut phone_done = false;
    let mut last_move = Instant::now();
    while !(pc_done && phone_done) {
        // Nothing left to wait for, or a connection nobody is using any more.
        let quiet = last_move.elapsed();
        // After the iPhone finishes, the PC gets a short drain to finish too; before Build 75 the tunnel
        // ended at once, and a PC that keeps its end open must not hold this thread for minutes.
        if (phone_done && quiet > POST_FIN_DRAIN) || (pc_done && quiet > Duration::from_secs(120)) || quiet > Duration::from_secs(600) {
            break;
        }
        let mut moved = false;

        // iPhone -> PC
        if !phone_done {
            conn.with_socket(|sock| sock.set_nonblocking(true)).ok();
            let from_phone = conn.read(&mut buf);
            conn.with_socket(|sock| sock.set_nonblocking(false)).ok();
            match from_phone {
                Ok(0) => {
                    // The iPhone finished: the PC side reads to its end, and may still be sending.
                    phone_done = true;
                    let _ = local_writer.shutdown(Shutdown::Write);
                    moved = true;
                }
                Ok(n) => {
                    if local_writer.write_all(&buf[..n]).is_err() {
                        break;
                    }
                    moved = true;
                }
                Err(e) if is_wait(&e) => {}
                Err(_) => break,
            }
        }

        // PC -> iPhone
        if !pc_done {
            let _ = local_reader.set_nonblocking(true);
            let from_pc = local_reader.read(&mut buf);
            let _ = local_reader.set_nonblocking(false);
            match from_pc {
                // The PC finished sending: tell the iPhone, and keep passing its answer until it closes.
                Ok(0) => {
                    pc_done = true;
                    conn.close_write();
                    moved = true;
                }
                Ok(n) => {
                    // The iPhone may have finished sending and still be reading: keep passing.
                    if conn.write_all(&buf[..n]).and_then(|()| conn.flush()).is_err() {
                        break;
                    }
                    moved = true;
                }
                Err(e) if is_wait(&e) => {}
                Err(_) => break,
            }
        }

        if moved {
            last_move = Instant::now();
            continue;
        }
        // Wait for either socket, at most a second so the quiet limits above are checked.
        let phone_sock = if phone_done { None } else { Some(conn.with_socket(raw_socket)) };
        let pc_sock = if pc_done { None } else { Some(raw_socket(&local_reader)) };
        if wait_readable(phone_sock, pc_sock, 1000).is_err() {
            break;
        }
    }
    let _ = local_writer.shutdown(Shutdown::Write);
}

#[cfg(unix)]
type RawSock = std::os::fd::RawFd;
#[cfg(windows)]
type RawSock = std::os::windows::io::RawSocket;

fn raw_socket(sock: &TcpStream) -> RawSock {
    #[cfg(unix)]
    {
        use std::os::fd::AsRawFd;
        sock.as_raw_fd()
    }
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        sock.as_raw_socket()
    }
}

/// Waits until one of the sockets can be read (data, end of stream or an error) or `timeout_ms`
/// passes. Returns early with nothing to do when both are None.
fn wait_readable(a: Option<RawSock>, b: Option<RawSock>, timeout_ms: i32) -> io::Result<()> {
    let socks: Vec<RawSock> = [a, b].into_iter().flatten().collect();
    if socks.is_empty() {
        return Ok(());
    }
    sys_poll::wait(&socks, timeout_ms)
}

#[cfg(unix)]
mod sys_poll {
    use std::io;
    use std::os::raw::{c_int, c_short};

    #[repr(C)]
    struct PollFd {
        fd: c_int,
        events: c_short,
        revents: c_short,
    }
    #[cfg(any(target_os = "linux", target_os = "android"))]
    type Nfds = std::os::raw::c_ulong;
    #[cfg(not(any(target_os = "linux", target_os = "android")))]
    type Nfds = std::os::raw::c_uint;
    const POLLIN: c_short = 0x1;

    extern "C" {
        fn poll(fds: *mut PollFd, nfds: Nfds, timeout: c_int) -> c_int;
    }

    pub(super) fn wait(socks: &[super::RawSock], timeout_ms: i32) -> io::Result<()> {
        let mut fds: Vec<PollFd> = socks.iter().map(|&fd| PollFd { fd, events: POLLIN, revents: 0 }).collect();
        // SAFETY: `fds` is a valid array of `fds.len()` pollfd records for the whole call.
        let rc = unsafe { poll(fds.as_mut_ptr(), fds.len() as Nfds, timeout_ms) };
        if rc < 0 {
            let e = io::Error::last_os_error();
            if e.kind() == io::ErrorKind::Interrupted { return Ok(()); }
            return Err(e);
        }
        Ok(())
    }
}

#[cfg(windows)]
mod sys_poll {
    use std::io;

    #[repr(C)]
    struct WsaPollFd {
        fd: usize,
        events: i16,
        revents: i16,
    }
    /// POLLRDNORM | POLLRDBAND, which is POLLIN in winsock2.h.
    const POLLIN: i16 = 0x0300;

    #[link(name = "ws2_32")]
    extern "system" {
        fn WSAPoll(fdarray: *mut WsaPollFd, fds: u32, timeout: i32) -> i32;
    }

    pub(super) fn wait(socks: &[super::RawSock], timeout_ms: i32) -> io::Result<()> {
        let mut fds: Vec<WsaPollFd> = socks.iter().map(|&s| WsaPollFd { fd: s as usize, events: POLLIN, revents: 0 }).collect();
        // SAFETY: `fds` is a valid array of `fds.len()` WSAPOLLFD records for the whole call.
        let rc = unsafe { WSAPoll(fds.as_mut_ptr(), fds.len() as u32, timeout_ms) };
        if rc < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
}

fn is_wait(e: &io::Error) -> bool {
    matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::Interrupted)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn phone(id: &str, name: &str) -> PhoneInfo {
        PhoneInfo { id: id.into(), name: name.into(), version: "1.0.50".into(), ..PhoneInfo::default() }
    }

    /// An iPhone stand-in: answers `G` by connecting to `server` and passing bytes through.
    fn fake_phone_tunnel(tunnels: SharedPhoneTunnels, server: std::net::SocketAddr, info: PhoneInfo) -> thread::JoinHandle<()> {
        let (pc_end, phone_end) = {
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            let a = TcpStream::connect(l.local_addr().unwrap()).unwrap();
            let (b, _) = l.accept().unwrap();
            (b, a)
        };
        let parker = {
            let tunnels = tunnels.clone();
            thread::spawn(move || park(Conn::Plain(pc_end), &tunnels, &info))
        };
        thread::spawn(move || {
            let mut phone_end = phone_end;
            let mut g = [0u8; 1];
            if phone_end.read_exact(&mut g).is_err() || g[0] != b'G' {
                return;
            }
            let upstream = TcpStream::connect(server).unwrap();
            phone_end.write_all(b"K").unwrap();
            let mut up_r = upstream.try_clone().unwrap();
            let mut up_w = upstream;
            let mut ph_r = phone_end.try_clone().unwrap();
            let mut ph_w = phone_end;
            let t = thread::spawn(move || {
                let _ = io::copy(&mut ph_r, &mut up_w);
                let _ = up_w.shutdown(Shutdown::Write);
            });
            let _ = io::copy(&mut up_r, &mut ph_w);
            let _ = ph_w.shutdown(Shutdown::Both);
            let _ = t.join();
        });
        parker
    }

    #[test]
    fn a_waiting_connection_carries_a_request_both_ways() {
        // The iPhone's own server: echoes back what it reads, upper-cased, then closes.
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        thread::spawn(move || {
            let (mut s, _) = server.accept().unwrap();
            let mut got = vec![0u8; 5];
            s.read_exact(&mut got).unwrap();
            let big: Vec<u8> = (0..3_000_000u32).map(|i| (i % 251) as u8).collect();
            s.write_all(&got.to_ascii_uppercase()).unwrap();
            s.write_all(&big).unwrap();
        });
        let tunnels = PhoneTunnels::new();
        let parker = fake_phone_tunnel(tunnels.clone(), addr, phone("p1", "Amine's iPhone"));
        let deadline = Instant::now() + Duration::from_secs(5);
        while tunnels.present_phone().is_none() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(tunnels.present_phone().unwrap().name, "Amine's iPhone");
        assert_eq!(tunnels.present_count(), 1);

        let mut s = tunnels.open().expect("tunnel opens");
        s.write_all(b"hello").unwrap();
        let mut back = Vec::new();
        s.read_to_end(&mut back).unwrap();
        assert_eq!(&back[..5], b"HELLO");
        assert_eq!(back.len(), 5 + 3_000_000);
        assert!(back[5..].iter().enumerate().all(|(i, b)| *b == (i % 251) as u8));
        parker.join().unwrap();
        // Used tunnels aren't reused.
        assert!(tunnels.open_within(Duration::from_millis(200)).is_none());
    }

    /// Build 75 (NX075-02, F-10): the PC sends a large body and closes its writing half; the answer,
    /// written only after the iPhone's server has read every byte, still arrives whole, with no sleeps.
    #[test]
    fn b75_half_close_delivers_every_byte_both_ways() {
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        thread::spawn(move || {
            let (mut s, _) = server.accept().unwrap();
            let mut got = Vec::new();
            s.read_to_end(&mut got).unwrap();
            let sum: u64 = got.iter().map(|b| *b as u64).sum();
            let reply: Vec<u8> = (0..4_000_000u32).map(|i| (i % 239) as u8).collect();
            s.write_all(format!("{}:{}\n", got.len(), sum).as_bytes()).unwrap();
            s.write_all(&reply).unwrap();
        });
        let tunnels = PhoneTunnels::new();
        let parker = fake_phone_tunnel(tunnels.clone(), addr, phone("p3", "Half-close phone"));
        let deadline = Instant::now() + Duration::from_secs(5);
        while tunnels.present_count() == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        let mut s = tunnels.open().expect("tunnel opens");
        let body: Vec<u8> = (0..5_000_000u32).map(|i| (i % 253) as u8).collect();
        let expected_sum: u64 = body.iter().map(|b| *b as u64).sum();
        let started = Instant::now();
        s.write_all(&body).unwrap();
        s.shutdown(Shutdown::Write).unwrap();
        let mut back = Vec::new();
        s.read_to_end(&mut back).unwrap();
        let head_end = back.iter().position(|b| *b == b'\n').unwrap();
        assert_eq!(std::str::from_utf8(&back[..head_end]).unwrap(), format!("{}:{}", body.len(), expected_sum));
        let rest = &back[head_end + 1..];
        assert_eq!(rest.len(), 4_000_000);
        assert!(rest.iter().enumerate().all(|(i, b)| *b == (i % 239) as u8));
        assert!(started.elapsed() < Duration::from_secs(20));
        parker.join().unwrap();
    }

    #[test]
    fn b75_pump_never_sleeps() {
        let src = include_str!("phone_tunnel.rs");
        let start = src.find("fn pump(").unwrap();
        let end = start + src[start..].find("\nfn is_wait").unwrap();
        assert!(!src[start..end].contains(&["thread", "::sleep"].concat()));
    }

    #[test]
    fn wake_handshake_distinguishes_listener_refusal_from_stale_tunnel() {
        for (answer, expected) in [(b"N".as_slice(), Err("local_refused")), (b"", Err("closed")),
                                   (b"?", Err("protocol")), (b"K", Ok(()))] {
            let (mut peer, local) = local_pair().unwrap();
            peer.write_all(answer).unwrap();
            peer.shutdown(Shutdown::Write).unwrap();
            assert_eq!(handshake(&mut Conn::Plain(local)), expected);
        }
    }

    #[test]
    fn a_stale_connection_is_skipped() {
        let tunnels = PhoneTunnels::new();
        // A "phone" that never answers G.
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let _silent = TcpStream::connect(l.local_addr().unwrap()).unwrap();
        let (pc_end, _) = l.accept().unwrap();
        let t2 = tunnels.clone();
        let info = phone("p2", "Old phone");
        let parker = thread::spawn(move || park(Conn::Plain(pc_end), &t2, &info));
        let deadline = Instant::now() + Duration::from_secs(5);
        while tunnels.present_count() == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        let started = Instant::now();
        assert!(tunnels.open_within(Duration::from_millis(500)).is_none());
        assert!(started.elapsed() < Duration::from_secs(8));
        parker.join().unwrap();
    }

    /// Build 63: an iPhone that keeps sending connections that refuse at once (its server isn't
    /// running) used to be retried hundreds of times a second until the engine stopped.
    #[test]
    fn a_failing_iphone_is_not_retried_in_a_storm() {
        let tunnels = PhoneTunnels::new();
        let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let sent = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let refuser = {
            let (tunnels, stop, sent) = (tunnels.clone(), stop.clone(), sent.clone());
            thread::spawn(move || {
                let l = TcpListener::bind("127.0.0.1:0").unwrap();
                while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                    if tunnels.inner.lock().unwrap().waiting.len() >= 2 {
                        thread::sleep(Duration::from_millis(2));
                        continue;
                    }
                    let mut phone_end = TcpStream::connect(l.local_addr().unwrap()).unwrap();
                    let (pc_end, _) = l.accept().unwrap();
                    let t = tunnels.clone();
                    thread::spawn(move || park(Conn::Plain(pc_end), &t, &phone("p9", "Sleepy phone")));
                    // Counts the connections the PC actually tried (sent G on).
                    let sent = sent.clone();
                    thread::spawn(move || {
                        let mut g = [0u8; 1];
                        if phone_end.read_exact(&mut g).is_ok() {
                            sent.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
                        }
                        let _ = phone_end.write_all(b"N");
                    });
                    // Let the new connection register before deciding on the next one.
                    thread::sleep(Duration::from_millis(5));
                }
            })
        };
        let deadline = Instant::now() + Duration::from_secs(5);
        while tunnels.present_count() == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        let started = Instant::now();
        let requests: Vec<_> = (0..8)
            .map(|_| {
                let t = tunnels.clone();
                thread::spawn(move || t.open().is_none())
            })
            .collect();
        for r in requests {
            assert!(r.join().unwrap(), "a refusing iPhone gives no connection");
        }
        // Eight requests together give up quickly and try only a few connections.
        assert!(started.elapsed() < Duration::from_secs(3), "took {:?}", started.elapsed());
        let used = sent.load(std::sync::atomic::Ordering::Relaxed);
        assert!(used < 30, "{used} connections tried");
        // Right after, a new request fails at once instead of retrying.
        let again = Instant::now();
        assert!(tunnels.open().is_none());
        assert!(again.elapsed() < Duration::from_millis(100));
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        refuser.join().unwrap();
    }

    #[test]
    fn a_closed_waiting_connection_is_forgotten() {
        let tunnels = PhoneTunnels::new();
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let phone_end = TcpStream::connect(l.local_addr().unwrap()).unwrap();
        let (pc_end, _) = l.accept().unwrap();
        let t2 = tunnels.clone();
        let info = phone("p3", "Closing phone");
        let parker = thread::spawn(move || park(Conn::Plain(pc_end), &t2, &info));
        let deadline = Instant::now() + Duration::from_secs(5);
        while tunnels.present_count() == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        drop(phone_end);
        parker.join().unwrap();
        assert!(tunnels.inner.lock().unwrap().waiting.is_empty());
        assert!(tunnels.open_within(Duration::from_millis(200)).is_none());
    }

    #[test]
    fn open_waits_for_the_iphone_to_send_a_new_connection() {
        let server = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = server.local_addr().unwrap();
        thread::spawn(move || {
            for s in server.incoming().take(2) {
                let mut s = s.unwrap();
                s.write_all(b"ok").unwrap();
            }
        });
        let tunnels = PhoneTunnels::new();
        let first = fake_phone_tunnel(tunnels.clone(), addr, phone("p4", "Busy phone"));
        let deadline = Instant::now() + Duration::from_secs(5);
        while tunnels.present_count() == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        let mut a = tunnels.open().expect("first opens");
        let mut got = Vec::new();
        a.read_to_end(&mut got).unwrap();
        first.join().unwrap();
        // No connection waits now; the iPhone sends the next one a moment later.
        let t2 = tunnels.clone();
        let later = thread::spawn(move || {
            thread::sleep(Duration::from_millis(400));
            fake_phone_tunnel(t2, addr, phone("p4", "Busy phone"))
        });
        let started = Instant::now();
        let mut b = tunnels.open().expect("waits for the next connection");
        assert!(started.elapsed() >= Duration::from_millis(300));
        let mut got2 = Vec::new();
        b.read_to_end(&mut got2).unwrap();
        assert_eq!(got2, b"ok");
        later.join().unwrap().join().unwrap();
    }

    #[test]
    fn open_does_not_wait_without_an_iphone() {
        let tunnels = PhoneTunnels::new();
        let started = Instant::now();
        assert!(tunnels.open().is_none());
        assert!(started.elapsed() < Duration::from_millis(100));
    }

    #[test]
    fn wifi_visitors_show_for_a_while_newest_first() {
        let tunnels = PhoneTunnels::new();
        let a: IpAddr = "192.168.1.20".parse().unwrap();
        let b: IpAddr = "192.168.1.21".parse().unwrap();
        tunnels.visited(a);
        thread::sleep(Duration::from_millis(5));
        tunnels.visited(b);
        assert_eq!(tunnels.recent_visitors(), vec![b, a]);
        tunnels.visitors.lock().unwrap().insert(a, Instant::now() - VISITOR_GRACE - Duration::from_secs(1));
        assert_eq!(tunnels.recent_visitors(), vec![b]);
    }

    /// Build 76 (NX076-09): a pairing request grants nothing; revoking iPhone A ends A's waiting links
    /// and its key at once, while iPhone B, with the same name, keeps working.
    #[test]
    fn b76_revoking_one_iphone_ends_only_its_links_and_its_key() {
        let tunnels = PhoneTunnels::new();
        tunnels.use_trust_in_memory("AB:CD");
        let key_a = "a".repeat(43);
        let key_b = "b".repeat(43);
        let pa = PhoneInfo { key: Some(key_a.clone()), ..phone("A", "iPhone") };
        let pb = PhoneInfo { key: Some(key_b.clone()), ..phone("B", "iPhone") };
        let (pid_a, pid_b) = ("pair-a-000000000000000000000001", "pair-b-000000000000000000000001");
        assert!(matches!(tunnels.offer_pairing(pid_a, &pa), Ok(PeerView::Pending { .. })));
        assert!(matches!(tunnels.offer_pairing(pid_b, &pb), Ok(PeerView::Pending { .. })));
        assert_eq!(tunnels.key_for("A"), None);
        assert!(tunnels.key_withdrawn(&key_a));
        tunnels.change_trust("approve", pid_a).unwrap();
        tunnels.change_trust("approve", pid_b).unwrap();
        assert_eq!(tunnels.key_for("A").as_deref(), Some(key_a.as_str()));

        let (tunnel_a, asks_a) = tunnels.register(&pa).unwrap();
        let (_tunnel_b, asks_b) = tunnels.register(&pb).unwrap();
        assert_eq!(tunnels.present_count(), 2);
        tunnels.change_trust("revoke", pid_a).unwrap();
        assert_eq!(tunnels.key_for("A"), None);
        assert!(tunnels.key_withdrawn(&key_a));
        assert_eq!(tunnels.turned_away("A"), Some("check"));
        // A's waiting link is ended (its thread sees the channel close); B's still waits.
        assert!(matches!(asks_a.recv_timeout(Duration::from_millis(200)), Err(RecvTimeoutError::Disconnected)));
        assert!(matches!(asks_b.recv_timeout(Duration::from_millis(50)), Err(RecvTimeoutError::Timeout)));
        tunnels.dropped(tunnel_a, "A");
        {
            let inner = tunnels.inner.lock().unwrap();
            assert_eq!(inner.phones.get("A").map(|p| (p.idle, p.busy)), Some((0, 0)));
            assert_eq!(inner.phones.get("B").map(|p| (p.idle, p.busy)), Some((1, 0)));
            assert!(inner.cut.is_empty());
        }
        assert_eq!(tunnels.key_for("B").as_deref(), Some(key_b.as_str()));
        assert!(!tunnels.key_withdrawn(&key_b));
        // A typed PIN is never taken for a withdrawn key.
        assert!(!tunnels.key_withdrawn("2468"));
        // The iPhone asks with its key and is told; the PC then stops turning it away.
        assert_eq!(tunnels.pairing_status(pid_a, &key_a), PeerView::Revoked);
        assert_eq!(tunnels.turned_away("A"), None);
        // B revokes from its side with its key; a wrong key does nothing.
        assert!(!tunnels.phone_revoked(pid_b, &key_a));
        assert!(tunnels.phone_revoked(pid_b, &key_b));
        assert_eq!(tunnels.key_for("B"), None);
        assert!(clean_key(Some("short")).is_none());
        assert!(clean_key(Some(&format!("{}!", "a".repeat(40)))).is_none());
    }

    /// Build 76 (NX076-09): Disconnect keeps the pairing, stops using it and turns its links away.
    #[test]
    fn b76_disconnect_turns_links_away_until_connect() {
        let tunnels = PhoneTunnels::new();
        tunnels.use_trust_in_memory("AB:CD");
        let key = "c".repeat(43);
        let pa = PhoneInfo { key: Some(key.clone()), ..phone("A", "iPhone") };
        let pid = "pair-a-000000000000000000000009";
        tunnels.offer_pairing(pid, &pa).unwrap();
        tunnels.change_trust("approve", pid).unwrap();
        let (_t, asks) = tunnels.register(&pa).unwrap();
        tunnels.change_trust("disconnect", pid).unwrap();
        assert!(matches!(asks.recv_timeout(Duration::from_millis(200)), Err(RecvTimeoutError::Disconnected)));
        assert_eq!(tunnels.turned_away("A"), Some("paused"));
        assert_eq!(tunnels.key_for("A"), None);
        assert_eq!(tunnels.pairing_status(pid, &key), PeerView::Approved { paused: true });
        tunnels.change_trust("connect", pid).unwrap();
        assert_eq!(tunnels.turned_away("A"), None);
        assert_eq!(tunnels.key_for("A").as_deref(), Some(key.as_str()));
        assert_eq!(tunnels.change_trust("approve", "pair-unknown-0000000000000"), Err(TrustError::Unknown));
    }

    #[test]
    fn phone_details_are_cleaned() {
        let info = phone_info(Some("abc"), Some("Amine%E2%80%99s%20iPhone"), Some("1.0.50")).unwrap();
        assert_eq!(info.name, "Amine\u{2019}s iPhone");
        assert!(phone_info(None, Some("x"), None).is_none());
        assert!(phone_info(Some(" "), None, None).is_none());
        assert_eq!(phone_info(Some("a"), None, None).unwrap().name, "iPhone");
    }

    /// Build 76 review (B76-11): two iPhones with the same name. A request goes to the iPhone picked by
    /// its id, never to the other one; a refusal can't end the other iPhone's pairing; revoking A ends A's
    /// waiting and busy connections and shows A as gone at once, while B keeps everything.
    #[test]
    fn b76_11_same_named_iphones_never_get_each_others_requests_or_revocations() {
        let tunnels = PhoneTunnels::new();
        tunnels.use_trust_in_memory("AB:CD");
        let key_a = "a".repeat(43);
        let key_b = "b".repeat(43);
        let pa = PhoneInfo { key: Some(key_a.clone()), ..phone("A", "iPhone") };
        let pb = PhoneInfo { key: Some(key_b.clone()), ..phone("B", "iPhone") };
        let (pid_a, pid_b) = ("pair-a-000000000000000000000011", "pair-b-000000000000000000000011");
        tunnels.offer_pairing(pid_a, &pa).unwrap();
        tunnels.offer_pairing(pid_b, &pb).unwrap();
        tunnels.change_trust("approve", pid_a).unwrap();
        tunnels.change_trust("approve", pid_b).unwrap();

        // Waiting connections in the order A, B, A; B is the iPhone seen most recently.
        let (_a1, asks_a1) = tunnels.register(&pa).unwrap();
        let (_b1, asks_b1) = tunnels.register(&pb).unwrap();
        let (_a2, asks_a2) = tunnels.register(&pa).unwrap();
        {
            let mut inner = tunnels.inner.lock().unwrap();
            let past = Instant::now() - Duration::from_secs(1);
            inner.phones.get_mut("A").unwrap().last_seen = past;
        }
        assert_eq!(tunnels.present_phone().map(|p| p.id).as_deref(), Some("B"));
        // The name used to pick the last waiting one (A's). Now B's is asked, and only B's.
        let answer = thread::spawn(move || {
            let reply = asks_b1.recv_timeout(Duration::from_secs(3)).expect("B is asked");
            let (ours, theirs) = local_pair().unwrap();
            reply.send(Some(theirs)).unwrap();
            ours
        });
        let stream = tunnels.open_within(Duration::from_secs(2));
        assert!(stream.is_some());
        let _ours = answer.join().unwrap();
        assert!(matches!(asks_a1.try_recv(), Err(mpsc::TryRecvError::Empty)));
        assert!(matches!(asks_a2.try_recv(), Err(mpsc::TryRecvError::Empty)));

        // A refusal of A's key while requests go to B can't have come from A: A keeps its pairing.
        tunnels.key_turned_down(&key_a);
        assert_eq!(tunnels.key_for("A").as_deref(), Some(key_a.as_str()));

        // A has a connection passing bytes. Revoking A ends it and A's waiting ones, and A is gone at once.
        let (busy_ours, mut busy_theirs) = local_pair().unwrap();
        tunnels.track(99, "A", busy_ours.try_clone().unwrap());
        tunnels.change_trust("revoke", pid_a).unwrap();
        assert!(!tunnels.is_present("A"), "no 12 s grace after a revocation");
        let mut probe = [0u8; 1];
        busy_theirs.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        assert!(matches!(busy_theirs.read(&mut probe), Ok(0) | Err(_)), "A's busy connection is ended");
        assert!(tunnels.untrack(99), "its end is a revocation, not the iPhone being seen");
        assert!(matches!(asks_a1.recv_timeout(Duration::from_millis(200)), Err(RecvTimeoutError::Disconnected)));
        assert!(matches!(asks_a2.recv_timeout(Duration::from_millis(200)), Err(RecvTimeoutError::Disconnected)));
        // B keeps its key and shows as connected.
        assert_eq!(tunnels.key_for("B").as_deref(), Some(key_b.as_str()));
        assert!(tunnels.is_present("B"));
        // A connection taken after the revocation is refused before any byte passes.
        assert!(tunnels.withdrawn("A"));
        assert!(!tunnels.withdrawn("B"));
        // B's own refusal, with B the iPhone requests go to, ends B's pairing as before.
        tunnels.key_turned_down(&key_b);
        assert_eq!(tunnels.key_for("B"), None);
    }
}
