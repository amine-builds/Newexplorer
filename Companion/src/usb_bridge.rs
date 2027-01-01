//! Bidirectional USB Bridge + Zero-CLI Localhost Control Dashboard (`127.0.0.1:8089`).
//!
//! Direction 1 (Laptop -> iPhone):
//!   - Watches Apple `usbmuxd` (or loopback test target) for NewExplorer USB Cable Mode (port 27889).
//!   - Serves the Companion window (`Companion/ui`, under `/app/`) and proxies `/api/iphone/*` and `/iphone/dav/*`
//!     with zero full-file RAM buffering.
//!   - Supports direct USB-to-PC saving (`/_nx_ui/save-from-iphone`) and streaming Store-ZIP
//!     downloads (`/_nx_ui/download-zip`).
//!
//! Direction 2 (iPhone -> Laptop):
//!   - Maintains a hot pool of standby USB connections to iPhone reverse port 27890.
//!   - Sends `NX-REV 2 <hostname_b64> <token> <fingerprint or -> <cable session or ->\r\n`; when iPhone sends trigger byte `0x01`,
//!     connects to our local Fast Companion WebDAV server and splices TCP bytes bidirectionally.

mod save_run;

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use crate::config::{
    is_autostart_enabled, list_pc_roots, list_pc_subdirs, set_autostart_enabled,
    strip_verbatim_prefix, AppConfig,
};
use crate::crypto::{base64_encode, constant_time_eq, generate_hex_id, Crc32, Sha256};
use crate::file_id::{file_identity, same_file};
use crate::save_job::{Asked, SaveJob, SaveProgress};
use crate::protocol::{
    json_escape, parse_flat_json_object, percent_encode_path, read_request_head, read_small_body,
    stream_request_body, HttpRequestHead, JsonVal,
};
use crate::phone_tunnel::SharedPhoneTunnels;
use crate::rules::Level;
use crate::server::{SharedPhoneTransfers, COMPANION_VERSION};
use crate::usbmux::{
    connect_device_port, list_usb_devices, UsbError, UsbStream, UsbTransport,
    DEFAULT_IPHONE_USB_PORT, DEFAULT_REVERSE_USB_PORT,
};

const REVERSE_POOL_SIZE: usize = 6;
/// Build 75 (NX075-02): 256 KiB per splice read.
const SPLICE_BUF: usize = 256 * 1024;

#[derive(Debug, Clone)]
pub struct UsbStatusSnapshot {
    // Routing keeps the last peer through short drops. A fresh HTTP answer is
    // separate evidence, and even that does not authenticate a listing.
    pub browse_reachable: bool,
    pub state: String, // "no_driver" | "waiting_for_iphone" | "waiting_for_app" | "connected"
    pub detail: String,
    pub device_id: Option<u32>,
    pub device_serial: Option<String>,
    pub iphone_version: Option<String>,
    /// How the dashboard reaches the iPhone when connected: "usb" or "wifi".
    pub link: &'static str,
    /// Build 85: its app answers over the cable too, while the window uses Wi-Fi because someone chose it.
    pub cable_too: bool,
    /// Build 75 (NX075-03): who the iPhone app is and what it offers, from `/_nx_usb/ping`.
    pub phone: PhoneCaps,
}

/// Build 75 (NX075-03): what the iPhone app says about itself. An older app sends none of it, and
/// the PC then never moves a transfer between the cable and Wi-Fi.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct PhoneCaps {
    /// The iPhone's own id, the same one it sends over Wi-Fi (`X-NX-Phone-Id`).
    pub phone_id: Option<String>,
    /// New each time the iPhone's server starts: an upload it was holding is gone after a change.
    pub server_epoch: Option<String>,
    pub features: Vec<String>,
}

impl PhoneCaps {
    /// Reads `/_nx_usb/ping` or `/_nx_usb/caps`. `features` may be a list or a comma-separated text
    /// (the ping keeps it as text so a Build 74 Companion still reads the version).
    pub fn parse(body: &str) -> (Option<String>, PhoneCaps) {
        let Ok(serde_json::Value::Object(obj)) = serde_json::from_str::<serde_json::Value>(body) else {
            return (None, PhoneCaps::default());
        };
        let word = |key: &str| {
            obj.get(key).and_then(|v| v.as_str()).map(str::trim)
                .filter(|v| !v.is_empty() && v.len() <= 128 && v.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_'))
                .map(str::to_string)
        };
        let mut features: Vec<String> = match obj.get("features") {
            Some(serde_json::Value::Array(list)) => list.iter().filter_map(|v| v.as_str()).map(str::to_string).collect(),
            Some(serde_json::Value::String(text)) => text.split(',').map(str::to_string).collect(),
            _ => Vec::new(),
        };
        features = features.into_iter().map(|f| f.trim().to_ascii_lowercase()).filter(|f| !f.is_empty() && f.len() <= 64).collect();
        features.dedup();
        let version = obj.get("version").and_then(|v| v.as_str()).map(|v| {
            obj.get("build_name").and_then(|b| b.as_str())
                .filter(|s| crate::self_update::named_version(s) == Some(v)).unwrap_or(v).to_string()
        });
        (version, PhoneCaps { phone_id: word("phone_id"), server_epoch: word("server_epoch"), features })
    }

    pub fn has(&self, feature: &str) -> bool {
        self.features.iter().any(|f| f == feature)
    }
}

impl Default for UsbStatusSnapshot {
    fn default() -> Self {
        Self {
            browse_reachable: false,
            state: "waiting_for_iphone".to_string(),
            detail: String::new(),
            device_id: None,
            device_serial: None,
            iphone_version: None,
            link: "usb",
            cable_too: false,
            phone: PhoneCaps::default(),
        }
    }
}

pub struct UsbBridgeConfig {
    pub phone_transfers: SharedPhoneTransfers,
    pub transport: UsbTransport,
    pub local_dav_addr: SocketAddr,
    pub reverse_token: String,
    pub hostname: String,
    pub shared_root: Arc<RwLock<PathBuf>>,
    pub config_path: Option<PathBuf>,
    pub app_config: Arc<RwLock<AppConfig>>,
    /// Build 85: this PC's address in the network, looked up each time it is shown.
    pub lan: crate::lan::LanAddress,
    pub lan_token: String,
    /// SHA-256 of the HTTPS certificate, shown so it can be checked against the iPhone; empty without HTTPS.
    pub lan_fingerprint: String,
    /// "Share over Wi-Fi", shared with the Fast Companion server (see `ServerConfig::lan_enabled`).
    pub lan_enabled: Arc<AtomicBool>,
    /// Build 76 review (B76-03): "Allow other WebDAV apps (shared password)", shared with the server
    /// (see `ServerConfig::shared_password`). Off: the Wi-Fi password only lets an iPhone pair.
    pub shared_password: Arc<AtomicBool>,
    /// Connections the iPhone left at the Wi-Fi server ("Let my PC browse over Wi-Fi").
    pub phone_tunnels: SharedPhoneTunnels,
    /// Build 86: Away, for its card and its actions.
    pub away: crate::away::SharedAway,
    /// Build 84: proves to the Fast Companion server that a connection comes from this cable part.
    pub cable: crate::road::CableSecret,
}

/// The dashboard's own session. Only pages served by this Companion get the secret cookie, so other
/// websites open in the browser can't use the dashboard's API (no CSRF), and requests for any other
/// host name are refused (no DNS rebinding). The iPhone PIN typed in the dashboard stays here, so it
/// never appears in links, browser history or the browser's storage.
struct UiSession {
    previews: crate::preview_spool::Session,
    unlock_generation: AtomicUsize,
    shutdown: Arc<AtomicBool>,
    secret: String,
    port: u16,
    pin: RwLock<Option<WindowPin>>,
    trust_revision: AtomicUsize,
    wifi_refresh: AtomicBool,
    /// Build 85: the iPhone that the window shall use over Wi-Fi although its cable is in.
    wifi_wish: Mutex<Option<String>>,
    save: Mutex<Option<Arc<SaveJob>>>,
    jobs: crate::jobs::SharedJobs,
    /// Build 85: when each trusted iPhone was here last, and what it said of itself.
    book: Mutex<crate::my_devices::Book>,
}

// A wake can reveal another phone before the old one comes back. Keep
// a manual PIN in memory for its owner only, including across a short drop.
struct WindowPin {
    value: String,
    phone: Option<String>,
    serial: Option<String>,
}

impl UiSession {
    fn observe_trust(self: &Arc<Self>, cfg: &Arc<UsbBridgeConfig>, status: &Arc<RwLock<UsbStatusSnapshot>>) {
        let (ui, config, state) = (Arc::downgrade(self), Arc::downgrade(cfg), Arc::downgrade(status));
        cfg.phone_tunnels.on_cut(Box::new(move |phone| {
            if let (Some(ui), Some(cfg), Some(status)) = (ui.upgrade(), config.upgrade(), state.upgrade()) {
                ui.withdraw(Some(phone), &cfg, &status);
            }
        }));
    }

    fn withdraw(&self, phone: Option<&str>, cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>) {
        let connected = connected_phone_id(cfg, status);
        let mut stored = self.pin.write().unwrap();
        self.trust_revision.fetch_add(1, Ordering::Release);
        let unlocked = cfg.phone_tunnels.usb_unlocked_phone();
        // The attached phone can change during sleep. Only legacy serial-only PINs
        // need to infer ownership from the current or last unlocked cable.
        let clear = match stored.as_ref().and_then(|p| p.phone.as_deref()) {
            Some(owner) => phone.is_none_or(|id| id == owner),
            None => pin_is_for(phone, connected.as_deref(), unlocked.as_deref()),
        };
        if clear { *stored = None; }
        // Disconnect also ends a key-only browsing session. A subsequent
        // Connect may restore the same key but must not revive old requests.
        if clear || phone == connected.as_deref() || phone == unlocked.as_deref() {
            self.unlock_generation.fetch_add(1, Ordering::Release);
        }
        if phone.is_none() || phone == unlocked.as_deref() {
            cfg.phone_tunnels.set_usb_unlocked(None);
        }
        drop(stored);
        self.previews.clear();
    }

    fn pin_for(&self, st: &UsbStatusSnapshot) -> Option<String> {
        let guard = self.pin.read().unwrap();
        let pin = guard.as_ref()?;
        (st.state == "connected" && pin.phone == st.phone.phone_id &&
            (pin.phone.is_some() || (pin.serial.is_some() && pin.serial == st.device_serial)))
            .then(|| pin.value.clone())
    }
}

// Keep the existing millisecond field compatible, but never let a wall-clock
// correction or two starts in one tick move a new Save behind an older one.
fn next_save_start(clock: &Mutex<u64>, now: u64) -> u64 {
    let mut last = clock.lock().unwrap();
    *last = now.max(last.saturating_add(1));
    *last
}

/// Build 75 (NX075-09): when one transfer job started, sent its first and last payload byte and ended,
/// so the benchmark can split preparation, the copy and the final commit. Numbers only.
/// Build 76 (NX076-01): the first byte is when sending starts (`sending`), not when the first piece is
/// confirmed, so a job of one piece no longer shows a copy phase of zero; `bytes` in the record is the
/// payload the job completed once each (`kept`), never a piece counted twice.
pub(crate) struct PhaseClock {
    start: Instant,
    first: Option<Instant>,
    last: Option<Instant>,
    bytes: u64,
    kept: u64,
    files: u64,
    retries: u64,
    retry_bytes: u64,
    /// Build 79 (NX079-06): how often the job was paused, and for how long in all; left out of the times.
    pauses: u32,
    paused: Duration,
}

/// Build 76 (NX076-01): the route history of one job, as the timing record reports it.
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct RouteStats {
    /// The route at the end.
    pub transport: &'static str,
    /// Every route the job used, in order, joined with `_` (for example `usb_wifi_usb`).
    pub seq: String,
    /// How many times the job moved between routes.
    pub changes: u32,
    /// How many times it waited for a route to come back (on the same route or another).
    pub waits: u32,
}

/// Build 76 (NX076-01): what a `transfer_timing` record says about the run besides its clock.
#[derive(Clone)]
pub(crate) struct TimingFacts {
    /// `to_pc` or `to_iphone`.
    pub kind: &'static str,
    pub outcome: &'static str,
    /// The transfer engine, for example `pc_upload_v2`.
    pub engine: &'static str,
    /// Which side started the job: `pc` or `iphone`.
    pub initiator: &'static str,
    pub route: RouteStats,
    /// The received bytes were checked against the sender's hash before they were kept.
    pub verified: bool,
    /// The other side's build number, when it said.
    pub peer_build: Option<u64>,
    pub chunk: u64,
    pub workers: u64,
    /// Build 76 (NX076-05): the settings the job ran with.
    pub tuning: TuningFacts,
}

/// Build 76 (NX076-05): what the timing record says about the job's settings.
#[derive(Clone, Debug, Default, PartialEq)]
pub(crate) struct TuningFacts {
    /// `default`, `manual`, `optimized` or `trial`.
    pub profile: &'static str,
    pub adaptive: bool,
    /// What was asked for (0 = the default value).
    pub chunk_req: u64,
    pub workers_req: u64,
    /// Every piece size a file was sent with, in order, without repeats.
    pub sizes: Vec<u64>,
    pub changes: u32,
    /// Pieces that waited for memory.
    pub pressure: u32,
    /// A saved value this iPhone couldn't take was dropped.
    pub revalidated: bool,
    /// The benchmark trial this job was, if any (an opaque id).
    pub trial: Option<String>,
    /// B76-05: `one`, `batch` or the speed test's workload id; the word the benchmark parser groups by.
    pub workload: String,
}

/// B76-05: the workload word of a timing record: `one`, `batch` or a speed test id; anything else is `?`,
/// which the benchmark parser leaves out.
fn workload_word(w: &str) -> &str {
    let ok = !w.is_empty() && w.len() <= 24 && w.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_');
    if ok { w } else { "?" }
}

impl PhaseClock {
    pub(crate) fn new() -> Self { Self::starting(Instant::now()) }
    fn starting(start: Instant) -> Self {
        Self { start, first: None, last: None, bytes: 0, kept: 0, files: 0, retries: 0, retry_bytes: 0, pauses: 0, paused: Duration::ZERO }
    }

    /// The first payload byte is leaving now (a piece or a stream starts). Only the first call counts.
    pub(crate) fn sending(&mut self) { self.sending_at(Instant::now()) }
    fn sending_at(&mut self, now: Instant) { self.first.get_or_insert(now); }

    /// `n` payload bytes went through now.
    pub(crate) fn took(&mut self, n: u64) { self.took_at(n, Instant::now()) }
    fn took_at(&mut self, n: u64, now: Instant) {
        if n == 0 { return; }
        self.first.get_or_insert(now);
        self.last = Some(now);
        self.bytes += n;
    }

    /// One file of `n` bytes is complete and kept at the destination.
    pub(crate) fn kept(&mut self, n: u64) { self.kept += n; self.files += 1; }

    /// `n` bytes had to be asked for or sent a second time.
    pub(crate) fn retried(&mut self, n: u64) { self.retries += 1; self.retry_bytes += n; }

    /// Build 79 (NX079-06): the job stood still `times` times, for `long` in all.
    pub(crate) fn paused(&mut self, times: u32, long: Duration) {
        self.pauses = times;
        self.paused = long;
    }

    /// `prep_ms` start to first byte, `xfer_ms` first to last byte, `final_ms` last byte to the end,
    /// `total_ms` their sum. With no payload byte everything counts as preparation.
    /// Build 79 (NX079-06): the time a job was paused is in none of them. It is taken from the copy, where a
    /// pause nearly always is, and only what doesn't fit there from the rest.
    fn split(&self, end: Instant) -> (u64, u64, u64, u64) {
        let ms = |a: Instant, b: Instant| b.saturating_duration_since(a).as_millis() as u64;
        let whole = ms(self.start, end);
        let paused = (self.paused.as_millis() as u64).min(whole);
        let total = whole - paused;
        match (self.first, self.last) {
            (Some(first), Some(last)) => {
                let (prep, xfer) = (ms(self.start, first), ms(first, last.max(first)));
                let xfer = xfer.saturating_sub(paused);
                let prep = prep.min(total - xfer.min(total));
                let xfer = xfer.min(total);
                (prep, xfer, total - prep - xfer, total)
            }
            _ => (total, 0, 0, total),
        }
    }

    /// The `transfer_timing` record, written once when the job ends however it ends.
    pub(crate) fn record(&self, job: &str, facts: &TimingFacts) {
        crate::nxlog::event("transfer_timing", job, self.fields(job, facts, Instant::now()));
    }

    fn fields(&self, job: &str, facts: &TimingFacts, end: Instant) -> serde_json::Value {
        let (prep, xfer, fin, total) = self.split(end);
        let mut v = serde_json::json!({
            "timing_v": 2,
            "kind": facts.kind, "outcome": facts.outcome, "transport": facts.route.transport,
            "engine": facts.engine, "initiator": facts.initiator, "route_seq": facts.route.seq,
            "route_changes": facts.route.changes, "switches": facts.route.changes, "waits": facts.route.waits,
            "bytes": self.kept, "files": self.files, "retries": self.retries, "retry_bytes": self.retry_bytes,
            "prep_ms": prep, "xfer_ms": xfer, "final_ms": fin, "total_ms": total,
            "verified": facts.verified && facts.outcome == "done",
            "profile": if facts.tuning.profile.is_empty() { "default" } else { facts.tuning.profile },
            "adaptive": facts.tuning.adaptive,
            "chunk_req": if facts.tuning.chunk_req == 0 { facts.chunk } else { facts.tuning.chunk_req },
            "chunk_eff": facts.chunk,
            "workers_req": if facts.tuning.workers_req == 0 { facts.workers } else { facts.tuning.workers_req },
            "workers_eff": facts.workers,
            "workload": workload_word(&facts.tuning.workload),
        });
        // Build 76 (NX076-05): the sizes an adaptive job used, its changes and waits for memory.
        if facts.tuning.adaptive {
            v["chunk_sizes"] = serde_json::json!(facts.tuning.sizes);
            v["adapt_changes"] = serde_json::Value::from(facts.tuning.changes);
        }
        if facts.tuning.pressure > 0 {
            v["pressure"] = serde_json::Value::from(facts.tuning.pressure);
        }
        // Build 79 (NX079-06): only when it was paused, so every other record stays as it was.
        if self.pauses > 0 {
            v["pauses"] = serde_json::Value::from(self.pauses);
            v["paused_ms"] = serde_json::Value::from(self.paused.as_millis() as u64);
        }
        if facts.tuning.revalidated {
            v["revalidated"] = serde_json::Value::Bool(true);
        }
        if let Some(trial) = facts.tuning.trial.as_deref().filter(|t| crate::fs_ops::valid_id(t)) {
            v["trial"] = serde_json::Value::from(trial);
        }
        // The job's own random id doubles as the run id; anything that isn't one is left out.
        if !crate::nxlog::op(job).is_empty() {
            v["run"] = serde_json::Value::from(job.to_ascii_lowercase());
        }
        if let Some(b) = facts.peer_build {
            v["peer_build"] = serde_json::Value::from(b);
        }
        v
    }
}

/// Build 76 (NX076-01): the build number at the end of a version such as `2.0.76`.
pub(crate) fn build_number(version: &str) -> Option<u64> {
    let number = crate::self_update::named_version(version).unwrap_or(version);
    let last = number.trim().rsplit('.').next()?;
    if last.is_empty() || last.len() > 6 { return None; }
    last.parse().ok()
}

/// Build 76 (NX076-01): the most routes a record lists; a longer history ends in `more`.
const ROUTE_SEQ_MAX: usize = 5;

fn route_seq(route: &[&'static str]) -> String {
    if route.len() <= ROUTE_SEQ_MAX + 1 {
        return route.join("_");
    }
    let mut head: Vec<&str> = route[..ROUTE_SEQ_MAX].to_vec();
    head.push("more");
    head.join("_")
}

// A guard makes every early end terminal, including socket and disk failures.
struct SaveEnds(Arc<SaveJob>);
impl Drop for SaveEnds {
    fn drop(&mut self) {
        let mut p = self.0.lock();
        if p.active() { p.state = if p.cancel { "cancelled" } else { "failed" }; }
        let (pauses, paused) = p.pauses();
        crate::nxlog::event("save_end",&p.id,serde_json::json!({
            "state":p.state,"item":p.index,"count":p.count,"saved":p.saved,"bytes":p.bytes,"expected":p.total,
            "cancel_requested":p.cancel,"control":p.cancel_by,"pauses":pauses,"paused_ms":paused.as_millis() as u64
        }));
    }
}

/// Build 75 review (MED-03): the link the save is on now, with the iPhone's id for Wi-Fi, so the
/// progress the iPhone shows (and its screen kept awake) follows the save to Wi-Fi and back.
type SharedLink = Arc<Mutex<(IphoneLink, Option<String>)>>;

/// How often the iPhone hears about a save: while it moves, and while it stands still.
const REPORT_EVERY: Duration = Duration::from_millis(500);
const REPORT_PAUSED: Duration = Duration::from_secs(3);
/// Build 79 (NX079-04): how long the last report is sent again until the iPhone says it has it.
const REPORT_LAST: Duration = Duration::from_secs(10 * 60);

// A separate connection reports the receiver's real byte count to the phone.
// Never block the data-transfer thread on UI telemetry; older phones may return 404.
/// Build 79 (NX079-04): a report goes over the save's own link, or over the other one when that is down, so a
/// Cancel pressed on the iPhone gets here while the copy is still looking for its way.
fn report_save_progress(cfg: Arc<UsbBridgeConfig>, status: Arc<RwLock<UsbStatusSnapshot>>, link: SharedLink, pin: Arc<Mutex<String>>, save: Arc<SaveJob>) {
    let connect = || {
        let env = LiveRoutes { cfg: &cfg, status: &status };
        let (link, id) = link.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let first = env.connect(link, id.as_deref());
        if first.is_ok() { return first; }
        let other = match (link, &id) {
            (IphoneLink::Usb(_), Some(id)) if env.wifi_present(id) => IphoneLink::Wifi,
            (IphoneLink::Wifi, Some(id)) => match env.usb() {
                Some((device, Some(there))) if there == *id => IphoneLink::Usb(device),
                _ => return first,
            },
            // Plugged in again it has another number.
            (IphoneLink::Usb(old), None) => match env.usb() { Some((device, _)) if device != old => IphoneLink::Usb(device), _ => return first },
            _ => return first,
        };
        env.connect(other, id.as_deref())
    };
    report_progress_over(&connect, &|| pin.lock().unwrap_or_else(|p| p.into_inner()).clone(), &save, REPORT_EVERY, REPORT_LAST);
}

/// What an iPhone app of Build 79 answers a report with: the save it is about, its own Cancel for it, and
/// that it has the last report.
#[derive(Debug, Default, PartialEq)]
struct ReportReply {
    job: String,
    cancel: String,
    last: bool,
}

impl ReportReply {
    fn parse(body: &[u8]) -> ReportReply {
        let v: serde_json::Value = serde_json::from_slice(body).unwrap_or_default();
        let id = |k: &str| v[k].as_str().filter(|s| !crate::nxlog::op(s).is_empty()).unwrap_or("").to_string();
        ReportReply { job: id("job"), cancel: id("cancel"), last: v["last"].as_bool() == Some(true) }
    }
}

fn report_progress_over(
    connect: &dyn Fn() -> Result<UsbStream, String>,
    pin: &dyn Fn() -> String,
    save: &SaveJob,
    every: Duration,
    last_for: Duration,
) {
    let mut ended: Option<Instant> = None;
    loop {
        let (target, id, active, knows, paused) = {
            let mut p = save.lock();
            (p.report_target(), p.id.clone(), p.active(), p.knows, p.state == "paused")
        };
        let result = (|| -> io::Result<(u16, Vec<u8>)> {
            let mut stream = connect().map_err(io::Error::other)?;
            let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
            let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
            write!(stream, "POST {target} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: {}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", pin())?;
            stream.flush()?;
            read_iphone_answer(BufReader::new(stream)).map_err(io::Error::other)
        })();
        // An answer counts only for the save it names; an iPhone that is told about another one can't stop this.
        let reply = match &result { Ok((200, body)) if knows => ReportReply::parse(body), _ => ReportReply::default() };
        if reply.job == id && !reply.cancel.is_empty() { save.cancel("iphone", &reply.cancel); }
        if matches!(result, Ok((404, _))) || (!knows && matches!(result, Ok((401, _)))) { return; }
        if active {
            // Seldom while nothing moves, and while the iPhone turns this PC's key down (it notes each time).
            let slow = paused || matches!(result, Ok((401, _)));
            thread::sleep(if slow { every.max(REPORT_PAUSED.min(every * 6)) } else { every });
            continue;
        }
        // Over. An older iPhone gets the last report once, as before; a newer one says when it has it.
        if !knows || (reply.job == id && reply.last) { return; }
        let since = *ended.get_or_insert_with(Instant::now);
        if since.elapsed() >= last_for {
            crate::nxlog::event("save_last_report_lost", &id, serde_json::json!({}));
            return;
        }
        thread::sleep(every.max(Duration::from_secs(2).min(every * 4)));
    }
}

const UI_COOKIE: &str = "nx_ui";

pub struct UsbBridge {
    ui_addr: SocketAddr,
    shutdown: Arc<AtomicBool>,
    #[cfg(test)]
    status: Arc<RwLock<UsbStatusSnapshot>>,
    #[cfg(test)]
    reverse_ready: Arc<AtomicUsize>,
}

impl UsbBridge {
    pub fn start(ui_bind: &str, cfg: UsbBridgeConfig) -> io::Result<Self> {
        let listener = TcpListener::bind(ui_bind)?;
        let ui_addr = listener.local_addr()?;
        crate::preview_spool::sweep(&cfg.shared_root.read().unwrap());
        let shutdown = Arc::new(AtomicBool::new(false));
        let ui = Arc::new(UiSession {
            previews: Default::default(),
            unlock_generation: AtomicUsize::new(0),
            shutdown: shutdown.clone(),
            secret: generate_hex_id()?,
            port: ui_addr.port(),
            trust_revision: AtomicUsize::new(0),
            wifi_refresh: AtomicBool::new(false),
            wifi_wish: Mutex::new(None),
            pin: RwLock::new(None),
            save: Mutex::new(None),
            jobs: crate::pc_files::new_jobs(),
            book: Mutex::new(crate::my_devices::Book::load(crate::my_devices::Book::beside(cfg.config_path.as_ref()))),
        });
        let status = Arc::new(RwLock::new(UsbStatusSnapshot::default()));
        let reverse_ready = Arc::new(AtomicUsize::new(0));
        let cfg = Arc::new(cfg);

        ui.observe_trust(&cfg, &status);
        // 1. USB watcher thread.
        {
            let cfg_w = cfg.clone();
            let st_w = status.clone();
            let stop_w = shutdown.clone();
            let ui_w = ui.clone();
            thread::spawn(move || usb_watcher_loop(cfg_w, st_w, stop_w, ui_w));
        }

        // 2. Pooled reverse-USB tunnel worker threads (Direction 2: iPhone -> Windows PC).
        for worker_idx in 0..REVERSE_POOL_SIZE {
            let cfg_r = cfg.clone();
            let st_r = status.clone();
            let ready_r = reverse_ready.clone();
            let stop_r = shutdown.clone();
            thread::spawn(move || reverse_worker_loop(worker_idx, cfg_r, st_r, ready_r, stop_r));
        }

        // 3. Localhost Dashboard + Streaming Proxy HTTP server.
        {
            let cfg_s = cfg.clone();
            let st_s = status.clone();
            let ready_s = reverse_ready.clone();
            let stop_s = shutdown.clone();
            let ui_s = ui.clone();
            thread::spawn(move || {
                let _ = listener.set_nonblocking(false);
                for incoming in listener.incoming() {
                    if stop_s.load(Ordering::Relaxed) {
                        break;
                    }
                    if let Ok(stream) = incoming {
                        let cfg_c = cfg_s.clone();
                        let st_c = st_s.clone();
                        let ready_c = ready_s.clone();
                        let ui_c = ui_s.clone();
                        thread::spawn(move || {
                            let _ = handle_ui_connection(stream, cfg_c, st_c, ready_c, ui_c);
                        });
                    }
                }
            });
        }

        Ok(Self {
            ui_addr,
            shutdown,
            #[cfg(test)]
            status,
            #[cfg(test)]
            reverse_ready,
        })
    }

    pub fn ui_addr(&self) -> SocketAddr {
        self.ui_addr
    }

    pub fn shutdown_handle(&self) -> Arc<AtomicBool> {
        self.shutdown.clone()
    }

    #[cfg(test)]
    pub fn status_snapshot(&self) -> UsbStatusSnapshot {
        self.status.read().unwrap().clone()
    }

    #[cfg(test)]
    pub fn reverse_ready_count(&self) -> usize {
        self.reverse_ready.load(Ordering::Relaxed)
    }
}

/// Checks if an existing Companion instance is already serving on `127.0.0.1:<ui_port>`.
pub fn is_existing_instance_running(ui_port: u16) -> bool {
    let Ok(addr) = format!("127.0.0.1:{ui_port}").parse::<SocketAddr>() else {
        return false;
    };
    let Ok(mut s) = TcpStream::connect_timeout(&addr, Duration::from_millis(350)) else {
        return false;
    };
    let _ = s.set_read_timeout(Some(Duration::from_millis(500)));
    let _ = s.set_write_timeout(Some(Duration::from_millis(500)));
    let req = format!(
        "GET /_nx_ui/health HTTP/1.1\r\nHost: 127.0.0.1:{ui_port}\r\nConnection: close\r\n\r\n"
    );
    if s.write_all(req.as_bytes()).is_err() {
        return false;
    }
    let mut buf = Vec::new();
    let _ = s.read_to_end(&mut buf);
    let text = String::from_utf8_lossy(&buf);
    text.contains("200 OK") && text.contains("\"ok\":true")
}

// MARK: - USB Device Watcher & Reverse Tunnel Pool

fn probe_iphone_ping(transport: &UsbTransport, device_id: u32) -> Option<(String, PhoneCaps)> {
    let mut s = connect_device_port(transport, device_id, DEFAULT_IPHONE_USB_PORT).ok()?;
    let _ = s.set_read_timeout(Some(Duration::from_secs(4)));
    let _ = s.set_write_timeout(Some(Duration::from_secs(4)));
    s.write_all(b"GET /_nx_usb/ping HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n")
        .ok()?;
    s.flush().ok()?;
    probe_identity(s)
}

// A partial status line, truncated JSON or an error page containing "200"
// must not make a sleeping phone look available.
fn probe_identity(stream: impl Read) -> Option<(String, PhoneCaps)> {
    let (code, body) = read_iphone_answer(BufReader::new(stream.take(64 * 1024))).ok()?;
    if code != 200 { return None; }
    let (version, caps) = PhoneCaps::parse(std::str::from_utf8(&body).ok()?);
    Some((version.filter(|v| !v.is_empty())?, caps))
}

/// Build 75 review (FIX-04): what the iPhone connected over Wi-Fi offers, asked again every
/// `WIFI_CAPS_REFRESH` (its server epoch changes when the app restarts).
const WIFI_CAPS_REFRESH: Duration = Duration::from_secs(15);

#[derive(Default)]
struct WifiCaps {
    reachable: bool,
    known: Option<(String, PhoneCaps, Instant)>,
}

impl WifiCaps {
    /// The caps for the iPhone with tunnel id `id`. `probe` asks it (None when it could not be reached);
    /// an answer from another iPhone is never taken for this one.
    fn for_phone(&mut self, id: &str, now: Instant, probe: impl FnOnce() -> Option<PhoneCaps>) -> PhoneCaps {
        if let Some((known_id, caps, at)) = &self.known {
            // A failed refresh must not become a cache hit on the next poll.
            if self.reachable && known_id == id && now.saturating_duration_since(*at) < WIFI_CAPS_REFRESH {
                return caps.clone();
            }
        }
        let fresh = probe().filter(|c| c.phone_id.as_deref().is_none_or(|p| p == id));
        self.reachable = fresh.is_some();
        let caps = match fresh {
            Some(mut caps) => {
                caps.phone_id = Some(id.to_string());
                caps
            }
            // Not reached this time: keep what this same iPhone said before, and ask again next round.
            None => match &self.known {
                Some((known_id, caps, _)) if known_id == id => return caps.clone(),
                _ => PhoneCaps { phone_id: Some(id.to_string()), ..PhoneCaps::default() },
            },
        };
        self.known = Some((id.to_string(), caps.clone(), now));
        caps
    }
}

/// Asks `/_nx_usb/caps` through a connection from `open` (the Wi-Fi tunnel), 4 s at most each way.
fn probe_caps_over(open: impl FnOnce() -> Option<TcpStream>) -> Option<PhoneCaps> {
    let mut s = open()?;
    let _ = s.set_read_timeout(Some(Duration::from_secs(4)));
    let _ = s.set_write_timeout(Some(Duration::from_secs(4)));
    s.write_all(b"GET /_nx_usb/caps HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n").ok()?;
    s.flush().ok()?;
    probe_identity(s).map(|(_, caps)| caps)
}

// Collapse a burst of stale listings into one fresh probe on the watcher.
// Leave a request pending during the minimum interval. Healthy polls keep their normal TTL.
fn take_wifi_refresh(pending: &AtomicBool, last: &mut Option<Instant>, now: Instant) -> bool {
    if last.is_some_and(|at| now.saturating_duration_since(at) < Duration::from_secs(2)) ||
        !pending.swap(false, Ordering::AcqRel) { return false; }
    *last = Some(now);
    true
}

fn usb_watcher_loop(
    cfg: Arc<UsbBridgeConfig>,
    status: Arc<RwLock<UsbStatusSnapshot>>,
    shutdown: Arc<AtomicBool>,
    ui: Arc<UiSession>,
) {
    let poll_ms = match cfg.transport {
        UsbTransport::Loopback { .. } => 150,
        UsbTransport::Usbmuxd => 1200,
    };
    let mut consecutive_ping_misses: u8 = 0;
    let mut wifi_caps = WifiCaps::default();
    let mut last_refresh = None;
    while !shutdown.load(Ordering::Relaxed) {
        let prev = status.read().unwrap().clone();
        if take_wifi_refresh(&ui.wifi_refresh, &mut last_refresh, Instant::now())
            || prev.link != "wifi" || prev.state != "connected" || cfg.phone_tunnels.cooling()
            || prev.phone.phone_id.as_ref().is_some_and(|id| !cfg.phone_tunnels.has_tunnel(id)) {
            wifi_caps.reachable = false;
        }
        let next = match list_usb_devices(&cfg.transport) {
            Err(UsbError::NoDriver(msg)) => {
                consecutive_ping_misses = 0;
                UsbStatusSnapshot {
                    browse_reachable: false,
                    state: "no_driver".to_string(),
                    detail: msg,
                    device_id: None,
                    device_serial: None,
                    iphone_version: None,
                    link: "usb",
                    cable_too: false,
                    phone: PhoneCaps::default(),
                }
            }
            Err(_) => {
                consecutive_ping_misses = 0;
                UsbStatusSnapshot {
                    browse_reachable: false,
                    state: "waiting_for_iphone".to_string(),
                    detail: String::new(),
                    device_id: None,
                    device_serial: None,
                    iphone_version: None,
                    link: "usb",
                    cable_too: false,
                    phone: PhoneCaps::default(),
                }
            }
            Ok(devices) if devices.is_empty() => {
                consecutive_ping_misses = 0;
                UsbStatusSnapshot {
                    browse_reachable: false,
                    state: "waiting_for_iphone".to_string(),
                    detail: String::new(),
                    device_id: None,
                    device_serial: None,
                    iphone_version: None,
                    link: "usb",
                    cable_too: false,
                    phone: PhoneCaps::default(),
                }
            }
            Ok(devices) => {
                // Prefer the first attached USB device that answers /_nx_usb/ping.
                let mut found: Option<UsbStatusSnapshot> = None;
                for dev in &devices {
                    if let Some((ver, phone)) = probe_iphone_ping(&cfg.transport, dev.device_id) {
                        found = Some(UsbStatusSnapshot {
                            browse_reachable: true,
                            state: "connected".to_string(),
                            detail: format!("NewExplorer {ver} over USB"),
                            device_id: Some(dev.device_id),
                            device_serial: Some(dev.serial.clone()),
                            iphone_version: Some(ver),
                            link: "usb",
                            cable_too: false,
                            phone,
                        });
                        break;
                    }
                }
                if let Some(conn) = found {
                    consecutive_ping_misses = 0;
                    conn
                } else if prev.state == "connected"
                    && prev
                        .device_id
                        .is_some_and(|id| devices.iter().any(|d| d.device_id == id))
                    && consecutive_ping_misses < 2
                {
                    // Avoid flickering out of "connected" if a heavy transfer briefly delays ping.
                    consecutive_ping_misses = consecutive_ping_misses.saturating_add(1);
                    UsbStatusSnapshot { browse_reachable: false, ..prev }
                } else {
                    consecutive_ping_misses = 0;
                    UsbStatusSnapshot {
                        browse_reachable: false,
                        state: "waiting_for_app".to_string(),
                        detail: "Open NewExplorer on your iPhone and choose Start USB Cable Mode there.".to_string(),
                        device_id: Some(devices[0].device_id),
                        device_serial: Some(devices[0].serial.clone()),
                        iphone_version: None,
                        link: "usb",
                        cable_too: false,
                        phone: PhoneCaps::default(),
                    }
                }
            }
        };
        // Build 85: Wi-Fi was chosen in the window with the cable in. It stays until the cable is chosen or pulled out, or
        // until this iPhone isn't here over Wi-Fi any more.
        let chosen = {
            let mut wish = ui.wifi_wish.lock().unwrap_or_else(|p| p.into_inner());
            let keep = wish.as_ref().is_some_and(|id| next.state == "connected" && next.phone.phone_id.as_ref() == Some(id) && cfg.phone_tunnels.is_linked(id));
            if !keep { *wish = None; }
            keep.then(|| next.clone())
        };
        let over_wifi = match &chosen {
            Some(cable) => cfg.phone_tunnels.present_as(cable.phone.phone_id.as_deref().unwrap_or("")),
            None => cfg.phone_tunnels.present_phone(),
        };
        // No iPhone answering over the cable: use one that left connections here over Wi-Fi.
        let next = if next.state != "connected" || chosen.is_some() {
            match over_wifi {
                Some(phone) => UsbStatusSnapshot {
                    state: "connected".to_string(),
                    detail: format!("NewExplorer {} on {} over Wi-Fi", phone.version, phone.name),
                    // The cable stays known, because the iPhone may still use it for its own way to this PC.
                    device_id: chosen.as_ref().and_then(|c| c.device_id),
                    device_serial: chosen.as_ref().and_then(|c| c.device_serial.clone()),
                    cable_too: chosen.is_some(),
                    iphone_version: Some(phone.version),
                    link: "wifi",
                    // Build 75 review (FIX-04): what this iPhone offers, asked over Wi-Fi too, so photo
                    // previews and moving back onto the cable work when it is connected over Wi-Fi.
                    phone: wifi_caps.for_phone(&phone.id, Instant::now(), || {
                        if !cfg.phone_tunnels.has_tunnel(&phone.id) { return None; }
                        probe_caps_over(|| cfg.phone_tunnels.open_from(&phone.id))
                    }),
                    browse_reachable: wifi_caps.reachable,
                },
                None => next,
            }
        } else {
            next
        };
        // Build 76 review (B76-03): a cable session for an iPhone that isn't paired lasts only while it
        // stays on the cable and the window stays unlocked with its PIN.
        let on_cable = (next.state == "connected" && next.link == "usb").then(|| next.phone.phone_id.clone()).flatten();
        cfg.phone_tunnels.sync_usb_session(on_cable.as_deref());
        {
            let mut old = status.write().unwrap();
            if old.browse_reachable != next.browse_reachable || old.link != next.link {
                crate::nxlog::event("phone_probe", "", serde_json::json!({
                    "transport": next.link, "reachable": next.browse_reachable
                }));
            }
            if old.state != next.state || old.device_serial != next.device_serial ||
                old.phone.phone_id != next.phone.phone_id || old.phone.server_epoch != next.phone.server_epoch {
                ui.previews.clear();
            }
            *old = next;
        }
        note_devices(&ui, &cfg, &status);
        thread::sleep(Duration::from_millis(poll_ms));
    }
    ui.previews.clear();
}

/// Build 85: which trusted iPhones are here now, for "Last seen" in My devices.
fn note_devices(ui: &UiSession, cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>) {
    let st = status.read().unwrap_or_else(|p| p.into_inner()).clone();
    let on_cable = phone_on_cable(&st);
    let approved: Vec<(String, String)> = cfg.phone_tunnels.trusted_devices().0.into_iter()
        .filter(|d| d.state == crate::trust::PairState::Approved).map(|d| (d.pairing_id, d.phone_id)).collect();
    let here: Vec<crate::my_devices::Here> = approved.iter().filter_map(|(pairing, phone)| {
        if on_cable.as_deref() == Some(phone) && !st.cable_too {
            return Some(crate::my_devices::Here { pairing, way: "usb", app: st.iphone_version.clone() });
        }
        cfg.phone_tunnels.is_present(phone).then(|| crate::my_devices::Here { pairing, way: "wifi", app: cfg.phone_tunnels.version_of(phone) })
    }).collect();
    let trusted: Vec<String> = approved.iter().map(|(p, _)| p.clone()).collect();
    ui.book.lock().unwrap_or_else(|p| p.into_inner()).tick(&trusted, &here, crate::my_devices::now());
}

/// The iPhone whose app answers over the cable, by its id.
fn phone_on_cable(st: &UsbStatusSnapshot) -> Option<String> {
    (st.state == "connected" && (st.link == "usb" || st.cable_too)).then(|| st.phone.phone_id.clone()).flatten()
}

fn reverse_worker_loop(
    worker_idx: usize,
    cfg: Arc<UsbBridgeConfig>,
    status: Arc<RwLock<UsbStatusSnapshot>>,
    reverse_ready: Arc<AtomicUsize>,
    shutdown: Arc<AtomicBool>,
) {
    // Stagger initial connection attempts slightly to avoid burst contention.
    thread::sleep(Duration::from_millis((worker_idx as u64) * 35));
    let retry_ms = match cfg.transport {
        UsbTransport::Loopback { .. } => 120,
        UsbTransport::Usbmuxd => 900,
    };

    while !shutdown.load(Ordering::Relaxed) {
        let device_id = {
            let st = status.read().unwrap();
            if st.state == "connected" || st.state == "waiting_for_app" {
                st.device_id
            } else {
                None
            }
        };
        let Some(dev_id) = device_id else {
            thread::sleep(Duration::from_millis(retry_ms));
            continue;
        };

        let Ok(mut usb_stream) =
            connect_device_port(&cfg.transport, dev_id, DEFAULT_REVERSE_USB_PORT)
        else {
            thread::sleep(Duration::from_millis(retry_ms));
            continue;
        };

        let greeting = reverse_greeting(&cfg);
        if usb_stream.write_all(greeting.as_bytes()).is_err() || usb_stream.flush().is_err() {
            thread::sleep(Duration::from_millis(retry_ms));
            continue;
        }

        // Wait in standby pool until iPhone sends 0x01 ("GO") to claim this USB channel.
        reverse_ready.fetch_add(1, Ordering::SeqCst);
        let _ = usb_stream.set_read_timeout(Some(Duration::from_secs(2)));
        let mut trigger = [0u8; 1];
        let mut triggered = false;
        while !shutdown.load(Ordering::Relaxed) {
            match usb_stream.read(&mut trigger) {
                Ok(1) if trigger[0] == 0x01 => {
                    triggered = true;
                    break;
                }
                Ok(1) if trigger[0] == 0x00 => {
                    // Keepalive byte from iPhone.
                    continue;
                }
                Ok(0) => break, // iPhone closed standby socket.
                Ok(_) => break,
                Err(e)
                    if e.kind() == io::ErrorKind::WouldBlock
                        || e.kind() == io::ErrorKind::TimedOut =>
                {
                    // Build 76 review (B76-03): a cable session started or ended, so this waiting
                    // connection carries an old greeting. Close it; the iPhone takes the new one.
                    if reverse_greeting(&cfg) != greeting {
                        break;
                    }
                    continue;
                }
                Err(_) => break,
            }
        }
        reverse_ready.fetch_sub(1, Ordering::SeqCst);

        if !triggered || shutdown.load(Ordering::Relaxed) {
            thread::sleep(Duration::from_millis(retry_ms));
            continue;
        }

        // Hand off the active splice to a dedicated thread so this worker IMMEDIATELY replenishes
        // a fresh standby USB connection (preventing pool starvation under HTTP/1.1 keep-alive).
        struct SpliceGuard(&'static AtomicUsize);
        impl Drop for SpliceGuard {
            fn drop(&mut self) {
                self.0.fetch_sub(1, Ordering::SeqCst);
            }
        }
        static ACTIVE_SPLICES: AtomicUsize = AtomicUsize::new(0);
        let dav_addr = cfg.local_dav_addr;
        let cable_line = cfg.cable.line();
        if ACTIVE_SPLICES.load(Ordering::Relaxed) < 64 {
            ACTIVE_SPLICES.fetch_add(1, Ordering::SeqCst);
            thread::spawn(move || {
                let _guard = SpliceGuard(&ACTIVE_SPLICES);
                let _ = usb_stream.set_read_timeout(Some(Duration::from_secs(300)));
                let _ = usb_stream.set_write_timeout(Some(Duration::from_secs(300)));
                if let Ok(mut local) = TcpStream::connect_timeout(&dav_addr, Duration::from_secs(5)) {
                    let _ = local.set_nodelay(true);
                    let _ = local.set_read_timeout(Some(Duration::from_secs(300)));
                    let _ = local.set_write_timeout(Some(Duration::from_secs(300)));
                    // Build 84: before the first byte of the iPhone, so the server knows that this is the cable.
                    if local.write_all(&cable_line).is_ok() {
                        splice_usb_and_tcp(usb_stream, local);
                    }
                }
            });
        }
    }
}

/// The first line on each reverse connection. Build 76 review (B76-03): `NX-REV 2 <pc name, base64>
/// <Wi-Fi password> <certificate fingerprint or -> <cable session grant or ->`. The password alone only
/// lets the iPhone pair; a paired iPhone uses its own grant for this fingerprint, and one that isn't
/// paired uses the cable session made while the Companion window is unlocked with its PIN.
fn reverse_greeting(cfg: &UsbBridgeConfig) -> String {
    let host_b64 = base64_encode(cfg.hostname.as_bytes());
    let fingerprint = if cfg.lan_fingerprint.is_empty() { "-".to_string() } else { cfg.lan_fingerprint.clone() };
    let session = cfg.phone_tunnels.usb_session_grant().unwrap_or_else(|| "-".to_string());
    format!("NX-REV 2 {host_b64} {} {fingerprint} {session}\r\n", cfg.reverse_token)
}

fn splice_usb_and_tcp(mut usb_r: UsbStream, mut tcp_w: TcpStream) {
    let Ok(mut usb_w) = usb_r.try_clone() else {
        return;
    };
    let Ok(mut tcp_r) = tcp_w.try_clone() else {
        return;
    };
    let usb_stop = usb_r.try_clone().ok();
    let tcp_stop = tcp_w.try_clone().ok();

    let h = thread::spawn(move || {
        let mut buf = vec![0u8; SPLICE_BUF];
        let mut had_error = false;
        loop {
            match tcp_r.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => {
                    if usb_w.write_all(&buf[..n]).is_err() {
                        had_error = true;
                        break;
                    }
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => {
                    had_error = true;
                    break;
                }
            }
        }
        let _ = usb_w.flush();
        if let Some(u) = usb_stop {
            if had_error {
                u.shutdown_both();
            } else {
                // Clean half-close so rotated Connection: close HTTP responses finish without RST.
                u.shutdown_write();
            }
        }
    });

    let mut buf = vec![0u8; SPLICE_BUF];
    let mut had_error = false;
    loop {
        match usb_r.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if tcp_w.write_all(&buf[..n]).is_err() {
                    had_error = true;
                    break;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => {
                had_error = true;
                break;
            }
        }
    }
    let _ = tcp_w.flush();
    if let Some(t) = tcp_stop {
        let mode = if had_error {
            std::net::Shutdown::Both
        } else {
            std::net::Shutdown::Write
        };
        let _ = t.shutdown(mode);
    }
    let _ = h.join();
}

// MARK: - Localhost Dashboard & Streaming HTTP/WebDAV Proxy Server

fn has_session_cookie(head: &HttpRequestHead, secret: &str) -> bool {
    head.header("cookie")
        .map(|cookies| {
            cookies.split(';').any(|part| {
                part.trim()
                    .strip_prefix(UI_COOKIE)
                    .and_then(|rest| rest.strip_prefix('='))
                    .map(|value| constant_time_eq(value.trim().as_bytes(), secret.as_bytes()))
                    .unwrap_or(false)
            })
        })
        .unwrap_or(false)
}

const EXPIRED_UI: &str = "Open NewExplorer Companion from its tray icon to use the dashboard.";

/// Who may use the dashboard. The page itself, the health probe and the WebDAV mount (which signs
/// in to the iPhone with the PIN) need no cookie; everything else needs this Companion's cookie.
fn ui_request_allowed(head: &HttpRequestHead, ui: &UiSession) -> Result<(), &'static str> {
    let own = |value: &str, scheme: &str| {
        let v = value.trim().to_ascii_lowercase();
        v == format!("{scheme}127.0.0.1:{}", ui.port) || v == format!("{scheme}localhost:{}", ui.port)
    };
    if !head.header("host").map(|h| own(h, "")).unwrap_or(false) {
        return Err("This dashboard only answers at http://127.0.0.1 on this PC.");
    }
    if let Some(origin) = head.header("origin") {
        if !own(origin, "http://") {
            return Err("Requests from other websites are not allowed.");
        }
    }
    let page = head.method == "GET"
        && (head.path == "/" || head.path == "/index.html" || head.path == "/app" || head.path.starts_with("/app/"));
    let cross_site = head
        .header("sec-fetch-site")
        .map(|v| v.trim().eq_ignore_ascii_case("cross-site"))
        .unwrap_or(false);
    if cross_site && !page {
        return Err("Requests from other websites are not allowed.");
    }
    let open = page
        || (head.method == "GET" && head.path == "/_nx_ui/health")
        || head.path.starts_with("/iphone/dav");
    if open || has_session_cookie(head, &ui.secret) {
        Ok(())
    } else {
        Err(EXPIRED_UI)
    }
}

fn handle_ui_connection(
    stream: TcpStream,
    cfg: Arc<UsbBridgeConfig>,
    status: Arc<RwLock<UsbStatusSnapshot>>,
    reverse_ready: Arc<AtomicUsize>,
    ui: Arc<UiSession>,
) -> io::Result<()> {
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(120)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(120)));

    let mut writer = stream.try_clone()?;
    let mut reader = BufReader::with_capacity(64 * 1024, stream);

    let Some(head) = read_request_head(&mut reader)? else {
        return Ok(());
    };

    if let Err(message) = ui_request_allowed(&head, &ui) {
        if head.content_length().unwrap_or(0) <= crate::protocol::MAX_SMALL_BODY_BYTES as u64 {
            let _ = read_small_body(&mut reader, &head);
        }
        return write_resp(
            &mut writer,
            403,
            "Forbidden",
            "text/plain; charset=utf-8",
            message.as_bytes(),
            if message == EXPIRED_UI { &[("X-NX-UI-Session", "expired")] } else { &[] },
        );
    }

    if let Some(expected) = head.header("x-nx-browse") {
        if expected.is_empty() || expected != browse_id(&ui, &cfg, &status) {
            if head.content_length().unwrap_or(0) <= crate::protocol::MAX_SMALL_BODY_BYTES as u64 {
                let _ = read_small_body(&mut reader, &head);
            }
            return write_resp(&mut writer, 409, "Conflict", "text/plain", b"Connection changed. Refresh first.", &[]);
        }
    }

    // 1. Streaming proxy to iPhone USB HTTP/WebDAV Server (`127.0.0.1:27889`).
    if head.path.starts_with("/api/iphone/") || head.path == "/api/iphone" {
        let suffix = head.path.strip_prefix("/api/iphone").unwrap_or("/");
        let target_path = if suffix.is_empty() { "/" } else { suffix };
        let pin = window_credential(&ui, &cfg, &status);
        return proxy_to_iphone(&head, target_path, &mut reader, &mut writer, &cfg, &status, false, pin.as_deref(), &ui);
    }
    if head.path.starts_with("/iphone/dav") {
        // WebDAV apps sign in to the iPhone themselves (any user name, the PIN as password).
        let suffix = head.path.strip_prefix("/iphone").unwrap_or("/dav/");
        return proxy_to_iphone(&head, suffix, &mut reader, &mut writer, &cfg, &status, true, None, &ui);
    }

    // 2. The Companion window (Tauri) and its engine routes.
    if head.method == "GET" && (head.path == "/app" || head.path.starts_with("/app/")) {
        let _ = read_small_body(&mut reader, &head);
        return serve_app_asset(&mut writer, &head.path, &ui);
    }
    if head.method == "PUT" && head.path == "/_nx_ui/pc/write" {
        let r = crate::pc_files::receive_upload(&head, &mut reader);
        return write_reply(&mut writer, r);
    }
    if (head.method == "GET" || head.method == "HEAD") && head.path == "/_nx_ui/pc/file" {
        let _ = read_small_body(&mut reader, &head);
        return crate::viewer::serve_file(&head, &mut writer);
    }
    if head.method == "GET" && head.path == "/_nx_ui/pc/model" {
        let _ = read_small_body(&mut reader, &head);
        return crate::model3d::serve_model(&head, &mut writer);
    }
    // Build 69 (milestone 5): G-code and DXF for the viewer.
    if head.method == "GET" && head.path == "/_nx_ui/pc/gcode" {
        let _ = read_small_body(&mut reader, &head);
        return crate::gcode::serve(&head, &mut writer);
    }
    if head.method == "GET" && head.path == "/_nx_ui/pc/gcode-code" {
        let _ = read_small_body(&mut reader, &head);
        return crate::gcode::serve_code(&head, &mut writer);
    }
    // Build 70: the Print panel of a 3MF file.
    if head.method == "GET" && head.path == "/_nx_ui/pc/3mf-info" {
        let _ = read_small_body(&mut reader, &head);
        return crate::threemf::serve_info(&head, &mut writer);
    }
    if head.method == "GET" && head.path == "/_nx_ui/pc/3mf-pic" {
        let _ = read_small_body(&mut reader, &head);
        return crate::threemf::serve_picture(&head, &mut writer);
    }
    if head.method == "GET" && head.path == "/_nx_ui/pc/dxf" {
        let _ = read_small_body(&mut reader, &head);
        return crate::dxf::serve(&head, &mut writer);
    }
    if head.path.starts_with("/_nx_ui/pc/") {
        let body = read_small_body(&mut reader, &head)?;
        let r = crate::pc_files::route(&head, &body, &ui.jobs);
        return write_reply(&mut writer, r);
    }
    if head.path == "/_nx_ui/jobs" || head.path.starts_with("/_nx_ui/jobs/") {
        let body = read_small_body(&mut reader, &head)?;
        // Build 79 (NX079-06): going on with a copy to the iPhone needs the iPhone; without it the copy
        // stays paused instead of failing.
        let id = head.query.get("id").map(String::as_str).unwrap_or("");
        if head.path == "/_nx_ui/jobs/control" && head.query.get("action").is_some_and(|a| a == "resume")
            && ui.jobs.get(id).is_some_and(|j| j.sends_to_iphone()) && current_connected_device(&status).is_none() {
            let r = crate::pc_files::Reply { code: 409, content_type: "text/plain; charset=utf-8",
                body: b"The iPhone isn't connected. Connect it and press Resume. The copy stays paused.".to_vec() };
            return write_reply(&mut writer, r);
        }
        let r = crate::pc_files::jobs_route(&head, &body, &ui.jobs);
        return write_reply(&mut writer, r);
    }
    if head.path == "/_nx_ui/ui-settings" {
        let body = read_small_body(&mut reader, &head)?;
        let file = crate::config::AppConfig::default_config_path().with_file_name("ui-settings.json");
        let r = crate::pc_files::ui_settings_route(&head, &body, Some(&file));
        return write_reply(&mut writer, r);
    }
    if head.path == "/_nx_ui/leftovers" {
        // Build 79 (NX079-06): unfinished copies an earlier start of the Companion left in the shared folder.
        // The window shows how many and how large; their names and places stay here.
        let body = read_small_body(&mut reader, &head)?;
        let r = leftovers_route(&head.method, &body, crate::stages::stages());
        return write_reply(&mut writer, r);
    }
    if head.method == "POST" && head.path == "/_nx_ui/open-repo" {
        let _ = read_small_body(&mut reader, &head);
        return write_reply(&mut writer, crate::pc_files::open_repo_page());
    }
    if head.method == "GET" && head.path == "/_nx_ui/pair-qr" {
        let _ = read_small_body(&mut reader, &head);
        return match pairing_qr_svg(&cfg) {
            Some(svg) => write_resp(&mut writer, 200, "OK", "image/svg+xml", svg.as_bytes(), &[("Cache-Control", "no-store")]),
            None => write_resp(&mut writer, 404, "Not Found", "text/plain; charset=utf-8", b"Wi-Fi pairing isn't ready yet.", &[]),
        };
    }
    if head.method == "POST" && head.path == "/_nx_ui/send-to-iphone" {
        let body = read_small_body(&mut reader, &head)?;
        let pin = session_pin(&ui, &head, &cfg, &status);
        let r = start_send_to_iphone(&body, &cfg, &status, pin, &ui.jobs);
        return write_reply(&mut writer, r);
    }
    // Build 85: an error in this window's page. Numbers and known words only.
    if head.method == "POST" && head.path == "/_nx_ui/problem" {
        let body = read_small_body(&mut reader, &head)?;
        let r = match serde_json::from_slice::<serde_json::Value>(&body) {
            Ok(v) if v.is_object() => { crate::nxlog::window_problem(&v); crate::pc_files::Reply::json(serde_json::json!({ "ok": true })) }
            _ => crate::pc_files::Reply::err(400, "Not a problem."),
        };
        return write_reply(&mut writer, r);
    }
    // Build 80 (NX080-05): Send report, from this window. Only the window (its cookie) sets the folder.
    if head.path == "/_nx_ui/report" || head.path.starts_with("/_nx_ui/report/") {
        let body = read_small_body(&mut reader, &head)?;
        let json_reply = |code: u16, v: serde_json::Value| crate::pc_files::Reply { code, content_type: "application/json; charset=utf-8", body: v.to_string().into_bytes() };
        let r = match (head.method.as_str(), head.path.as_str()) {
            ("GET", "/_nx_ui/report") => json_reply(200, crate::report::store().status_json()),
            ("POST", "/_nx_ui/report/folder") => match serde_json::from_slice::<serde_json::Value>(&body) {
                Ok(v) => match crate::report::store().set_folder(&v) {
                    Ok(v) => json_reply(200, v),
                    Err((code, word)) => json_reply(code, serde_json::json!({ "error": word })),
                },
                Err(_) => json_reply(400, serde_json::json!({ "error": "bad_request" })),
            },
            ("POST", "/_nx_ui/report/send") => {
                let (code, v) = send_report_from_pc(&ui, &cfg, &status);
                json_reply(code, v)
            }
            _ => json_reply(404, serde_json::json!({ "error": "not_found" })),
        };
        return write_reply(&mut writer, r);
    }
    if head.method == "POST" && head.path == "/_nx_ui/zip-from-iphone" {
        let body = read_small_body(&mut reader, &head)?;
        let pin = session_pin(&ui, &head, &cfg, &status);
        let binding = head.header("x-nx-browse").map(str::to_owned);
        let r = start_zip_from_iphone(&body, &cfg, &status, pin, &ui, binding);
        return write_reply(&mut writer, r);
    }

    // 3. Local Companion Dashboard & Control Endpoints. Build 80: the build 54 page is gone, and its
    // address leads to the present window, which sets the session cookie.
    match (head.method.as_str(), head.path.as_str()) {
        ("GET", "/") | ("GET", "/index.html") => {
            let _ = read_small_body(&mut reader, &head);
            write_resp(
                &mut writer,
                302,
                "Found",
                "text/plain; charset=utf-8",
                b"",
                &[("Location", "/app/"), ("Cache-Control", "no-store")],
            )
        }
        ("GET", "/_nx_ui/health") => {
            let _ = read_small_body(&mut reader, &head);
            let body = format!(
                "{{\"ok\":true,\"version\":{}}}",
                json_escape(COMPANION_VERSION)
            );
            write_resp(
                &mut writer,
                200,
                "OK",
                "application/json; charset=utf-8",
                body.as_bytes(),
                &[],
            )
        }
        ("GET", "/_nx_ui/status") => {
            let _ = read_small_body(&mut reader, &head);
            // Build 87: somebody has this window in front, so a new text needs no notice of Windows.
            let in_front = head.header("x-nx-front").is_some();
            if in_front { crate::notice::window_in_front(); }
            let st = status.read().unwrap().clone();
            let root = strip_verbatim_prefix(&cfg.shared_root.read().unwrap());
            let rev = reverse_ready.load(Ordering::Relaxed);
            let binding = browse_snapshot(&ui, &cfg, &st);
            let body = format!(
                "{{\"version\":{},\"build_name\":{},\"iphone_version\":{},\"hostname\":{},\"usb_state\":{},\"usb_detail\":{},\"device_serial\":{},\"reverse_ready\":{},\"shared_root\":{},\"autostart\":{},\"lan_url\":{},\"lan_token\":{},\"lan_fingerprint\":{},\"lan_enabled\":{},\"allow_shared_webdav\":{},\"pin_set\":{},\"browse_id\":{},\"browse_reachable\":{},\"link\":{},\"away\":{},\"wifi_phones\":{},\"wifi_shut\":{},\"show_texts\":{},\"wifi_visitors\":[{}]}}",
                json_escape(COMPANION_VERSION),
                json_escape(crate::self_update::build_name()),
                st.iphone_version
                    .as_deref()
                    .map(json_escape)
                    .unwrap_or_else(|| "null".to_string()),
                json_escape(&cfg.hostname),
                json_escape(&st.state),
                json_escape(&st.detail),
                st.device_serial
                    .as_deref()
                    .map(json_escape)
                    .unwrap_or_else(|| "null".to_string()),
                rev,
                json_escape(&root),
                if is_autostart_enabled() { "true" } else { "false" },
                json_escape(&cfg.lan.url().unwrap_or_default()),
                json_escape(&cfg.lan_token),
                json_escape(&cfg.lan_fingerprint),
                if cfg.lan_enabled.load(Ordering::Relaxed) { "true" } else { "false" },
                if cfg.shared_password.load(Ordering::Relaxed) { "true" } else { "false" },
                if !binding.is_empty() || ui.pin_for(&st).is_some() { "true" } else { "false" },
                json_escape(&binding),
                st.browse_reachable,
                json_escape(st.link),
                away_window(&cfg.away, &cfg.phone_tunnels),
                cfg.phone_tunnels.present_count(),
                crate::firewall::private_is_shut(),
                in_front && crate::notice::take_asked(),
                cfg.phone_tunnels
                    .recent_visitors()
                    .iter()
                    .map(|ip| json_escape(&ip.to_string()))
                    .collect::<Vec<_>>()
                    .join(",")
            );
            write_resp(
                &mut writer,
                200,
                "OK",
                "application/json; charset=utf-8",
                body.as_bytes(),
                &[("Cache-Control", "no-store")],
            )
        }
        ("GET", "/_nx_ui/browse-pc") => {
            let _ = read_small_body(&mut reader, &head);
            let req_path = head
                .query
                .get("path")
                .map(|s| s.trim())
                .filter(|s| !s.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| cfg.shared_root.read().unwrap().clone());
            let current = fs::canonicalize(&req_path).unwrap_or(req_path);
            let (parent, folders) = list_pc_subdirs(&current).unwrap_or((None, Vec::new()));
            let roots = list_pc_roots();

            use std::fmt::Write as _;
            let mut json = format!(
                "{{\"current\":{},\"parent\":{},\"roots\":[",
                json_escape(&strip_verbatim_prefix(&current)),
                parent.as_deref().map(json_escape).unwrap_or_else(|| "null".to_string())
            );
            for (i, r) in roots.iter().enumerate() {
                if i > 0 {
                    json.push(',');
                }
                let _ = write!(
                    json,
                    "{{\"name\":{},\"path\":{}}}",
                    json_escape(&r.name),
                    json_escape(&r.path)
                );
            }
            json.push_str("],\"folders\":[");
            for (i, f) in folders.iter().enumerate() {
                if i > 0 {
                    json.push(',');
                }
                let _ = write!(
                    json,
                    "{{\"name\":{},\"path\":{}}}",
                    json_escape(&f.name),
                    json_escape(&f.path)
                );
            }
            json.push_str("]}");
            write_resp(
                &mut writer,
                200,
                "OK",
                "application/json; charset=utf-8",
                json.as_bytes(),
                &[],
            )
        }
        ("POST", "/_nx_ui/config") => {
            let body = read_small_body(&mut reader, &head)?;
            let text = String::from_utf8_lossy(&body);
            let Some(obj) = parse_flat_json_object(&text) else {
                return write_resp(
                    &mut writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Invalid JSON body.",
                    &[],
                );
            };
            if let Some(JsonVal::Str(new_root)) = obj.get("shared_root") {
                match fs::canonicalize(new_root) {
                    Ok(canon) if canon.is_dir() => {
                        *cfg.shared_root.write().unwrap() = canon.clone();
                        ui.previews.clear();
                        let mut app = cfg.app_config.write().unwrap();
                        app.shared_root = canon;
                        if let Some(ref p) = cfg.config_path {
                            let _ = app.save(p);
                        }
                    }
                    _ => {
                        return write_resp(
                            &mut writer,
                            400,
                            "Bad Request",
                            "text/plain; charset=utf-8",
                            b"Selected folder does not exist or is not accessible.",
                            &[],
                        );
                    }
                }
            }
            if let Some(JsonVal::Bool(share)) = obj.get("lan_enabled") {
                if *share && cfg.lan.only_this_pc() && cfg.lan_fingerprint.is_empty() {
                    return write_resp(&mut writer, 503,"Unavailable","text/plain",b"Wi-Fi unavailable. Check HTTPS setup and restart Companion.",&[]);
                }
                cfg.lan_enabled.store(*share, Ordering::SeqCst);
                let mut app = cfg.app_config.write().unwrap();
                app.lan_enabled = *share;
                if let Some(ref p) = cfg.config_path {
                    let _ = app.save(p);
                }
            }
            if let Some(JsonVal::Bool(allow)) = obj.get("allow_shared_webdav") {
                // Build 76 review (B76-03): other WebDAV apps may use the Wi-Fi password only while on.
                cfg.shared_password.store(*allow, Ordering::SeqCst);
                let mut app = cfg.app_config.write().unwrap();
                app.allow_shared_webdav = *allow;
                if let Some(ref p) = cfg.config_path {
                    let _ = app.save(p);
                }
            }
            if let Some(JsonVal::Bool(enable)) = obj.get("autostart") {
                if let Err(e) = set_autostart_enabled(*enable) {
                    return write_resp(
                        &mut writer,
                        500,
                        "Internal Server Error",
                        "text/plain; charset=utf-8",
                        format!("Failed to update Windows startup: {e}").as_bytes(),
                        &[],
                    );
                }
            }
            write_resp(
                &mut writer,
                200,
                "OK",
                "application/json; charset=utf-8",
                b"{\"ok\":true}",
                &[],
            )
        }
        ("POST", "/_nx_ui/pin") => {
            let body = read_small_body(&mut reader, &head)?;
            let typed = parse_flat_json_object(&String::from_utf8_lossy(&body))
                .and_then(|m| match m.get("pin") {
                    Some(JsonVal::Str(s)) => Some(s.clone()),
                    _ => None,
                })
                .unwrap_or_default();
            let pin: String = typed.chars().filter(|c| !c.is_whitespace()).collect();
            if pin.is_empty() || pin.len() > 32 || !pin.chars().all(|c| c.is_ascii_alphanumeric()) {
                return write_resp(&mut writer, 400, "Bad Request", "text/plain; charset=utf-8", b"Enter the PIN shown on your iPhone.", &[]);
            }
            let Some(device_id) = current_connected_device(&status) else {
                return write_resp(&mut writer, 503, "Service Unavailable", "text/plain; charset=utf-8", b"NewExplorer on the iPhone is not connected.", &[]);
            };
            let over = match device_id { IphoneLink::Usb(_) => "USB", IphoneLink::Wifi => "Wi-Fi" };
            let started = std::time::Instant::now();
            let revision = ui.trust_revision.load(Ordering::Acquire);
            let unlock = ui.unlock_generation.load(Ordering::Acquire);
            let owner = status.read().unwrap().clone();
            if current_connected_device(&status) != Some(device_id) || owner.state != "connected" {
                return write_resp(&mut writer, 409, "Conflict", "text/plain", b"Connection changed.", &[]);
            }
            let routes = LiveRoutes { cfg: &cfg, status: &status };
            let checked = routes.connect(device_id, owner.phone.phone_id.as_deref()).and_then(|stream|
                get_over(&cfg, stream, &pin, "/_nx_usb/roots", "", IPHONE_ANSWER_WAIT));
            let current = status.read().unwrap();
            let mut stored = ui.pin.write().unwrap();
            let stale = current.state != "connected" || current.device_id != owner.device_id ||
                current.phone.phone_id != owner.phone.phone_id || current.link != owner.link ||
                current.device_serial != owner.device_serial || current.phone.server_epoch != owner.phone.server_epoch ||
                revision != ui.trust_revision.load(Ordering::Acquire) || unlock != ui.unlock_generation.load(Ordering::Acquire);
            drop(current);
            if stale {
                drop(stored);
                return write_resp(&mut writer, 409, "Conflict", "text/plain", b"Connection changed.", &[]);
            }
            match checked {
                Ok(_) => {
                    crate::nxlog::log(&format!("PIN check over {over}: accepted in {} ms", started.elapsed().as_millis()));
                    *stored = Some(WindowPin {
                        value: pin, phone: owner.phone.phone_id.clone(), serial: owner.device_serial,
                    });
                    ui.unlock_generation.fetch_add(1, Ordering::Release);
                    ui.previews.clear();
                    let cable_phone = match device_id {
                        IphoneLink::Usb(_) => owner.phone.phone_id,
                        IphoneLink::Wifi => None,
                    };
                    cfg.phone_tunnels.set_usb_unlocked(cable_phone);
                    drop(stored);
                    write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", b"{\"ok\":true}", &[])
                }
                Err(e) if e.contains("HTTP 401") => {
                    crate::nxlog::log(&format!("PIN check over {over}: wrong PIN"));
                    *stored = None;
                    ui.unlock_generation.fetch_add(1, Ordering::Release);
                    ui.previews.clear();
                    cfg.phone_tunnels.set_usb_unlocked(None);
                    drop(stored);
                    write_resp(&mut writer, 401, "Unauthorized", "application/json; charset=utf-8", b"{\"ok\":false,\"error\":\"Wrong PIN\"}", &[])
                }
                Err(e) => {
                    drop(stored);
                    crate::nxlog::log(&format!("PIN check over {over}: failed after {} ms", started.elapsed().as_millis()));
                    write_resp(&mut writer, 502, "Bad Gateway", "text/plain; charset=utf-8", e.as_bytes(), &[])
                }
            }
        }
        ("DELETE", "/_nx_ui/pin") => {
            let _ = read_small_body(&mut reader, &head);
            let mut stored = ui.pin.write().unwrap();
            *stored = None;
            ui.unlock_generation.fetch_add(1, Ordering::Release);
            cfg.phone_tunnels.set_usb_unlocked(None);
            drop(stored);
            ui.previews.clear();
            write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", b"{\"ok\":true}", &[])
        }
        ("GET", "/_nx_ui/trust") => {
            // Build 76 (NX076-09): the trusted devices for Settings → Connections. Never a key.
            let _ = read_small_body(&mut reader, &head);
            let body = trust_list_json(&ui, &cfg, &status);
            write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", body.as_bytes(), &[("Cache-Control", "no-store")])
        }
        ("POST", "/_nx_ui/trust") => {
            // Build 76 (NX076-09): Approve, Decline, Revoke, Disconnect, Connect or Forget, only from the
            // Companion window on this PC (the session cookie), never over the network.
            let body = read_small_body(&mut reader, &head)?;
            let v: serde_json::Value = serde_json::from_slice(&body).unwrap_or_default();
            let action = v["action"].as_str().unwrap_or("");
            let pairing = v["pairing_id"].as_str().unwrap_or("");
            // Known phones trigger the shared withdrawal callback even on a save error.
            if matches!(action, "revoke" | "disconnect") && cfg.phone_tunnels.phone_of_pairing(pairing).is_none() {
                ui.withdraw(None, &cfg, &status);
            }
            // Build 84: what an iPhone may do beside files changes only here.
            let outcome = match action {
                "allow" | "deny" => cfg.phone_tunnels.change_word(action, pairing, v["word"].as_str().unwrap_or("")).map_err(|e| e.message()),
                // Build 87: what it may do in the shared folder is part of the question. Without an answer it is the least.
                "approve" => cfg.phone_tunnels.approve(pairing, v["level"].as_str().and_then(Level::parse).unwrap_or(Level::Look)).map_err(|e| e.message()),
                "place-add" | "place-level" | "place-remove" | "outside" => rules_route(action, pairing, &v, &cfg),
                _ => cfg.phone_tunnels.change_trust(action, pairing).map_err(|e| e.message()),
            };
            if action == "forget" { ui.previews.clear(); }
            // Build 86: a question of this iPhone to be let in from outside goes too.
            if matches!(action, "disconnect" | "revoke" | "forget") || action == "deny" && v["word"] == "away" { cfg.away.forget_question(pairing); }
            match outcome {
                Ok(()) => {
                    let body = trust_list_json(&ui, &cfg, &status);
                    write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", body.as_bytes(), &[])
                }
                Err(e) => {
                    let body = serde_json::json!({ "ok": false, "error": e }).to_string();
                    write_resp(&mut writer, 409, "Conflict", "application/json; charset=utf-8", body.as_bytes(), &[])
                }
            }
        }
        // Build 86: everything about Away is decided here, in the window on this PC, never by an iPhone.
        ("POST", "/_nx_ui/away") => {
            let body = read_small_body(&mut reader, &head)?;
            let v: serde_json::Value = serde_json::from_slice(&body).unwrap_or_default();
            write_reply(&mut writer, away_route(&v, &cfg.away, &cfg.phone_tunnels))
        }
        // Build 85: a tap on the other way, in My devices or on Home. The old way stays when the new one isn't there.
        ("POST", "/_nx_ui/way") => {
            let body = read_small_body(&mut reader, &head)?;
            let v: serde_json::Value = serde_json::from_slice(&body).unwrap_or_default();
            let st = status.read().unwrap_or_else(|p| p.into_inner()).clone();
            let there = phone_on_cable(&st);
            let words = match (v["way"].as_str(), there) {
                (Some("usb"), Some(_)) => {
                    *ui.wifi_wish.lock().unwrap_or_else(|p| p.into_inner()) = None;
                    None
                }
                (Some("wifi"), Some(phone)) if answers_over_wifi(&cfg, &phone) => {
                    *ui.wifi_wish.lock().unwrap_or_else(|p| p.into_inner()) = Some(phone);
                    None
                }
                (Some("wifi"), Some(_)) => Some("Wi-Fi isn't ready. Open NewExplorer on the iPhone, in the same Wi-Fi as this PC. The cable stays in use."),
                _ => Some("The cable isn't plugged in, or NewExplorer isn't open on the iPhone."),
            };
            match words {
                None => write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", b"{\"ok\":true}", &[]),
                Some(words) => write_resp(&mut writer, 409, "Conflict", "application/json; charset=utf-8", serde_json::json!({ "error": words }).to_string().as_bytes(), &[]),
            }
        }
        // Build 85: the page of an iPhone in My devices asks for its details, when it opens and while it can be seen.
        ("POST", "/_nx_ui/trust/details") => {
            let body = read_small_body(&mut reader, &head)?;
            let v: serde_json::Value = serde_json::from_slice(&body).unwrap_or_default();
            let why = refresh_details(&ui, &cfg, &status, v["pairing_id"].as_str().unwrap_or(""));
            let mut list: serde_json::Value = serde_json::from_str(&trust_list_json(&ui, &cfg, &status)).unwrap_or_default();
            list["details"] = serde_json::json!(why);
            write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", list.to_string().as_bytes(), &[("Cache-Control", "no-store")])
        }
        // Build 87: the list, and what belongs to all of it.
        ("GET", "/_nx_ui/clipboard/list") => {
            write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", texts_json(&cfg).to_string().as_bytes(), &[("Cache-Control", "no-store")])
        }
        ("POST", "/_nx_ui/clipboard/seen" | "/_nx_ui/clipboard/clear") => {
            let _ = read_small_body(&mut reader, &head);
            if head.path.ends_with("clear") { cfg.phone_tunnels.texts_clear() } else { cfg.phone_tunnels.texts_looked_at() }
            write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", texts_json(&cfg).to_string().as_bytes(), &[("Cache-Control", "no-store")])
        }
        ("POST", "/_nx_ui/clipboard/copy" | "/_nx_ui/clipboard/taken" | "/_nx_ui/clipboard/send") => {
            let body = read_small_body(&mut reader, &head)?;
            let v: serde_json::Value = serde_json::from_slice(&body).unwrap_or_default();
            let (code, answer) = clipboard_route(head.path.rsplit('/').next().unwrap_or(""), &v, &cfg, &status);
            write_resp(&mut writer, code, if code == 200 { "OK" } else { "Refused" }, "application/json; charset=utf-8", answer.to_string().as_bytes(), &[("Cache-Control", "no-store")])
        }
        ("GET", "/_nx_ui/phone-transfers") => {
            let _ = read_small_body(&mut reader, &head);
            let body = cfg.phone_transfers.lock().unwrap().json();
            write_resp(&mut writer, 200, "OK", "application/json", body.as_bytes(), &[("Cache-Control", "no-store")])
        }
        ("GET", "/_nx_ui/iphone-photo") | ("GET", "/_nx_ui/iphone-photo-preview") => {
            // Build 67: a photo from the iPhone's library for the viewer. The engine gets the
            // whole picture first, going on from where it stopped if the link drops (up to 4
            // tries), and logs how each try ended; the window shows it only once it's complete.
            // Build 75 (NX075-07): `iphone-photo-preview` asks the iPhone for a screen-size picture
            // (`/_nx_usb/photos/preview`, at most 2048 px), so the window shows a photo without the whole
            // original. An iPhone without it answers 501 and the window asks for the whole photo. When the
            // window stops waiting (swipe or close), the read stops too.
            let _ = read_small_body(&mut reader, &head);
            let preview = head.path == "/_nx_ui/iphone-photo-preview";
            let id = head.query.get("id").cloned().unwrap_or_default();
            let format = match head.query.get("format").map(String::as_str) {
                Some("original") => "original",
                _ => "jpeg",
            };
            if id.is_empty() {
                return write_resp(&mut writer, 400, "Bad Request", "text/plain; charset=utf-8", b"No photo was chosen.", &[]);
            }
            let Some(link) = current_connected_device(&status) else {
                return write_resp(&mut writer, 503, "Service Unavailable", "text/plain; charset=utf-8", b"NewExplorer on the iPhone is not connected.", &[]);
            };
            let target = if preview {
                let offered = status.read().unwrap_or_else(|p| p.into_inner()).phone.has("photo-preview");
                if !offered {
                    return write_resp(&mut writer, 501, "Not Implemented", "text/plain; charset=utf-8", b"This iPhone sends whole photos only.", &[]);
                }
                let max = head
                    .query
                    .get("max")
                    .and_then(|v| v.parse::<u32>().ok())
                    .unwrap_or(crate::thumbs::MAX_PREVIEW_PX)
                    .clamp(crate::thumbs::MIN_PREVIEW_PX, crate::thumbs::MAX_PREVIEW_PX);
                format!("/_nx_usb/photos/preview?id={}&max={max}", encode_query_component(&id))
            } else {
                format!("/_nx_usb/photos/download?id={}&format={format}", encode_query_component(&id))
            };
            let pin = session_pin(&ui, &head, &cfg, &status);
            let session = ReadSession::capture(&ui, &cfg, &status, head.header("x-nx-browse"));
            let target = session.target(target);
            let window = writer.try_clone()?;
            let left = move || window_left(&window);
            let what = if preview { "photo preview for the viewer" } else { "photo for the viewer" };
            match fetch_whole_from_iphone(&cfg, &status, link, &pin, &target, what, &left) {
                Ok((bytes, ctype)) => {
                    if !session.current(&ui, &cfg, &status) || cfg.phone_tunnels.key_withdrawn(&pin) {
                        return write_resp(&mut writer, 409, "Conflict", "text/plain", b"Connection changed. Refresh first.", &[]);
                    }
                    // Build 75 (NX075-07): an original goes with the type the iPhone gave it; a picture for
                    // the window is always an image.
                    let mime = if format == "original" && !preview {
                        if ctype.is_empty() { "application/octet-stream".to_string() } else { ctype }
                    } else if ctype.starts_with("image/") {
                        ctype
                    } else {
                        "image/jpeg".to_string()
                    };
                    write_resp(&mut writer, 200, "OK", &mime, &bytes, &[("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff")])
                }
                Err(_) if left() => Ok(()),
                Err(e) => {
                    let code = if e.contains("HTTP 401") { 401 } else if e.contains("HTTP 404") { 404 } else { 502 };
                    let text = match code {
                        401 => "Enter the PIN from your iPhone again.".to_string(),
                        404 => "This photo is no longer on the iPhone.".to_string(),
                        _ => e,
                    };
                    write_resp(&mut writer, code, "Error", "text/plain; charset=utf-8", text.as_bytes(), &[])
                }
            }
        }
        ("GET", "/_nx_ui/iphone-document") => {
            let refuse = |w: &mut TcpStream| write_resp(w, 409, "Conflict", "text/plain", b"Preview unavailable. Refresh or save explicitly.", &[]);
            let (Some(root), Some(path), Some(version), Some(scope), Some(binding)) =
                (head.query.get("root"), head.query.get("path"), head.query.get("version"), head.query.get("scope"), head.header("x-nx-browse"))
                else { return refuse(&mut writer) };
            let ext = path.rsplit_once('.').map(|(_, s)| s.to_ascii_lowercase()).unwrap_or_default();
            if !matches!(ext.as_str(), "txt" | "md" | "log" | "csv" | "json") || !crate::fs_ops::valid_id(version) || !crate::fs_ops::valid_id(scope) {
                return refuse(&mut writer);
            }
            let Some(device) = current_connected_device(&status) else { return refuse(&mut writer) };
            let Some(pin) = window_credential(&ui, &cfg, &status)
                else { return refuse(&mut writer) };
            let valid = || !ui.shutdown.load(Ordering::Acquire) && !cfg.phone_tunnels.key_withdrawn(&pin)
                && binding == browse_id(&ui, &cfg, &status) && current_connected_device(&status) == Some(device);
            let session = ReadSession::capture(&ui, &cfg, &status, Some(binding));
            let query = session.target(format!("root={}&path={}{}", encode_query_component(root),
                encode_query_component(path), read_guard(version, scope)));
            let failure = std::cell::Cell::new(None);
            let verify = |size| {
                // The phone resolves the root and checks the parent scope before reporting its current version.
                let target = format!("/_nx_usb/files/check?{query}");
                let Ok((stream, Some(len))) = open_iphone_get(&cfg, device, &pin, &target)
                    .inspect_err(|e| failure.set(Some(download_error(e)))) else { return false };
                if len > 4096 { return false; }
                let mut body = Vec::new();
                if stream.take(len).read_to_end(&mut body).ok() != Some(len as usize) { return false; }
                let Ok(v) = serde_json::from_slice::<serde_json::Value>(&body) else { return false };
                v["folder"] == false && v["version"].as_str() == Some(version.as_str()) && v["size"].as_u64() == Some(size)
            };
            let fetch = || {
                let target = format!("/_nx_usb/files/download?{query}");
                let (stream, meta) = open_iphone_get_meta(&cfg, device, &pin, &target,
                    "X-NX-Want-Version: 1\r\n", IPHONE_ANSWER_WAIT).map_err(|e| failure.set(Some(download_error(&e)))).ok()?;
                if meta.code != 200 || meta.version.as_ref() != Some(version) { return None; }
                Some((stream, meta.content_length?))
            };
            let share = cfg.shared_root.read().unwrap().clone();
            let Ok(data) = ui.previews.read(&share, [binding, root, scope, path, version], valid, verify, fetch)
                else {
                    if let Some((code, message)) = failure.get() {
                        return write_resp(&mut writer, code, "Error", "text/plain", message.as_bytes(), &[]);
                    }
                    return refuse(&mut writer);
                };
            if !valid() { ui.previews.clear(); return refuse(&mut writer); }
            write_resp(&mut writer, 200, "OK", "application/octet-stream", &data,
                &[("Cache-Control","no-store"), ("X-Content-Type-Options","nosniff")])
        }
        ("GET", "/_nx_ui/iphone-picture") => {
            // Pictures from iPhone Files for the viewer, fetched the way Save to PC fetches them.
            let _ = read_small_body(&mut reader, &head);
            let root = head.query.get("root").cloned().unwrap_or_default();
            let path = head.query.get("path").cloned().unwrap_or_default();
            let ext = path.rsplit_once('.').map(|(_, e)| e.to_ascii_lowercase()).unwrap_or_default();
            let Some(mime) = picture_mime(&ext) else {
                return write_resp(&mut writer, 415, "Unsupported Media Type", "text/plain; charset=utf-8", b"This kind of file can't be shown here.", &[]);
            };
            let Some(device_id) = current_connected_device(&status) else {
                return write_resp(&mut writer, 503, "Service Unavailable", "text/plain; charset=utf-8", b"NewExplorer on the iPhone is not connected.", &[]);
            };
            let pin = session_pin(&ui, &head, &cfg, &status);
            let target = format!(
                "/_nx_usb/files/download?root={}&path={}",
                encode_query_component(&root),
                encode_query_component(&path)
            ) + &read_guard(head.query.get("version").map_or("", String::as_str),
                head.query.get("scope").map_or("", String::as_str));
            let session = ReadSession::capture(&ui, &cfg, &status, head.header("x-nx-browse"));
            match open_iphone_get(&cfg, device_id, &pin, &session.target(target)) {
                Ok((mut upstream, len)) => {
                    if !session.current(&ui, &cfg, &status) || cfg.phone_tunnels.key_withdrawn(&pin) {
                        return write_resp(&mut writer, 409, "Conflict", "text/plain", b"Connection changed. Refresh first.", &[]);
                    }
                    let mut hdr = format!("HTTP/1.1 200 OK\r\nContent-Type: {mime}\r\nCache-Control: no-store\r\nConnection: close\r\n");
                    if let Some(n) = len {
                        hdr.push_str(&format!("Content-Length: {n}\r\n"));
                    }
                    hdr.push_str("\r\n");
                    writer.write_all(hdr.as_bytes())?;
                    io::copy(&mut upstream, &mut writer)?;
                    writer.flush()
                }
                Err(e) => {
                    crate::nxlog::log("picture for the viewer failed");
                    let (code, text) = download_error(&e);
                    write_resp(&mut writer, code, "Error", "text/plain; charset=utf-8", text.as_bytes(), &[])
                }
            }
        }
        ("GET", "/_nx_ui/transfer") => {
            let _ = read_small_body(&mut reader, &head);
            let body = ui.save.lock().unwrap().as_ref()
                .map(|p| p.lock().json())
                .unwrap_or_else(|| "{\"state\":\"idle\"}".into());
            write_resp(&mut writer, 200, "OK", "application/json; charset=utf-8", body.as_bytes(), &[("Cache-Control", "no-store")])
        }
        // Build 79 (NX079-04, 06): Cancel, Pause, Resume and Start again for the running Save to PC. The answer
        // says what really happened: a Cancel that came too late is told so.
        ("POST", "/_nx_ui/transfer/cancel" | "/_nx_ui/transfer/pause" | "/_nx_ui/transfer/resume" | "/_nx_ui/transfer/again") => {
            let _ = read_small_body(&mut reader, &head);
            let save = ui.save.lock().unwrap().clone().filter(|p| head.query.get("id") == Some(&p.lock().id));
            let asked = match (&save, head.path.rsplit('/').next().unwrap_or("")) {
                (None, _) => Asked::Over,
                (Some(p), "cancel") => p.cancel("pc", ""),
                (Some(p), "pause") => p.pause(),
                (Some(p), what) => p.resume(what == "again", Some(session_pin(&ui, &head, &cfg, &status))),
            };
            let no = |w: &mut TcpStream, text: &str| write_resp(w, 409, "Conflict", "text/plain; charset=utf-8", text.as_bytes(), &[]);
            match asked {
                Asked::Taken => write_resp(&mut writer, 200, "OK", "application/json", b"{\"ok\":true}", &[]),
                Asked::TooLate => no(&mut writer, "Too late to cancel: the file is already saved."),
                Asked::NotNow => no(&mut writer, "That can't be done at this moment."),
                Asked::Over => no(&mut writer, "That transfer is no longer active."),
            }
        }
        ("POST", "/_nx_ui/save-from-iphone") => {
            let pin = session_pin(&ui, &head, &cfg, &status);
            handle_save_from_iphone(&head, &mut reader, &mut writer, &cfg, &status, &pin, &ui)
        }
        ("POST", "/_nx_ui/download-zip") => {
            let pin = session_pin(&ui, &head, &cfg, &status);
            handle_download_zip(&head, &mut reader, &mut writer, &cfg, &status, &pin, &ui)
        }
        _ => {
            let _ = read_small_body(&mut reader, &head);
            write_resp(
                &mut writer,
                404,
                "Not Found",
                "text/plain; charset=utf-8",
                b"Not Found",
                &[],
            )
        }
    }
}

// Session-local opaque binding. Do not send the pairing key, PIN or device ID to the viewer.
fn browse_id(ui: &UiSession, cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>) -> String {
    let st = status.read().unwrap().clone();
    browse_snapshot(ui, cfg, &st)
}

fn browse_snapshot(ui: &UiSession, cfg: &UsbBridgeConfig, st: &UsbStatusSnapshot) -> String {
    if st.state != "connected" { return String::new(); }
    let peer = st.phone.phone_id.clone().or_else(|| {
        if st.link == "wifi" { cfg.phone_tunnels.present_phone().map(|p| p.id) } else { None }
    });
    let Some(peer) = peer else { return String::new() };
    let Some(key) = ui.pin_for(st).or_else(|| cfg.phone_tunnels.key_for(&peer)) else { return String::new() };
    let root = cfg.shared_root.read().unwrap();
    let mut hash = Sha256::new();
    hash.update(&ui.unlock_generation.load(Ordering::Acquire).to_le_bytes());
    for part in [ui.secret.as_str(), &peer, &key, &root.to_string_lossy(), st.phone.server_epoch.as_deref().unwrap_or("")] {
        hash.update(&(part.len() as u64).to_le_bytes());
        hash.update(part.as_bytes());
    }
    hash.finalize_hex()
}

// Pin even a headerless legacy request to what was connected at admission.
// Include the epoch in the authenticated GET so a cached Wi-Fi capability
// cannot authorize work on a new phone server between watcher polls.
struct ReadSession {
    binding: String,
    epoch: Option<String>,
    fallback: Option<(Option<String>, Option<u32>)>,
    generation: usize,
}

impl ReadSession {
    fn capture(ui: &UiSession, cfg: &UsbBridgeConfig, status: &RwLock<UsbStatusSnapshot>, requested: Option<&str>) -> Self {
        let st = status.read().unwrap().clone();
        let binding = requested.map(str::to_owned).unwrap_or_else(|| browse_snapshot(ui, cfg, &st));
        Self {
            fallback: binding.is_empty().then_some((st.device_serial, st.device_id)),
            binding, epoch: st.phone.server_epoch, generation: ui.unlock_generation.load(Ordering::Acquire),
        }
    }

    fn current(&self, ui: &UiSession, cfg: &UsbBridgeConfig, status: &RwLock<UsbStatusSnapshot>) -> bool {
        let st = status.read().unwrap().clone();
        !ui.shutdown.load(Ordering::Acquire) && st.state == "connected" &&
            self.generation == ui.unlock_generation.load(Ordering::Acquire) && self.epoch == st.phone.server_epoch &&
            self.fallback.as_ref().is_none_or(|(serial, id)| serial == &st.device_serial && id == &st.device_id) &&
            self.binding == browse_snapshot(ui, cfg, &st)
    }

    fn target(&self, mut target: String) -> String {
        if let Some(epoch) = &self.epoch {
            target.push_str("&server_epoch=");
            target.push_str(&encode_query_component(epoch));
        }
        target
    }
}

fn download_error(error: &str) -> (u16, &'static str) {
    if error.contains("HTTP 409") { (409, "The file, folder or session changed. Refresh first.") }
    else if error.contains("HTTP 404") { (404, "This file is no longer on the iPhone.") }
    else if error.contains("HTTP 401") { (401, "Enter the PIN from your iPhone again.") }
    else if error.contains("HTTP 403") { (403, "Access denied.") }
    else { (502, "The iPhone couldn't send this file.") }
}

/// The PIN the dashboard unlocked with, or one sent by a script on this PC, else the key of the
/// connected iPhone when it is paired with this PC (Build 76: approved on both sides), so a trusted
/// iPhone needs no PIN. Build 87: a trusted iPhone gets the key also when a PIN was typed, because what this PC may see and do there
/// belongs to the key.
fn session_pin(ui: &UiSession, head: &HttpRequestHead, cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>) -> String {
    connected_key(cfg, status)
        .or_else(|| ui.pin_for(&status.read().unwrap()))
        .or_else(|| head.header("x-nx-pin").map(|p| p.trim().to_string()))
        .unwrap_or_default()
}

fn window_credential(ui: &UiSession, cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>) -> Option<String> {
    let st = status.read().unwrap().clone();
    if st.state != "connected" { return None; }
    st.phone.phone_id.as_deref().and_then(|id| cfg.phone_tunnels.key_for(id)).or_else(|| ui.pin_for(&st))
}

/// Build 76 (NX076-09): the key of the iPhone connected now, by its own id (from the cable's
/// `/_nx_usb/ping`, or the Wi-Fi link's), and only when this PC approved its pairing. Before Build 76
/// the PC sent the last saved key to whichever iPhone was connected.
fn connected_key(cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>) -> Option<String> {
    let id = connected_phone_id(cfg, status)?;
    cfg.phone_tunnels.key_for(&id)
}

/// The iPhone the window is connected to now, by its id.
fn connected_phone_id(cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>) -> Option<String> {
    let st = status.read().unwrap_or_else(|p| p.into_inner());
    if st.state != "connected" {
        return None;
    }
    match (st.link, st.phone.phone_id.clone()) {
        (_, Some(id)) => Some(id),
        ("wifi", None) => cfg.phone_tunnels.present_phone().map(|p| p.id),
        _ => None,
    }
}

/// Build 76 review (B76-11): a PIN typed in the window belongs to the iPhone connected now (or the one it
/// was unlocked for over the cable). Revoking or disconnecting another iPhone leaves it. When it can't be
/// told whose PIN it is (an unknown pairing, no iPhone connected), the PIN ends, to be safe.
fn pin_is_for(revoked: Option<&str>, connected: Option<&str>, unlocked: Option<&str>) -> bool {
    match (revoked, connected, unlocked) {
        (None, _, _) | (_, None, None) => true,
        (Some(id), _, _) => connected == Some(id) || unlocked == Some(id),
    }
}

/// Build 76 (NX076-09): the trusted devices as the window shows them, with which one is connected now.
/// Build 85: with the ways that are there, when it was here last, what it said of itself, and a text that waits for Copy.
/// Build 86: one step on the card of Away, its router help or the window for the address. The answer is how Away stands then.
/// How Away stands, for the window. With the question of an iPhone that wants to be let in, while one waits.
fn away_window(away: &crate::away::SharedAway, phones: &crate::phone_tunnel::SharedPhoneTunnels) -> serde_json::Value {
    let mut out = away.window();
    if let Some((pairing, number)) = away.question(phones) {
        let (devices, _) = phones.trusted_devices();
        if let Some(d) = devices.iter().find(|d| d.pairing_id == pairing) {
            out["ask"] = serde_json::json!({ "pairing_id": pairing, "number": number, "name": d.name, "system": d.system, "short_id": crate::trust::short_id(&d.phone_id) });
        }
    }
    out
}

fn away_route(v: &serde_json::Value, away: &crate::away::SharedAway, phones: &crate::phone_tunnel::SharedPhoneTunnels) -> crate::pc_files::Reply {
    use crate::away::AwayError;
    use crate::pc_files::Reply;
    let text = |k: &str| v[k].as_str().unwrap_or("");
    if !away.built() { return Reply::err(409, AwayError::NotBuilt.message()); }
    let done = match text("action") {
        "open" if v["hours"] == "always" => away.open_always(),
        "open" => away.open(v["hours"].as_u64().unwrap_or(0)),
        "close" => away.close(),
        "port" => away.set_port(v["port"].as_u64().unwrap_or(0)),
        "address" => away.set_address(text("address")),
        "name" => away.set_name(text("name"), text("password")),
        "rule_made" => away.rule_made(),
        // "Allow" or "Don't allow". Anything but a clear yes is a no.
        "answer" => away.answer(phones, text("pairing_id"), text("number"), v["yes"] == serde_json::json!(true)),
        // The two pages that the help can open. The window can't name another one.
        "router_page" => return match away.router() {
            Some(ip) => crate::pc_files::open_page(&format!("http://{ip}")),
            None => Reply::err(404, "The router's address couldn't be found."),
        },
        "dynu_page" => return crate::pc_files::open_page("https://www.dynu.com"),
        _ => return Reply::err(400, "Unknown step."),
    };
    match done {
        Ok(()) => Reply::json(away_window(away, phones)),
        Err(e) => Reply::err(409, e.message()),
    }
}

/// Build 87: one change of the folders of a device and what it may do there, as the window asks for it.
fn rules_route(action: &str, pairing: &str, v: &serde_json::Value, cfg: &UsbBridgeConfig) -> Result<(), &'static str> {
    const ODD: &str = "That can't be done for this device now.";
    let level = v["level"].as_str().and_then(Level::parse);
    let place = v["place"].as_str().unwrap_or("");
    let shared = cfg.shared_root.read().unwrap().clone();
    match (action, level) {
        // Without a folder it is the shared one.
        ("place-add", Some(level)) => cfg.phone_tunnels.change_rules(pairing, &shared, |r| r.add(v["folder"].as_str().map(std::path::Path::new), level, &shared)).map_err(|e| e.words()),
        ("place-level", Some(level)) => cfg.phone_tunnels.change_rules(pairing, &shared, |r| { r.set_level(place, level); Ok(()) }).map_err(|e| e.words()),
        ("place-remove", _) => cfg.phone_tunnels.change_rules(pairing, &shared, |r| { r.remove(place); Ok(()) }).map_err(|e| e.words()),
        ("outside", _) if v["on"].is_boolean() => cfg.phone_tunnels.change_rules(pairing, &shared, |r| { r.outside = v["on"] == true; Ok(()) }).map_err(|e| e.words()),
        _ => Err(ODD),
    }
}

fn trust_list_json(ui: &UiSession, cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>) -> String {
    let (devices, notice) = cfg.phone_tunnels.trusted_devices();
    let st = status.read().unwrap_or_else(|p| p.into_inner()).clone();
    let usb_id = if st.state == "connected" { st.phone.phone_id.clone() } else { None };
    let on_cable = phone_on_cable(&st);
    let book = ui.book.lock().unwrap_or_else(|p| p.into_inner());
    let rows: Vec<serde_json::Value> = devices
        .iter()
        .map(|d| {
            let connected = usb_id.as_deref() == Some(d.phone_id.as_str()) || cfg.phone_tunnels.is_present(&d.phone_id);
            let (cable, wifi) = (on_cable.as_deref() == Some(d.phone_id.as_str()), cfg.phone_tunnels.is_present(&d.phone_id));
            let mut row = book.row(&d.pairing_id, &d.system);
            let trust = serde_json::json!({
                "pairing_id": d.pairing_id,
                "name": d.name,
                "kind": d.kind,
                // This window shows the files of this one, and over which way.
                "active": usb_id.as_deref() == Some(d.phone_id.as_str()),
                "way": if cable && !st.cable_too { "usb" } else if wifi { "wifi" } else { "" },
                "cable": cable,
                "wifi": wifi,
                "text": Some(d).filter(|d| d.may(crate::trust::Word::Clipboard)).and_then(|d| cfg.phone_tunnels.text_waiting(&d.phone_id)).map(|t| serde_json::json!({ "id": t.id, "begins": t.begins, "chars": t.chars, "ago": t.ago.as_secs() })),
                "new_texts": if d.may(crate::trust::Word::Clipboard) { cfg.phone_tunnels.texts_unseen(&d.phone_id) } else { 0 },
                // Build 76 review (B76-17): told apart from another device with the same name.
                "short_id": crate::trust::short_id(&d.phone_id),
                "state": d.state.word(),
                "revoked_by": match d.revoked_by { Some(crate::trust::RevokedBy::ThisPc) => "pc", Some(crate::trust::RevokedBy::Phone) => "phone", None => "" },
                "peer_confirmed": d.peer_confirmed,
                "paused": d.paused,
                "code": d.code,
                "allow": d.allow.iter().map(|w| w.word()).collect::<Vec<_>>(),
                "away_key": d.away_key,
                "rules": Some(d).filter(|d| d.state == crate::trust::PairState::Approved).map(|d| crate::rules::for_window(&d.rules, &cfg.shared_root.read().unwrap())),
                "connected": connected,
            });
            if let (Some(row), Some(trust)) = (row.as_object_mut(), trust.as_object()) { row.extend(trust.clone()); }
            row
        })
        .collect();
    serde_json::json!({ "devices": rows, "notice": notice }).to_string()
}

/// Build 85: one short request to a trusted iPhone that is here, over the cable or else over Wi-Fi, with its own key.
/// None: it isn't here, or didn't answer.
fn ask_trusted_phone(cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>, pairing: &str, method: &str, target: &str, item: Option<&str>, body: &[u8]) -> Option<(u16, Vec<u8>)> {
    let phone = cfg.phone_tunnels.phone_of_pairing(pairing)?;
    let key = cfg.phone_tunnels.key_for(&phone)?;
    let st = status.read().unwrap_or_else(|p| p.into_inner()).clone();
    let mut stream = match (phone_on_cable(&st), st.device_id) {
        (Some(id), Some(device)) if id == phone => connect_iphone(cfg, IphoneLink::Usb(device)).ok()?,
        _ if cfg.phone_tunnels.is_present(&phone) => UsbStream::Tcp(cfg.phone_tunnels.open_from(&phone)?),
        _ => return None,
    };
    let _ = stream.set_read_timeout(Some(PHONE_ASK_WAIT));
    let _ = stream.set_write_timeout(Some(PHONE_ASK_WAIT));
    let item = item.map(|i| format!("X-NX-Item: {i}\r\n")).unwrap_or_default();
    write!(stream, "{method} {target} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: {key}\r\n{item}Content-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len()).ok()?;
    stream.write_all(body).and_then(|()| stream.flush()).ok()?;
    let (code, answer) = read_iphone_answer(BufReader::new(stream.take(crate::my_devices::MAX_ANSWER))).ok()?;
    if code == 401 { forget_turned_down_key(cfg, &key); }
    Some((code, answer))
}

const PHONE_ASK_WAIT: Duration = Duration::from_secs(8);

/// Build 85: this iPhone answers over Wi-Fi now. That it was here a moment ago isn't enough to leave a cable that works.
fn answers_over_wifi(cfg: &UsbBridgeConfig, phone: &str) -> bool {
    probe_caps_over(|| cfg.phone_tunnels.open_soon_from(phone)).is_some_and(|caps| caps.phone_id.as_deref().is_none_or(|id| id == phone))
}

/// Build 85: asks an iPhone for its details and keeps them. "ok", "not_here", or "older" for an app that has none.
fn refresh_details(ui: &UiSession, cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>, pairing: &str) -> &'static str {
    match ask_trusted_phone(cfg, status, pairing, "GET", "/_nx_usb/device", None, b"") {
        Some((200, body)) => {
            let answer = serde_json::from_slice::<serde_json::Value>(&body).unwrap_or_default();
            let kept = ui.book.lock().unwrap_or_else(|p| p.into_inner()).details(pairing, &answer, crate::my_devices::now());
            if kept { "ok" } else { "older" }
        }
        Some((404, _)) => "older",
        _ => "not_here",
    }
}

/// Build 87: the last texts of both directions for the window, each with its device and its beginning.
fn texts_json(cfg: &UsbBridgeConfig) -> serde_json::Value {
    let (devices, _) = cfg.phone_tunnels.trusted_devices();
    let list: Vec<_> = cfg.phone_tunnels.texts().into_iter().filter_map(|t| {
        let d = devices.iter().find(|d| d.phone_id == t.phone && d.may(crate::trust::Word::Clipboard))?;
        Some(serde_json::json!({ "id": t.id, "pairing_id": d.pairing_id, "name": d.name, "mine": t.mine, "new": t.new, "begins": t.begins, "chars": t.chars, "ago": t.ago.as_secs() }))
    }).collect();
    serde_json::json!({ "texts": list })
}

/// Build 85: Copy and Send text in the window. The text itself is only in the answer of `copy`, never in the log.
fn clipboard_route(what: &str, v: &serde_json::Value, cfg: &UsbBridgeConfig, status: &Arc<RwLock<UsbStatusSnapshot>>) -> (u16, serde_json::Value) {
    let pairing = v["pairing_id"].as_str().unwrap_or("");
    let id = crate::clipboard::clean_id(v["id"].as_str());
    let device = cfg.phone_tunnels.trusted_devices().0.into_iter().find(|d| d.pairing_id == pairing);
    let (Some(device), Some(id)) = (device, id) else { return (400, serde_json::json!({ "error": "This text is gone." })) };
    match what {
        "copy" => match Some(&device).filter(|d| d.may(crate::trust::Word::Clipboard)).and_then(|d| cfg.phone_tunnels.text_to_copy(&d.phone_id, &id)) {
            Some(text) => (200, serde_json::json!({ "text": text })),
            None => (410, serde_json::json!({ "error": "This text is gone. Texts stay for one hour." })),
        },
        "taken" => {
            cfg.phone_tunnels.text_taken(&device.phone_id, &id);
            (200, serde_json::json!({ "ok": true }))
        }
        _ => {
            if !device.allow.contains(&crate::trust::Word::Clipboard) {
                return (403, serde_json::json!({ "error": "Turn on text for this device first." }));
            }
            let text = v["text"].as_str().unwrap_or("");
            if let Err(e) = crate::clipboard::check(text.as_bytes()) {
                let words = if e == crate::clipboard::Refused::TooLong { "This text is too long. 100,000 characters is the most." } else { "There is no text to send." };
                return (400, serde_json::json!({ "error": words }));
            }
            match ask_trusted_phone(cfg, status, pairing, "POST", "/_nx_usb/clipboard", Some(&id), text.as_bytes()) {
                Some((200, _)) => {
                    cfg.phone_tunnels.text_to_phone(pairing, &id, text);
                    (200, serde_json::json!({ "ok": true }))
                }
                Some((404, _)) => (409, serde_json::json!({ "error": "Update NewExplorer on this device to send it text." })),
                _ => (503, serde_json::json!({ "error": "This device didn't answer. Open NewExplorer on it and try again." })),
            }
        }
    }
}

/// When the iPhone turns down a key, it no longer trusts this PC: the pairing ends here too.
fn forget_turned_down_key(cfg: &UsbBridgeConfig, pin: &str) {
    cfg.phone_tunnels.key_turned_down(pin);
}

/// How to reach NewExplorer's server on the iPhone right now.
#[derive(Clone, Copy, Debug, PartialEq)]
enum IphoneLink {
    /// Through the USB cable, to this usbmux device.
    Usb(u32),
    /// Through a connection the iPhone left at the Wi-Fi server.
    Wifi,
}

fn current_connected_device(status: &Arc<RwLock<UsbStatusSnapshot>>) -> Option<IphoneLink> {
    let st = status.read().unwrap();
    if st.state != "connected" {
        return None;
    }
    match (st.link, st.device_id) {
        ("wifi", _) => Some(IphoneLink::Wifi),
        (_, Some(id)) => Some(IphoneLink::Usb(id)),
        _ => None,
    }
}

/// Opens a connection to NewExplorer's server on the iPhone, by cable or over Wi-Fi.
fn connect_iphone(cfg: &UsbBridgeConfig, link: IphoneLink) -> Result<UsbStream, String> {
    match link {
        IphoneLink::Usb(device_id) => connect_device_port(&cfg.transport, device_id, DEFAULT_IPHONE_USB_PORT)
            .map_err(|e| e.to_string()),
        IphoneLink::Wifi => cfg
            .phone_tunnels
            .open()
            .map(UsbStream::Tcp)
            .ok_or_else(|| "Could not reach NewExplorer on the iPhone over Wi-Fi.".to_string()),
    }
}

/// Build 63: notes which kind of iPhone request couldn't reach the iPhone (the path only, never the
/// query, which can hold file names), at most one line every 5 s with a count of the rest.
/// Build 80 (NX080-05): Send report from this window. When an iPhone with the feature is linked and the window has
/// its key or PIN, its part is asked for first (10 s at most); without an answer the report has the PC's part only
/// and says so.
fn send_report_from_pc(ui: &UiSession, cfg: &Arc<UsbBridgeConfig>, status: &Arc<RwLock<UsbStatusSnapshot>>) -> (u16, serde_json::Value) {
    let Some(_turn) = crate::report::take_turn() else {
        return (429, serde_json::json!({ "error": "too_soon" }));
    };
    if crate::report::store().folder().is_none() {
        return (409, serde_json::json!({ "error": "no_folder" }));
    }
    let st = status.read().unwrap_or_else(|p| p.into_inner()).clone();
    let link = if st.state == "connected" { st.link } else { "none" };
    let phone = phone_report_part(ui, cfg, status, &st);
    crate::report::make(crate::report::Asker::Pc, link, phone, crate::report::store())
}

fn phone_report_part(ui: &UiSession, cfg: &Arc<UsbBridgeConfig>, status: &Arc<RwLock<UsbStatusSnapshot>>, st: &UsbStatusSnapshot) -> Result<crate::report::PhonePart, &'static str> {
    let Some(device) = current_connected_device(status) else { return Err("not connected") };
    if !st.phone.has(crate::report::FEATURE) {
        return Err("its app is older and can't add its part");
    }
    let Some(pin) = window_credential(ui, cfg, status) else { return Err("this window has no key or PIN for it") };
    let started = Instant::now();
    let Ok(stream) = connect_iphone(cfg, device) else { return Err(REPORT_NO_ANSWER) };
    let part = fetch_phone_report(stream, &pin, started, REPORT_WAIT);
    if part.as_ref().err() == Some(&"401") {
        forget_turned_down_key(cfg, &pin);
    }
    part.map_err(|e| if e == "401" { REPORT_NO_ANSWER } else { e })
}

/// Build 80 (R1-05): the whole of the iPhone's part, from the request to its last byte, may take this long.
const REPORT_WAIT: Duration = Duration::from_secs(10);
const REPORT_NO_ANSWER: &str = "it didn't answer within 10 seconds";
const REPORT_CUT_OFF: &str = "its answer was cut off";

/// Build 80 (R1-05): asks for the iPhone's part on an open connection and reads it whole: `wait` from `started` to the
/// last byte, each read given only the time that is left, and exactly the announced length. Too short, too long or
/// without a length, it is cut off. ("401" is passed back so the caller can forget a turned-down key.)
fn fetch_phone_report(stream: UsbStream, pin: &str, started: Instant, wait: Duration) -> Result<crate::report::PhonePart, &'static str> {
    let left = |now: Instant| wait.checked_sub(now.duration_since(started)).filter(|d| !d.is_zero());
    let Some(first) = left(Instant::now()) else { return Err(REPORT_NO_ANSWER) };
    let (mut reader, meta) = match ask_over(stream, "GET", pin, "/_nx_usb/diagnostics", "", first) {
        Ok(answer) => answer,
        Err(AskFail::Status(401)) => return Err("401"),
        Err(AskFail::Status(_)) => return Err("its answer could not be read"),
        Err(AskFail::Broken(_)) => return Err(REPORT_NO_ANSWER),
    };
    let limit = crate::protocol::MAX_SMALL_BODY_BYTES as u64;
    let Some(len) = meta.content_length.filter(|n| *n <= limit) else { return Err(REPORT_CUT_OFF) };
    let mut body = Vec::with_capacity(len as usize);
    let mut chunk = [0u8; 64 * 1024];
    loop {
        let whole = body.len() as u64 == len;
        let Some(time) = left(Instant::now()) else {
            if whole { break; }
            return Err(REPORT_CUT_OFF);
        };
        // Once every announced byte is here, one short look tells a closed answer from a longer one.
        let _ = reader.get_ref().set_read_timeout(Some(if whole { time.min(Duration::from_millis(300)) } else { time }));
        match reader.read(&mut chunk) {
            Ok(0) => break,
            Ok(n) => {
                body.extend_from_slice(&chunk[..n]);
                if body.len() as u64 > len { return Err(REPORT_CUT_OFF) }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) if whole => break,
            Err(_) => return Err(REPORT_CUT_OFF),
        }
    }
    if body.len() as u64 != len { return Err(REPORT_CUT_OFF) }
    crate::report::parse_phone_body(&body).ok_or("its answer could not be read")
}

fn note_iphone_failure(_target_path: &str) {
    static LAST: Mutex<Option<(Instant, u32)>> = Mutex::new(None);
    let mut last = LAST.lock().unwrap_or_else(|p| p.into_inner());
    let now = Instant::now();
    match *last {
        Some((at, ref mut more)) if now.duration_since(at) < Duration::from_secs(5) => *more += 1,
        Some((_, more)) => {
            *last = Some((now, 0));
            drop(last);
            crate::nxlog::log(&format!("iPhone request failed (and {more} more before it)"));
        }
        None => {
            *last = Some((now, 0));
            drop(last);
            crate::nxlog::log("iPhone request failed");
        }
    }
}

/// Transparent streaming HTTP/1.1 proxy from browser -> USB iPhone port 27889.
fn proxy_to_iphone(
    head: &HttpRequestHead,
    target_path: &str,
    client_reader: &mut BufReader<TcpStream>,
    client_writer: &mut TcpStream,
    cfg: &Arc<UsbBridgeConfig>,
    status: &Arc<RwLock<UsbStatusSnapshot>>,
    rewrite_dav_dest: bool,
    pin_override: Option<&str>,
    ui: &UiSession,
) -> io::Result<()> {
    let listing = head.method == "GET" && !rewrite_dav_dest && matches!(target_path,
        "/_nx_usb/roots" | "/_nx_usb/files/list" | "/_nx_usb/photos/albums" | "/_nx_usb/photos/items");
    let guard = head.header("x-nx-browse").filter(|_| listing)
        .map(|id| ReadSession::capture(ui, cfg, status, Some(id)));
    let Some(device_id) = current_connected_device(status) else {
        let _ = read_small_body(client_reader, head);
        if guard.is_some() {
            return write_resp(client_writer, 409, "Conflict", "text/plain", b"Connection changed. Refresh first.", &[]);
        }
        return write_resp(
            client_writer,
            503,
            "Service Unavailable",
            "text/plain; charset=utf-8",
            b"NewExplorer on the iPhone is not connected.",
            &[],
        );
    };
    // A waiting Wi-Fi tunnel can change owners during an outage. Pin a
    // dashboard listing to this phone and check its binding again after open.
    let routes = LiveRoutes { cfg, status };
    let peer = guard.as_ref().and_then(|_| connected_phone_id(cfg, status));
    // Admission happened before dispatch. Revalidate the selected route and
    // credential here and across the blocking dial, before sending any bytes.
    let current = || guard.as_ref().is_none_or(|session| session.current(ui, cfg, status)
        && current_connected_device(status) == Some(device_id) && connected_phone_id(cfg, status) == peer);
    let can_open = || current() && (guard.is_none() || window_credential(ui, cfg, status).as_deref() == pin_override);
    if !can_open() {
        crate::nxlog::event("browse_session_changed", "", serde_json::json!({"transport":transport_token(device_id)}));
        return write_resp(client_writer, 409, "Conflict", "text/plain", b"Connection changed. Refresh first.", &[]);
    }
    let refresh_wifi = || {
        if matches!(device_id, IphoneLink::Wifi) && guard.is_some() {
            ui.wifi_refresh.store(true, Ordering::Release);
        }
    };
    let Ok(mut upstream) = routes.connect(device_id, peer.as_deref()) else {
        if !can_open() {
            return write_resp(client_writer, 409, "Conflict", "text/plain", b"Connection changed. Refresh first.", &[]);
        }
        refresh_wifi();
        if listing {
            crate::nxlog::event("browse_unreachable", "", serde_json::json!({"transport":transport_token(device_id)}));
        }
        note_iphone_failure(target_path);
        let _ = read_small_body(client_reader, head);
        return write_resp(
            client_writer,
            502,
            "Bad Gateway",
            "text/plain; charset=utf-8",
            b"Could not reach NewExplorer on the iPhone.",
            &[],
        );
    };
    if !can_open() {
        crate::nxlog::event("browse_session_changed", "", serde_json::json!({"transport":transport_token(device_id)}));
        return write_resp(client_writer, 409, "Conflict", "text/plain", b"Connection changed. Refresh first.", &[]);
    }
    let _ = upstream.set_read_timeout(Some(Duration::from_secs(if listing { 30 } else { 120 })));
    let _ = upstream.set_write_timeout(Some(Duration::from_secs(120)));

    if let Some(id)=head.query.get("job") {
        crate::nxlog::event("phone_proxy",id,serde_json::json!({"transport":transport_token(device_id),"expected":head.content_length()}));
    }
    // Reconstruct raw query string cleanly from parsed query parameters.
    let mut full_target = percent_encode_path(target_path);
    if !head.query.is_empty() {
        full_target.push('?');
        let mut first = true;
        for (k, v) in &head.query {
            if !first {
                full_target.push('&');
            }
            first = false;
            full_target.push_str(&encode_query_component(k));
            full_target.push('=');
            full_target.push_str(&encode_query_component(v));
        }
    }

    if let Some(epoch) = guard.as_ref().and_then(|s| s.epoch.as_deref()) {
        full_target.push(if head.query.is_empty() { '?' } else { '&' });
        full_target.push_str("server_epoch=");
        full_target.push_str(&encode_query_component(epoch));
    }
    let mut req_hdr = format!("{} {} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n", head.method, full_target);
    let forward_headers = [
        "x-nx-pin",
        "x-nx-operation",
        "authorization",
        "range",
        "content-type",
        "depth",
        "overwrite",
        "destination",
        "accept",
    ];
    if let Some(pin) = pin_override {
        req_hdr.push_str(&format!("X-NX-Pin: {pin}\r\n"));
    }
    if rewrite_dav_dest {
        // WebDAV apps reach the iPhone at /iphone/dav/, so its links must start there too.
        req_hdr.push_str("X-NX-DAV-Base: /iphone\r\n");
    }
    for name in forward_headers {
        if pin_override.is_some() && (name == "x-nx-pin" || name == "authorization") {
            continue;
        }
        if let Some(val) = head.header(name) {
            let final_val = if rewrite_dav_dest && name == "destination" {
                val.replace("/iphone/dav", "/dav")
            } else {
                val.to_string()
            };
            req_hdr.push_str(&format!("{name}: {final_val}\r\n"));
        }
    }
    if let Some(cl) = head.content_length() {
        req_hdr.push_str(&format!("Content-Length: {cl}\r\n"));
    } else if head.is_chunked() {
        req_hdr.push_str("Transfer-Encoding: chunked\r\n");
    }
    req_hdr.push_str("\r\n");
    upstream.write_all(req_hdr.as_bytes())?;

    // Stream request body (supports multi-GB uploads from Windows -> iPhone with constant RAM!).
    if head.is_chunked() {
        // Re-encode decoded chunks so upstream always sees valid chunked framing.
        stream_request_body(client_reader, head, None, |chunk| {
            let prefix = format!("{:x}\r\n", chunk.len());
            upstream.write_all(prefix.as_bytes())?;
            upstream.write_all(chunk)?;
            upstream.write_all(b"\r\n")
        })?;
        upstream.write_all(b"0\r\n\r\n")?;
    } else if head.content_length().unwrap_or(0) > 0 {
        stream_request_body(client_reader, head, None, |chunk| upstream.write_all(chunk))?;
    }
    upstream.flush()?;

    // Stream raw HTTP response from iPhone straight back to browser/WebDAV client!
    let mut buf = vec![0u8; SPLICE_BUF];
    let mut first = true;
    // Build 67: counts the answer's body so a download that stops early leaves a log line.
    let mut watch = AnswerWatch::default();
    // Build 76 review (B76-11): a download that started with a trusted iPhone's key stops when it is revoked.
    let mut access = AccessWatch::new(&cfg.phone_tunnels, pin_override);
    let why: String;
    loop {
        match upstream.read(&mut buf) {
            Ok(0) => {
                why = "the iPhone closed the connection".into();
                break;
            }
            Ok(n) => {
                if !current() {
                    crate::nxlog::event("browse_session_changed", "", serde_json::json!({"transport":transport_token(device_id)}));
                    if first {
                        return write_resp(client_writer, 409, "Conflict", "text/plain", b"Connection changed. Refresh first.", &[]);
                    }
                    return Ok(());
                }
                watch.feed(&buf[..n]);
                if first {
                    first = false;
                    if let Some(pin) = pin_override {
                        if buf[..n].starts_with(b"HTTP/1.1 401") || buf[..n].starts_with(b"HTTP/1.0 401") {
                            forget_turned_down_key(cfg, pin);
                        }
                    }
                }
                if access.ended(n) {
                    why = "this iPhone's access to this PC ended".into();
                    break;
                }
                if let Err(e) = client_writer.write_all(&buf[..n]) {
                    why = format!("the window stopped reading ({:?})", e.kind());
                    break;
                }
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => {
                why = if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) {
                    "the iPhone response timed out".into()
                } else {
                    format!("{:?}", e.kind())
                };
                break;
            }
        }
    }
    let _ = client_writer.flush();
    if listing {
        let code = std::str::from_utf8(&watch.head).ok()
            .and_then(|text| text.split_whitespace().nth(1)?.parse::<u16>().ok()).unwrap_or(0);
        if matches!(code, 409 | 502) { refresh_wifi(); }
        let stage = match code {
            401 | 403 => "browse_denied",
            200 if watch.body_from.is_some() && watch.short().is_none() => "browse_ok",
            _ => "browse_failed",
        };
        crate::nxlog::event(stage, "", serde_json::json!({
            "transport": transport_token(device_id), "status": code,
            "kind": if target_path.starts_with("/_nx_usb/photos/") { "photos" } else { "files" }
        }));
    }
    if let Some((got, want)) = watch.short() {
        // A window closing a video or picture early also ends here; the reason tells them apart.
        crate::nxlog::log(&format!(
            "iPhone answer ended at {} of {} over {}: {why}",
            mb(got),
            mb(want),
            link_name(device_id)
        ));
    }
    Ok(())
}

/// Build 76 review (B76-11): how often a stream from the iPhone checks that its key is still trusted.
const ACCESS_CHECK_BYTES: u64 = 1024 * 1024;

/// Build 76 review (B76-11): the message a stream ends with when its iPhone was revoked or disconnected.
const ACCESS_ENDED: &str = "This iPhone's access to this PC ended.";

/// Build 76 review (B76-11): checks, once per MiB passed, whether the key a stream started with was revoked
/// or disconnected since. A typed PIN is never withdrawn, so a PIN stream is never stopped by it.
struct AccessWatch<'a> {
    tunnels: &'a crate::phone_tunnel::PhoneTunnels,
    pin: Option<&'a str>,
    since: u64,
}

impl<'a> AccessWatch<'a> {
    fn new(tunnels: &'a crate::phone_tunnel::PhoneTunnels, pin: Option<&'a str>) -> Self {
        AccessWatch { tunnels, pin, since: 0 }
    }

    /// True when the stream must stop: `n` more bytes went by and the key is no longer trusted.
    fn ended(&mut self, n: usize) -> bool {
        let Some(pin) = self.pin else { return false };
        self.since += n as u64;
        if self.since < ACCESS_CHECK_BYTES {
            return false;
        }
        self.since = 0;
        self.tunnels.key_withdrawn(pin)
    }
}

/// Build 67: follows an HTTP answer passing through the proxy: its Content-Length and how much of
/// the body went by.
#[derive(Default)]
struct AnswerWatch {
    head: Vec<u8>,
    body_from: Option<usize>,
    want: Option<u64>,
    got: u64,
}

impl AnswerWatch {
    fn feed(&mut self, chunk: &[u8]) {
        if self.body_from.is_some() {
            self.got += chunk.len() as u64;
            return;
        }
        if self.head.len() > 32 * 1024 {
            return; // not an answer we can follow
        }
        self.head.extend_from_slice(chunk);
        if let Some(end) = self.head.windows(4).position(|w| w == b"\r\n\r\n") {
            self.body_from = Some(end + 4);
            self.got = (self.head.len() - end - 4) as u64;
            let text = String::from_utf8_lossy(&self.head[..end]);
            self.want = text.lines().find_map(|l| {
                let (k, v) = l.split_once(':')?;
                k.trim().eq_ignore_ascii_case("content-length").then(|| v.trim().parse().ok()).flatten()
            });
            self.head.truncate(end);
        }
    }

    /// `(received, expected)` when the body stopped before its Content-Length.
    fn short(&self) -> Option<(u64, u64)> {
        let want = self.want?;
        (self.got < want).then_some((self.got, want))
    }
}

// MARK: - Direct USB-to-PC Save & Streaming Store-ZIP

#[derive(Debug, Clone)]
struct PullItem {
    version: String,
    scope: String,
    kind: String, // "photo" | "file"
    id: String,
    root: String,
    path: String,
    name: String,
    format: String,
}

fn read_guard(version: &str, scope: &str) -> String {
    let mut guard = String::new();
    if !version.is_empty() { guard.push_str(&format!("&version={}", encode_query_component(version))); }
    if !scope.is_empty() { guard.push_str(&format!("&scope={}", encode_query_component(scope))); }
    guard
}

impl PullItem {
    fn iphone_download_target(&self) -> String {
        if self.kind == "photo" {
            let fmt = if self.format == "jpeg" { "jpeg" } else { "original" };
            format!(
                "/_nx_usb/photos/download?id={}&format={}",
                encode_query_component(&self.id),
                fmt
            )
        } else {
            format!(
                "/_nx_usb/files/download?root={}&path={}",
                encode_query_component(&self.root),
                encode_query_component(&self.path)
            ) + &read_guard(&self.version, &self.scope)
        }
    }

    fn safe_filename(&self) -> String {
        let mut name = self
            .name
            .replace(['/', '\\', ':', '*', '?', '"', '<', '>', '|', '\0'], "_")
            .trim()
            .to_string();
        if name.is_empty() || name == "." || name == ".." {
            name = format!("item-{}.bin", generate_hex_id().unwrap_or_else(|_| "0".into()));
        }
        if self.kind == "photo" && self.format == "jpeg" {
            let lower = name.to_lowercase();
            if lower.ends_with(".heic") || lower.ends_with(".heif") {
                if let Some(stem) = name.rsplit_once('.').map(|(s, _)| s) {
                    name = format!("{stem}.jpg");
                }
            }
        }
        name
    }
}

/// Minimal zero-dependency parser for `{"items":[{...}, {...}]}`.
fn parse_pull_items(json_text: &str) -> Result<Vec<PullItem>, String> {
    let key_pos = json_text
        .find("\"items\"")
        .ok_or_else(|| "Missing 'items' field".to_string())?;
    let after = &json_text[key_pos + 7..];
    let arr_start = after
        .find('[')
        .ok_or_else(|| "Expected array for 'items'".to_string())?;
    let slice = &after[arr_start + 1..];

    let mut items = Vec::new();
    let bytes = slice.as_bytes();
    let mut i = 0usize;
    let mut in_str = false;
    let mut esc = false;
    let mut depth = 0usize;
    let mut obj_start: Option<usize> = None;

    while i < bytes.len() {
        let b = bytes[i];
        if in_str {
            if esc {
                esc = false;
            } else if b == b'\\' {
                esc = true;
            } else if b == b'"' {
                in_str = false;
            }
            i += 1;
            continue;
        }
        match b {
            b'"' => in_str = true,
            b'{' => {
                if depth == 0 {
                    obj_start = Some(i);
                }
                depth += 1;
            }
            b'}' => {
                if depth > 0 {
                    depth -= 1;
                    if depth == 0 {
                        if let Some(start) = obj_start.take() {
                            let obj_str = &slice[start..=i];
                            let map = parse_flat_json_object(obj_str)
                                .ok_or_else(|| "Invalid item object in JSON".to_string())?;
                            let get_str = |k: &str| -> String {
                                match map.get(k) {
                                    Some(JsonVal::Str(s)) => s.clone(),
                                    _ => String::new(),
                                }
                            };
                            items.push(PullItem {
                                version: get_str("version"),
                                scope: get_str("scope"),
                                kind: get_str("kind"),
                                id: get_str("id"),
                                root: get_str("root"),
                                path: get_str("path"),
                                name: get_str("name"),
                                format: get_str("format"),
                            });
                        }
                    }
                }
            }
            b']' if depth == 0 => break,
            _ => {}
        }
        i += 1;
    }
    Ok(items)
}

/// Pictures the window can show, by file extension.
fn picture_mime(ext: &str) -> Option<&'static str> {
    Some(match ext {
        "jpg" | "jpeg" => "image/jpeg",
        "png" => "image/png",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "bmp" => "image/bmp",
        _ => return None,
    })
}

/// How long to wait for the iPhone to start answering a request.
const IPHONE_ANSWER_WAIT: Duration = Duration::from_secs(15);

const IPHONE_NO_ANSWER: &str = "The iPhone didn't answer. Open NewExplorer on the iPhone, keep it on screen, and try again.";

fn no_answer(e: io::Error) -> String {
    if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) {
        IPHONE_NO_ANSWER.to_string()
    } else {
        format!("The connection to the iPhone ended: {e}")
    }
}

/// Opens a streaming GET request to iPhone port 27889, reads response status/headers, and returns
/// the body reader along with optional Content-Length.
fn open_iphone_get(
    cfg: &Arc<UsbBridgeConfig>,
    device_id: IphoneLink,
    pin: &str,
    target: &str,
) -> Result<(BufReader<UsbStream>, Option<u64>), String> {
    open_iphone_get_with(cfg, device_id, pin, target, "", IPHONE_ANSWER_WAIT)
}

/// Build 67: `open_iphone_get` with extra request headers (a Range to go on from where a download
/// stopped) and a longer wait for the first answer (a photo kept in iCloud is fetched first).
fn open_iphone_get_with(
    cfg: &Arc<UsbBridgeConfig>,
    device_id: IphoneLink,
    pin: &str,
    target: &str,
    extra_headers: &str,
    answer_wait: Duration,
) -> Result<(BufReader<UsbStream>, Option<u64>), String> {
    open_iphone_get_meta(cfg, device_id, pin, target, extra_headers, answer_wait).map(|(r, m)| (r, m.content_length))
}

fn open_iphone_get_meta(
    cfg: &Arc<UsbBridgeConfig>,
    device_id: IphoneLink,
    pin: &str,
    target: &str,
    extra_headers: &str,
    answer_wait: Duration,
) -> Result<(BufReader<UsbStream>, AnswerMeta), String> {
    get_over(cfg, connect_iphone(cfg, device_id)?, pin, target, extra_headers, answer_wait)
}

/// Build 75 (NX075-05): `open_iphone_get_meta` on a connection already open (one the router chose).
fn get_over(
    cfg: &UsbBridgeConfig,
    s: UsbStream,
    pin: &str,
    target: &str,
    extra_headers: &str,
    answer_wait: Duration,
) -> Result<(BufReader<UsbStream>, AnswerMeta), String> {
    ask_over(s, "GET", pin, target, extra_headers, answer_wait).map_err(|e| {
        if e == AskFail::Status(401) {
            forget_turned_down_key(cfg, pin);
        }
        e.text()
    })
}

/// Why a request to the iPhone has no body to read.
#[derive(Clone, Debug, PartialEq)]
enum AskFail {
    /// It answered with this status.
    Status(u16),
    Broken(String),
}

impl AskFail {
    fn text(self) -> String {
        match self {
            AskFail::Status(code) => format!("iPhone returned HTTP {code}"),
            AskFail::Broken(e) => e,
        }
    }
}

/// Build 79 (NX079-02): one request on a connection already open. A refusal is only reported: what it means for
/// the pairing is the caller's to say, so an optional look can never end one.
fn ask_over(
    mut s: UsbStream,
    method: &str,
    pin: &str,
    target: &str,
    extra_headers: &str,
    answer_wait: Duration,
) -> Result<(BufReader<UsbStream>, AnswerMeta), AskFail> {
    let broken = |e: io::Error| AskFail::Broken(e.to_string());
    // The iPhone answers the request line within seconds when it's reachable; a link that has gone
    // quiet (Wi-Fi dropped, app suspended) must not keep the dashboard waiting for minutes.
    let _ = s.set_read_timeout(Some(answer_wait));
    let _ = s.set_write_timeout(Some(Duration::from_secs(20)));
    let req = format!(
        "{method} {target} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: {pin}\r\n{extra_headers}Connection: close\r\n\r\n"
    );
    s.write_all(req.as_bytes()).map_err(broken)?;
    s.flush().map_err(broken)?;

    let mut reader = BufReader::with_capacity(64 * 1024, s);
    let mut status_line = String::new();
    reader.read_line(&mut status_line).map_err(|e| AskFail::Broken(no_answer(e)))?;
    let code = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|c| c.parse::<u16>().ok())
        .unwrap_or(502);
    let mut headers: HashMap<String, String> = HashMap::new();
    loop {
        let mut line = String::new();
        let n = reader.read_line(&mut line).map_err(|e| AskFail::Broken(no_answer(e)))?;
        if n == 0 || line == "\r\n" || line == "\n" {
            break;
        }
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
        }
    }
    if status_line.is_empty() {
        return Err(AskFail::Broken(IPHONE_NO_ANSWER.to_string()));
    }
    // The answer has started; the file itself may pause longer between pieces.
    let _ = reader.get_ref().set_read_timeout(Some(Duration::from_secs(120)));
    if !(200..300).contains(&code) {
        return Err(AskFail::Status(code));
    }
    Ok((reader, AnswerMeta::from_headers(code, &headers)))
}

/// What the iPhone said about the body it is sending (Build 74, NX074-06).
#[derive(Clone, Debug, Default, PartialEq)]
struct AnswerMeta {
    code: u16,
    content_length: Option<u64>,
    /// Content-Range "bytes start-end/total".
    range: Option<(u64, u64, u64)>,
    /// X-NX-Version: which export of the photo these bytes come from.
    version: Option<String>,
    /// Build 75 (B74-5): the picture's real type, such as image/png or image/heic.
    content_type: Option<String>,
}

impl AnswerMeta {
    fn from_headers(code: u16, headers: &HashMap<String, String>) -> Self {
        let range = headers.get("content-range").and_then(|v| {
            let rest = v.trim().strip_prefix("bytes ")?;
            let (span, total) = rest.split_once('/')?;
            let (a, b) = span.split_once('-')?;
            Some((a.trim().parse().ok()?, b.trim().parse().ok()?, total.trim().parse().ok()?))
        });
        AnswerMeta {
            code,
            content_length: headers.get("content-length").and_then(|v| v.parse::<u64>().ok()),
            range,
            version: headers.get("x-nx-version").map(|v| v.trim().to_string()).filter(|v| !v.is_empty()),
            content_type: headers.get("content-type").and_then(|v| media_type(v)),
        }
    }
}

/// An image or video type from a Content-Type header, lower case and without parameters, or None when
/// the header names anything else. The viewer only ever shows pictures and videos.
fn media_type(value: &str) -> Option<String> {
    let t = value.split(';').next()?.trim().to_ascii_lowercase();
    let (kind, sub) = t.split_once('/')?;
    let ok = matches!(kind, "image" | "video")
        && !sub.is_empty()
        && t.len() <= 64
        && sub.bytes().all(|c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'+' | b'-'));
    ok.then_some(t)
}

/// How a read that already holds `have` bytes goes on with a new answer.
#[derive(Debug, PartialEq)]
enum ResumePlan {
    /// The answer is the rest of the same file: append it. Holds the total size.
    Append(Option<u64>),
    /// The answer is the whole file from its first byte: drop what was read and keep this.
    Restart(Option<u64>),
    /// The answer can't be joined to what was read and isn't the whole file: drop both and try again.
    Discard,
}

fn plan_resume(have: u64, total: Option<u64>, version: Option<&str>, meta: &AnswerMeta) -> ResumePlan {
    // Build 74 review: every number in the answer must agree. A Content-Range must run from its start to
    // the last byte of the file, inside the file, and a Content-Length, when given, must be its length.
    let length_fits = |len: u64| meta.content_length.is_none_or(|l| l == len);
    let whole = |m: &AnswerMeta| match (m.code, m.range) {
        (200, None) => Some(m.content_length),
        (206, Some((0, end, t))) if t > 0 && end.checked_add(1) == Some(t) && length_fits(t) => Some(Some(t)),
        _ => None,
    };
    if have == 0 {
        return match whole(meta) {
            Some(t) => ResumePlan::Restart(t),
            None => ResumePlan::Discard,
        };
    }
    let same_export = match (version, meta.version.as_deref()) {
        (Some(a), Some(b)) => a == b,
        // Without a version on both sides, the pieces can't be proven to match.
        _ => false,
    };
    match meta.range {
        Some((start, end, t))
            if meta.code == 206
                && start == have
                && start <= end
                && end.checked_add(1) == Some(t)
                && Some(t) == total
                && end.checked_sub(start).and_then(|d| d.checked_add(1)).is_some_and(length_fits)
                && same_export =>
        {
            ResumePlan::Append(total)
        }
        _ => match whole(meta) {
            Some(t) => ResumePlan::Restart(t),
            None => ResumePlan::Discard,
        },
    }
}

/// Whether the bytes are the export that `version` names. The iPhone's version is the first 32 hex
/// digits of the export's SHA-256. None when there is no version to check against (older iPhone app).
fn version_matches(data: &[u8], version: Option<&str>) -> Option<bool> {
    let v = version?;
    if v.len() != 32 || !v.bytes().all(|c| c.is_ascii_hexdigit()) {
        return None;
    }
    let mut hash = Sha256::new();
    hash.update(data);
    Some(hash.finalize_hex()[..32].eq_ignore_ascii_case(v))
}

/// How many more bytes to read: up to the end of the file when its size is known, and never past the
/// viewer's memory limit when it isn't.
fn read_budget(have: u64, total: Option<u64>, buf: usize) -> Result<usize, ()> {
    match total {
        Some(t) => Ok(t.saturating_sub(have).min(buf as u64) as usize),
        None if have >= VIEWER_MAX_BYTES => Err(()),
        None => Ok((VIEWER_MAX_BYTES - have).min(buf as u64) as usize),
    }
}

/// Largest picture the viewer holds in memory.
const VIEWER_MAX_BYTES: u64 = 512 * 1024 * 1024;

/// Build 75 (B74-7): the transport as a diagnostics token. "Wi-Fi" has a dash, which the exported-log
/// check drops, so events carry "usb" or "wifi" and the human log lines keep `link_name`.
fn transport_token(link: IphoneLink) -> &'static str {
    match link {
        IphoneLink::Usb(_) => "usb",
        IphoneLink::Wifi => "wifi",
    }
}

fn link_name(link: IphoneLink) -> &'static str {
    match link {
        IphoneLink::Usb(_) => "USB",
        IphoneLink::Wifi => "Wi-Fi",
    }
}

fn mb(n: u64) -> String {
    if n < 1_048_576 {
        format!("{} KB", n.div_ceil(1024))
    } else {
        format!("{:.1} MB", n as f64 / 1_048_576.0)
    }
}

/// Build 75 (NX075-07): true once the window closed its connection (a swipe or Close aborted the fetch), so a
/// read for it can stop. Bytes the window sent don't count: only a closed connection does.
fn window_left(sock: &TcpStream) -> bool {
    if sock.set_nonblocking(true).is_err() {
        return false;
    }
    let mut probe = [0u8; 1];
    let left = match sock.peek(&mut probe) {
        Ok(0) => true,
        Ok(_) => false,
        Err(e) => !matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted),
    };
    let _ = sock.set_nonblocking(false);
    left
}

/// Build 67: gets a whole file from the iPhone. When the answer stops before its Content-Length,
/// it asks again from the byte where it stopped (a Range request), up to 4 tries in all, and writes
/// one log line per try that ended early and one when it's done. Never logs the id or a file name.
fn fetch_whole_from_iphone(
    cfg: &Arc<UsbBridgeConfig>,
    status: &RwLock<UsbStatusSnapshot>,
    link: IphoneLink,
    pin: &str,
    target: &str,
    what: &str,
    left: &(dyn Fn() -> bool + Sync),
) -> Result<(Vec<u8>, String), String> {
    // Build 75 (NX075-05): a read that breaks goes on over the other link to the same iPhone. What the
    // iPhone offers comes from its last ping, so the viewer asks nothing extra first.
    // Build 75 (NX075-07): `left` is true once the window stopped waiting; no try starts after that and the
    // read stops at the next piece, so swiping through photos never piles up reads.
    let env = LiveRoutes { cfg, status };
    let phone = status.read().unwrap_or_else(|p| p.into_inner()).phone.clone();
    let router = IphoneLinkRouter::known(&env, pin, link, phone, left, "");
    let started = Instant::now();
    let mut data: Vec<u8> = Vec::new();
    let mut total: Option<u64> = None;
    let mut version: Option<String> = None;
    let mut ctype = String::new();
    let mut last_err = String::new();
    let op = generate_hex_id().map_err(|e|e.to_string())?;
    for attempt in 1..=4u32 {
        if left() {
            crate::nxlog::event("viewer_abandoned",&op,serde_json::json!({"attempt":attempt,"offset":data.len()}));
            return Err("The viewer stopped waiting.".into());
        }
        let from = data.len() as u64;
        let range = if from > 0 { format!("Range: bytes={from}-\r\n") } else { String::new() };
        crate::nxlog::event("viewer_read",&op,serde_json::json!({"attempt":attempt,"offset":from,"transport":transport_token(router.link())}));
        let range = format!("{range}X-NX-Operation: {op}\r\nX-NX-Want-Version: 1\r\n");
        let opened = router.open().and_then(|s| get_over(cfg, s, pin, target, &range, Duration::from_secs(60)));
        let (mut rd, meta) = match opened {
            Ok(v) => v,
            Err(e) => {
                crate::nxlog::log(&format!(
                    "iPhone {what}: try {attempt} over {} couldn't start after {:.1} s",
                    link_name(router.link()),
                    started.elapsed().as_secs_f64()
                ));
                if e.contains("HTTP 4") {
                    return Err(e);
                }
                last_err = e;
                thread::sleep(Duration::from_millis(400));
                continue;
            }
        };
        // Build 74 (NX074-06): append only the right part of the same export; a whole answer starts
        // over, anything else is dropped. A 200 body is never added to bytes already read.
        match plan_resume(from, total, version.as_deref(), &meta) {
            ResumePlan::Append(_) => {}
            ResumePlan::Restart(t) => {
                if from > 0 {
                    crate::nxlog::event("viewer_restart",&op,serde_json::json!({"attempt":attempt,"status":meta.code}));
                }
                data.clear();
                total = t;
                version = meta.version.clone();
                // Build 75 (NX075-07): the type the iPhone gave, empty when none; the caller decides.
                ctype = meta.content_type.clone().unwrap_or_default();
            }
            ResumePlan::Discard => {
                crate::nxlog::event("viewer_discard",&op,serde_json::json!({"attempt":attempt,"status":meta.code}));
                data.clear();
                total = None;
                version = None;
                last_err = "the iPhone sent a part that didn't fit".into();
                continue;
            }
        }
        if total.unwrap_or(0) > VIEWER_MAX_BYTES {
            return Err("This photo is too large to show here. Save it to the PC to open it.".into());
        }
        let mut buf = vec![0u8; 256 * 1024];
        let why = loop {
            let want = match read_budget(data.len() as u64, total, buf.len()) {
                Ok(0) => break String::new(),
                Ok(n) => n,
                // No size given and the limit reached: more is still coming, so it can't be shown.
                Err(()) => return Err("This photo is too large to show here. Save it to the PC to open it.".into()),
            };
            if left() {
                crate::nxlog::event("viewer_abandoned",&op,serde_json::json!({"attempt":attempt,"offset":data.len()}));
                return Err("The viewer stopped waiting.".into());
            }
            match rd.read(&mut buf[..want]) {
                Ok(0) => break "the iPhone closed the connection".to_string(),
                Ok(n) => {
                    data.extend_from_slice(&buf[..n]);
                    if total.is_some_and(|t| data.len() as u64 >= t) {
                        break String::new();
                    }
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => {
                    break "nothing arrived for 120 s".to_string()
                }
                Err(e) => break format!("{:?}", e.kind()),
            }
        };
        let complete = match total {
            Some(t) => data.len() as u64 >= t,
            None => why == "the iPhone closed the connection" && !data.is_empty(),
        };
        // Build 74 review: a finished read must be the export the iPhone named, byte for byte.
        if complete && version_matches(&data, version.as_deref()) == Some(false) {
            crate::nxlog::event("viewer_digest_mismatch",&op,serde_json::json!({"attempt":attempt}));
            data.clear();
            total = None;
            version = None;
            last_err = "the photo arrived damaged".into();
            continue;
        }
        match total {
            Some(t) if data.len() as u64 >= t => {
                data.truncate(t as usize);
                crate::nxlog::log(&format!(
                    "iPhone {what}: {} in {:.1} s over {}{}",
                    mb(t),
                    started.elapsed().as_secs_f64(),
                    link_name(link),
                    if attempt > 1 { format!(", after {} tries", attempt) } else { String::new() }
                ));
                return Ok((data, ctype));
            }
            None if why == "the iPhone closed the connection" && !data.is_empty() => {
                crate::nxlog::log(&format!(
                    "iPhone {what}: {} (no size given) in {:.1} s over {}",
                    mb(data.len() as u64),
                    started.elapsed().as_secs_f64(),
                    link_name(link)
                ));
                return Ok((data, ctype));
            }
            _ => {
                crate::nxlog::log(&format!(
                    "iPhone {what}: try {attempt} over {} stopped at {} of {} after {:.1} s: {why}",
                    link_name(link),
                    mb(data.len() as u64),
                    total.map(mb).unwrap_or_else(|| "an unknown size".into()),
                    started.elapsed().as_secs_f64()
                ));
                last_err = why;
                if total.is_none() {
                    data.clear();
                }
            }
        }
    }
    Err(format!(
        "The photo stopped arriving from the iPhone ({last_err}). Try again, or save it to the PC."
    ))
}

fn unique_dest_path(dir: &Path, desired: &str) -> PathBuf {
    let candidate = dir.join(desired);
    if !candidate.exists() {
        return candidate;
    }
    let (stem, ext) = match desired.rsplit_once('.') {
        Some((s, e)) if !s.is_empty() => (s, format!(".{e}")),
        _ => (desired, String::new()),
    };
    for n in 1..10_000 {
        let alt = dir.join(format!("{stem} ({n}){ext}"));
        if !alt.exists() {
            return alt;
        }
    }
    dir.join(format!(
        "{stem}-{}{ext}",
        generate_hex_id().unwrap_or_else(|_| "dup".into())
    ))
}

/// Build 79 (NX079-02, 06): the window and the iPhone a running Save to PC belongs to.
struct LiveWorld<'a> {
    ui: &'a UiSession,
    cfg: &'a UsbBridgeConfig,
    status: &'a Arc<RwLock<UsbStatusSnapshot>>,
    generation: AtomicUsize,
    /// Shared with the reports to the iPhone.
    pin: Arc<Mutex<String>>,
    /// The iPhone, by its own id, or by its cable for an app too old to have one.
    phone: Option<String>,
    cable: (Option<String>, Option<u32>),
}

impl LiveWorld<'_> {
    fn capture<'a>(ui: &'a UiSession, cfg: &'a UsbBridgeConfig, status: &'a Arc<RwLock<UsbStatusSnapshot>>, session: &ReadSession, pin: &str) -> LiveWorld<'a> {
        let st = status.read().unwrap_or_else(|p| p.into_inner()).clone();
        LiveWorld {
            ui, cfg, status, generation: AtomicUsize::new(session.generation), pin: Arc::new(Mutex::new(pin.to_string())),
            phone: connected_phone_id(cfg, status), cable: (st.device_serial, st.device_id),
        }
    }
}

impl save_run::SaveWorld for LiveWorld<'_> {
    fn ended(&self) -> bool {
        self.ui.shutdown.load(Ordering::Acquire) || self.cfg.phone_tunnels.key_withdrawn(&self.pin())
    }

    fn locked(&self) -> bool {
        self.generation.load(Ordering::Acquire) != self.ui.unlock_generation.load(Ordering::Acquire)
    }

    fn phone(&self) -> Option<PhoneCaps> {
        let st = self.status.read().unwrap_or_else(|p| p.into_inner()).clone();
        if st.state != "connected" { return None; }
        let ours = match &self.phone {
            Some(id) => connected_phone_id(self.cfg, self.status).as_ref() == Some(id),
            None => st.phone.phone_id.is_none() && (st.device_serial, st.device_id) == self.cable,
        };
        ours.then_some(st.phone)
    }

    fn pin(&self) -> String {
        self.pin.lock().unwrap_or_else(|p| p.into_inner()).clone()
    }

    fn resumed(&self, pin: Option<String>) {
        self.generation.store(self.ui.unlock_generation.load(Ordering::Acquire), Ordering::Release);
        // What the window is unlocked with counts only while this save's own iPhone is the one connected.
        if let Some(pin) = pin.filter(|_| save_run::SaveWorld::phone(self).is_some()) {
            *self.pin.lock().unwrap_or_else(|p| p.into_inner()) = pin;
        }
    }
}

/// Copies the chosen photos and files into the shared folder. The window's request waits for the end, however
/// long that takes; what may happen meanwhile is in save_job.rs, the copy itself in usb_bridge/save_run.rs.
fn handle_save_from_iphone(
    head: &HttpRequestHead,
    reader: &mut BufReader<TcpStream>,
    writer: &mut TcpStream,
    cfg: &Arc<UsbBridgeConfig>,
    status: &Arc<RwLock<UsbStatusSnapshot>>,
    pin: &str,
    ui: &UiSession,
) -> io::Result<()> {
    let body = read_small_body(reader, head)?;
    let Some(device_id) = current_connected_device(status) else {
        return write_resp(
            writer,
            503,
            "Service Unavailable",
            "text/plain; charset=utf-8",
            b"NewExplorer on the iPhone is not connected.",
            &[],
        );
    };
    let items = match parse_pull_items(&String::from_utf8_lossy(&body)) {
        Ok(list) if !list.is_empty() => list,
        Ok(_) => {
            return write_resp(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"No items selected.",
                &[],
            );
        }
        Err(e) => {
            return write_resp(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                e.as_bytes(),
                &[],
            );
        }
    };

    // The items go to the folder that is shared now, also when another one is chosen meanwhile.
    let dest_dir = cfg.shared_root.read().unwrap().clone();
    let session = ReadSession::capture(ui, cfg, status, head.header("x-nx-browse"));
    let world = LiveWorld::capture(ui, cfg, status, &session, pin);
    let still_bound = || session.current(ui, cfg, status) && *cfg.shared_root.read().unwrap() == dest_dir;
    let refuse = |w: &mut TcpStream, text: &str| write_resp(w, 409, "Conflict", "text/plain; charset=utf-8", text.as_bytes(), &[]);
    if !still_bound() { return refuse(writer, SAVE_UNBOUND); }
    let started = {
        static CLOCK: Mutex<u64> = Mutex::new(0);
        next_save_start(&CLOCK, SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default().as_millis() as u64)
    };
    let save = Arc::new(SaveJob::new(SaveProgress::new(generate_hex_id()?, started, items[0].safe_filename(), items.len())));
    {
        let mut slot = ui.save.lock().unwrap();
        if let Some(other) = slot.as_ref().map(|p| p.lock()).filter(|p| p.active()) {
            let text = if other.state == "paused" {
                "A paused Save to PC is holding this one up. Resume or cancel it first."
            } else {
                "Another Save to PC job is active."
            };
            drop(other);
            return refuse(writer, text);
        }
        *slot = Some(save.clone());
    }
    let _ends = SaveEnds(save.clone());
    let operation = save.lock().id.clone();
    // Build 75 (NX075-05): reads that break go on over the cable or Wi-Fi, from the same iPhone only.
    let env: Arc<dyn RouteEnv + Send + Sync> = Arc::new(OwnRoutes { cfg: cfg.clone(), status: status.clone() });
    use save_run::SaveWorld as _;
    let cancelled = || save.lock().cancel || world.ended();
    // Pause also ends a search for the route: the save goes and stands still.
    let halted = || save.step() != crate::save_job::Step::Go || world.ended();
    let phone = probe_route(&*env, device_id, None, pin, &cancelled).unwrap_or_default();
    save.lock().knows = phone.has(crate::save_job::SAVE_CONTROL);
    let mut router = IphoneLinkRouter::known(&*env, pin, device_id, phone, &halted, &operation);
    router.peer_build = status.read().ok().and_then(|st| st.iphone_version.as_deref().and_then(build_number));
    crate::nxlog::event("save_start",&operation,serde_json::json!({"count":items.len(),"transport":transport_token(device_id)}));
    let link: SharedLink = Arc::new(Mutex::new((router.link(), router.phone_id().map(str::to_string))));
    {
        let (cfg, status, link, pin, save) = (cfg.clone(), status.clone(), link.clone(), world.pin.clone(), save.clone());
        thread::spawn(move || report_save_progress(cfg, status, link, pin, save));
    }
    if !still_bound() { return refuse(writer, SAVE_UNBOUND); }
    let mut copy = save_run::SaveCopy {
        cfg, env: env.clone(), world: &world, save: &save, router, dest: &dest_dir, link, op: operation.clone(),
        epoch: session.epoch.clone(), clock: PhaseClock::new(), hashed: true, bytes: 0, cable: crate::save_job::CablePlan::new(),
        real_progress: crate::save_job::REAL_PROGRESS, recheck: save_run::RECHECK, moved_at: 0, anew: false,
    };
    let end = copy.run(&items);
    // Build 75 (NX075-09): one `transfer_timing` record when the job ends, however it ends.
    // Build 79 (NX079-02): it is verified when every item was proven by its SHA-256, not only by its version.
    let (saved, pauses) = { let p = save.lock(); (p.saved, p.pauses()) };
    copy.clock.paused(pauses.0, pauses.1);
    copy.clock.record(&operation, &TimingFacts {
        kind: "to_pc",
        outcome: match &end { Ok(()) => "done", Err(save_run::Halt::Cancelled) => "cancelled", Err(_) => "failed" },
        engine: "pc_save_stream", initiator: "pc", route: copy.router.stats(), verified: copy.hashed,
        peer_build: copy.router.peer_build, chunk: SPLICE_BUF as u64, workers: 1,
        tuning: TuningFacts { workload: (if items.len() <= 1 { "one" } else { "batch" }).to_string(), ..TuningFacts::default() },
    });
    // What a batch that stopped halfway already kept is always said.
    let kept = if saved > 0 && items.len() > 1 { format!(" {saved} of {} saved.", items.len()) } else { String::new() };
    match end {
        Ok(()) => {
            save.done();
            let json = serde_json::json!({"ok": true, "saved": saved, "bytes": copy.bytes, "destination": strip_verbatim_prefix(&dest_dir)});
            write_resp(writer, 200, "OK", "application/json; charset=utf-8", json.to_string().as_bytes(), &[])
        }
        Err(save_run::Halt::Cancelled) => refuse(writer, &format!("Save to PC cancelled.{kept}")),
        Err(save_run::Halt::Ended) => refuse(writer, &format!("{SAVE_UNBOUND}{kept}")),
        Err(save_run::Halt::Failed(code, why)) => write_resp(writer, code, "Error", "text/plain; charset=utf-8", format!("{why}{kept}").as_bytes(), &[]),
    }
}

const SAVE_UNBOUND: &str = "Connection changed. Refresh first.";

fn zip32(n: u64) -> io::Result<u32> {
    if n >= u32::MAX as u64 { return Err(io::Error::other("ZIP64 is required.")); }
    Ok(n as u32)
}

fn require_length(got: u64, want: u64) -> io::Result<()> {
    if got != want { return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "Incomplete iPhone file.")); }
    Ok(())
}

/// Streams a valid PKWARE Store ZIP (Method 0 + UTF-8 + Data Descriptor) directly over HTTP
/// with chunked transfer encoding and constant RAM.
fn handle_download_zip(
    head: &HttpRequestHead,
    reader: &mut BufReader<TcpStream>,
    writer: &mut TcpStream,
    cfg: &Arc<UsbBridgeConfig>,
    status: &Arc<RwLock<UsbStatusSnapshot>>,
    pin: &str,
    ui: &UiSession,
) -> io::Result<()> {
    let session = ReadSession::capture(ui, cfg, status, head.header("x-nx-browse"));
    let check = || {
        if session.current(ui, cfg, status) && !cfg.phone_tunnels.key_withdrawn(pin) { Ok(()) }
        else { Err(io::Error::new(io::ErrorKind::PermissionDenied, ACCESS_ENDED)) }
    };
    let body = read_small_body(reader, head)?;
    let Some(device_id) = current_connected_device(status) else {
        return write_resp(
            writer,
            503,
            "Service Unavailable",
            "text/plain; charset=utf-8",
            b"NewExplorer on the iPhone is not connected.",
            &[],
        );
    };
    let items = match parse_pull_items(&String::from_utf8_lossy(&body)) {
        Ok(list) if !list.is_empty() => list,
        _ => {
            return write_resp(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"No items selected.",
                &[],
            );
        }
    };

    // Send HTTP headers with Transfer-Encoding: chunked so we never buffer the ZIP in RAM.
    let hdr = "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Disposition: attachment; filename=\"NewExplorer-USB.zip\"\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
    writer.write_all(hdr.as_bytes())?;

    struct ChunkWriter<'a> {
        inner: &'a mut TcpStream,
        written: u64,
    }
    impl<'a> ChunkWriter<'a> {
        fn send(&mut self, data: &[u8]) -> io::Result<()> {
            if data.is_empty() {
                return Ok(());
            }
            let prefix = format!("{:x}\r\n", data.len());
            self.inner.write_all(prefix.as_bytes())?;
            self.inner.write_all(data)?;
            self.inner.write_all(b"\r\n")?;
            self.written += data.len() as u64;
            Ok(())
        }
        fn finish(self) -> io::Result<()> {
            self.inner.write_all(b"0\r\n\r\n")?;
            self.inner.flush()
        }
    }

    struct CdEntry {
        name: Vec<u8>,
        crc: u32,
        size: u32,
        offset: u32,
    }

    let mut cw = ChunkWriter {
        inner: writer,
        written: 0,
    };
    let mut cd_entries: Vec<CdEntry> = Vec::new();
    let mut used_names: HashMap<String, usize> = HashMap::new();
    let mut buf = vec![0u8; 64 * 1024];
    // Build 76 review (B76-11): the ZIP stops when the iPhone it comes from is revoked or disconnected.
    let mut access = AccessWatch::new(&cfg.phone_tunnels, Some(pin));

    for item in &items {
        check()?;
        let (mut upstream, expected_len) = open_iphone_get(cfg, device_id, pin, &session.target(item.iphone_download_target())).map_err(io::Error::other)?;
        check()?;
        let expected = expected_len.ok_or_else(|| io::Error::other("Cannot verify ZIP entry length."))?;
        if expected >= u32::MAX as u64 || cd_entries.len() >= 65534 { return Err(io::Error::other("ZIP64 is required.")); }
        let raw_name = item.safe_filename();
        let unique_name = {
            let count = used_names.entry(raw_name.to_lowercase()).or_insert(0);
            *count += 1;
            if *count == 1 {
                raw_name
            } else {
                match raw_name.rsplit_once('.') {
                    Some((s, e)) => format!("{s} ({}).{e}", *count - 1),
                    None => format!("{raw_name} ({})", *count - 1),
                }
            }
        };
        let name_bytes = unique_name.into_bytes();
        if name_bytes.len() > u16::MAX as usize { return Err(io::Error::other("ZIP entry name too long.")); }
        let local_offset = zip32(cw.written)?;

        // Local File Header (flags: bit 3 data descriptor + bit 11 UTF-8 = 0x0808, method 0 store).
        let mut lfh = Vec::with_capacity(30 + name_bytes.len());
        lfh.extend_from_slice(&0x0403_4b50u32.to_le_bytes());
        lfh.extend_from_slice(&20u16.to_le_bytes()); // version needed: 2.0
        lfh.extend_from_slice(&0x0808u16.to_le_bytes());
        lfh.extend_from_slice(&0u16.to_le_bytes()); // method: store
        lfh.extend_from_slice(&0u16.to_le_bytes()); // mod time
        lfh.extend_from_slice(&0u16.to_le_bytes()); // mod date
        lfh.extend_from_slice(&0u32.to_le_bytes()); // crc32 in descriptor
        lfh.extend_from_slice(&0u32.to_le_bytes()); // comp size in descriptor
        lfh.extend_from_slice(&0u32.to_le_bytes()); // uncomp size in descriptor
        lfh.extend_from_slice(&(name_bytes.len() as u16).to_le_bytes());
        lfh.extend_from_slice(&0u16.to_le_bytes()); // extra len
        lfh.extend_from_slice(&name_bytes);
        cw.send(&lfh)?;

        let mut crc = Crc32::new();
        let mut file_size = 0u64;
        loop {
            let to_read = match expected_len {
                Some(exp) => {
                    let rem = exp.saturating_sub(file_size);
                    if rem == 0 {
                        break;
                    }
                    buf.len().min(rem as usize)
                }
                None => buf.len(),
            };
            let n = upstream.read(&mut buf[..to_read])?;
            if n == 0 {
                break;
            }
            if access.ended(n) {
                return Err(io::Error::new(io::ErrorKind::PermissionDenied, ACCESS_ENDED));
            }
            crc.update(&buf[..n]);
            cw.send(&buf[..n])?;
            file_size += n as u64;
        }
        let crc_val = crc.finalize();
        require_length(file_size, expected)?;
        let size32 = zip32(file_size)?;

        // Data Descriptor (16 bytes).
        let mut dd = Vec::with_capacity(16);
        dd.extend_from_slice(&0x0807_4b50u32.to_le_bytes());
        dd.extend_from_slice(&crc_val.to_le_bytes());
        dd.extend_from_slice(&size32.to_le_bytes());
        dd.extend_from_slice(&size32.to_le_bytes());
        cw.send(&dd)?;

        cd_entries.push(CdEntry {
            name: name_bytes,
            crc: crc_val,
            size: size32,
            offset: local_offset,
        });
    }

    // Central Directory + End of Central Directory.
    let cd_start = zip32(cw.written)?;
    let mut cd = Vec::new();
    for e in &cd_entries {
        cd.extend_from_slice(&0x0201_4b50u32.to_le_bytes());
        cd.extend_from_slice(&20u16.to_le_bytes()); // version made by
        cd.extend_from_slice(&20u16.to_le_bytes()); // version needed
        cd.extend_from_slice(&0x0808u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes()); // method: store
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&e.crc.to_le_bytes());
        cd.extend_from_slice(&e.size.to_le_bytes());
        cd.extend_from_slice(&e.size.to_le_bytes());
        cd.extend_from_slice(&(e.name.len() as u16).to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes()); // extra len
        cd.extend_from_slice(&0u16.to_le_bytes()); // comment len
        cd.extend_from_slice(&0u16.to_le_bytes()); // disk start
        cd.extend_from_slice(&0u16.to_le_bytes()); // internal attrs
        cd.extend_from_slice(&0u32.to_le_bytes()); // external attrs
        cd.extend_from_slice(&e.offset.to_le_bytes());
        cd.extend_from_slice(&e.name);
    }
    let cd_size = zip32(cd.len() as u64)?;
    cw.send(&cd)?;

    let mut eocd = Vec::with_capacity(22);
    eocd.extend_from_slice(&0x0605_4b50u32.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    eocd.extend_from_slice(&(cd_entries.len() as u16).to_le_bytes());
    eocd.extend_from_slice(&(cd_entries.len() as u16).to_le_bytes());
    eocd.extend_from_slice(&cd_size.to_le_bytes());
    eocd.extend_from_slice(&cd_start.to_le_bytes());
    eocd.extend_from_slice(&0u16.to_le_bytes());
    check()?;
    cw.send(&eocd)?;
    cw.finish()
}

pub(crate) fn encode_query_component(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for &b in raw.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            use std::fmt::Write as _;
            let _ = write!(out, "%{b:02X}");
        }
    }
    out
}


// MARK: - Companion window (build 55)

const APP_INDEX: &[u8] = include_bytes!("../ui/index.html");
const APP_CSS: &[u8] = include_bytes!("../ui/app.css");
const APP_JS: &[u8] = include_bytes!("../ui/app.js");
const APP_FONT: &[u8] = include_bytes!("../ui/Inter.woff2");
const APP_LOGO: &[u8] = include_bytes!("../ui/logo.png");

fn serve_app_asset(writer: &mut TcpStream, path: &str, ui: &UiSession) -> io::Result<()> {
    let (ctype, body): (&str, &[u8]) = match path {
        "/app" | "/app/" | "/app/index.html" => ("text/html; charset=utf-8", APP_INDEX),
        "/app/app.css" => ("text/css; charset=utf-8", APP_CSS),
        "/app/app.js" => ("text/javascript; charset=utf-8", APP_JS),
        "/app/Inter.woff2" => ("font/woff2", APP_FONT),
        "/app/logo.png" => ("image/png", APP_LOGO),
        _ => return write_resp(writer, 404, "Not Found", "text/plain; charset=utf-8", b"Not Found", &[]),
    };
    if path == "/app" {
        return write_resp(writer, 301, "Moved Permanently", "text/plain; charset=utf-8", b"", &[("Location", "/app/")]);
    }
    let cookie = format!("{UI_COOKIE}={}; Path=/; HttpOnly; SameSite=Strict", ui.secret);
    let mut extra: Vec<(&str, &str)> = vec![("Cache-Control", "no-store"), ("X-Content-Type-Options", "nosniff")];
    if ctype.starts_with("text/html") {
        extra.push(("Set-Cookie", cookie.as_str()));
        extra.push(("Content-Security-Policy", "default-src 'self'; img-src 'self' data: blob:; media-src 'self' blob:; style-src 'self' 'unsafe-inline'; connect-src 'self' ipc: http://ipc.localhost; frame-ancestors 'none'"));
    }
    write_resp(writer, 200, "OK", ctype, body, &extra)
}

fn write_reply(writer: &mut TcpStream, r: crate::pc_files::Reply) -> io::Result<()> {
    write_resp(writer, r.code, r.reason(), r.content_type, &r.body, &[("Cache-Control", "no-store")])
}

/// nxcompanion://pair?v=1&url=…&token=…&fp=…&name=…, the link NewExplorer on the iPhone scans.
fn pairing_link(cfg: &UsbBridgeConfig) -> Option<String> {
    let url = cfg.lan.url().filter(|u| u.starts_with("https://"))?;
    if cfg.lan_token.is_empty() {
        return None;
    }
    let fp: String = cfg.lan_fingerprint.chars().filter(|c| c.is_ascii_hexdigit()).collect::<String>().to_ascii_uppercase();
    Some(format!(
        "nxcompanion://pair?v=1&url={}&token={}&fp={}&name={}",
        encode_query_component(&url),
        encode_query_component(&cfg.lan_token),
        fp,
        encode_query_component(&cfg.hostname)
    ))
}

fn pairing_qr_svg(cfg: &UsbBridgeConfig) -> Option<String> {
    let link = pairing_link(cfg)?;
    let code = qrcode::QrCode::with_error_correction_level(link.as_bytes(), qrcode::EcLevel::M).ok()?;
    Some(
        code.render::<qrcode::render::svg::Color>()
            .min_dimensions(232, 232)
            .quiet_zone(true)
            .dark_color(qrcode::render::svg::Color("#1d1d1f"))
            .light_color(qrcode::render::svg::Color("#ffffff"))
            .build(),
    )
}

fn read_iphone_answer<R: Read>(mut reader: BufReader<R>) -> Result<(u16, Vec<u8>), String> {
    // Build 74 review: a reply that ends early is an error, never a made-up status, so the caller can
    // check what the iPhone kept instead of guessing. Before, a clean close read as a 502 refusal.
    let mut line = String::new();
    let n = reader.read_line(&mut line).map_err(|e| e.to_string())?;
    if n == 0 {
        return Err("The iPhone closed the connection without answering.".into());
    }
    let mut parts = line.split_whitespace();
    let code = match (parts.next(), parts.next().and_then(|c| c.parse::<u16>().ok())) {
        (Some(v), Some(c)) if v.starts_with("HTTP/") && (100..600).contains(&c) => c,
        _ => return Err("The iPhone's answer could not be read.".into()),
    };
    let mut len: Option<usize> = None;
    loop {
        let mut h = String::new();
        let n = reader.read_line(&mut h).map_err(|e| e.to_string())?;
        if n == 0 {
            return Err("The iPhone's answer was cut off.".into());
        }
        if h == "\r\n" || h == "\n" {
            break;
        }
        if let Some((k, v)) = h.split_once(':') {
            if k.trim().eq_ignore_ascii_case("content-length") {
                len = Some(v.trim().parse().map_err(|_| "The iPhone's answer could not be read.".to_string())?);
            }
        }
    }
    let mut body = Vec::new();
    match len {
        Some(n) => {
            body.resize(n.min(1 << 20), 0);
            reader.read_exact(&mut body).map_err(|_| "The iPhone's answer was cut off.".to_string())?;
        }
        None => {
            // Build 75 (B74-4): without a length the body runs to the close; a read error there means
            // the answer was cut off, never an empty success.
            reader.take(1 << 20).read_to_end(&mut body).map_err(|_| "The iPhone's answer was cut off.".to_string())?;
        }
    }
    Ok((code, body))
}

/// What a check after a lost answer showed about a file sent to the iPhone.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Delivery {
    /// The file there has exactly the bytes that were sent.
    Arrived,
    /// The file there is missing or has other bytes.
    NotKept,
    /// The check could not be made or read, for example on an older iPhone app.
    Unknown,
}

fn judge_delivery(probe: &Result<(u16, Vec<u8>), String>, sent_sha256: &str) -> Delivery {
    let Ok((200, body)) = probe else { return Delivery::Unknown };
    let Ok(v) = serde_json::from_slice::<serde_json::Value>(body) else { return Delivery::Unknown };
    match (v["sha256"].as_str(), v["version"].as_str()) {
        (Some(d), _) if d.eq_ignore_ascii_case(sent_sha256) => Delivery::Arrived,
        (Some(d), _) if d.len() == 64 => Delivery::NotKept,
        // No file at the name: whatever was sent was not kept.
        (None, Some("")) => Delivery::NotKept,
        _ => Delivery::Unknown,
    }
}

/// Asks a few times, because the iPhone may still be checking and saving the file when the answer is lost.
fn confirm_delivery(ask: &mut dyn FnMut() -> Result<(u16, Vec<u8>), String>, sent_sha256: &str, tries: usize, pause: Duration) -> Delivery {
    let mut last = Delivery::Unknown;
    for attempt in 0..tries.max(1) {
        if attempt > 0 {
            thread::sleep(pause);
        }
        last = judge_delivery(&ask(), sent_sha256);
        if last == Delivery::Arrived {
            break;
        }
    }
    last
}

fn iphone_join(folder: &str, name: &str) -> String {
    let f = folder.trim_end_matches('/');
    if f.is_empty() { format!("/{name}") } else { format!("{f}/{name}") }
}

/// Build 79 (NX079-06): `GET` lists the unfinished copies left behind; `POST` with their ids removes them, only
/// when the person chose it.
fn leftovers_route(method: &str, body: &[u8], stages: &crate::stages::Stages) -> crate::pc_files::Reply {
    use crate::pc_files::Reply;
    let list = || stages.left().iter().map(|l| serde_json::json!({"id": l.id, "size": l.size, "at": l.at})).collect::<Vec<_>>();
    match method {
        "GET" => Reply::json(serde_json::json!({"files": list()})),
        "POST" => {
            let v: serde_json::Value = serde_json::from_slice(body).unwrap_or_default();
            let ids: Vec<String> = v["ids"].as_array().map(|a| a.iter().filter_map(|i| i.as_str().map(str::to_string)).collect()).unwrap_or_default();
            if v["action"] != "remove" { return bad("Unknown request."); }
            let removed = stages.remove(&ids);
            crate::nxlog::event("leftovers", "", serde_json::json!({"item": removed, "count": ids.len()}));
            Reply::json(serde_json::json!({"removed": removed, "left": list().len()}))
        }
        _ => bad("Unknown request."),
    }
}

fn not_connected() -> crate::pc_files::Reply {
    crate::pc_files::Reply { code: 503, content_type: "text/plain; charset=utf-8", body: b"NewExplorer on the iPhone is not connected.".to_vec() }
}

fn bad(msg: &str) -> crate::pc_files::Reply {
    crate::pc_files::Reply { code: 400, content_type: "text/plain; charset=utf-8", body: msg.as_bytes().to_vec() }
}

fn started(id: &str) -> crate::pc_files::Reply {
    crate::pc_files::Reply { code: 200, content_type: "application/json; charset=utf-8", body: format!("{{\"id\":{}}}", json_escape(id)).into_bytes() }
}

/// Build 74 (NX074-05): a PC file as it was when its fingerprint was taken, before sending.
#[derive(Clone, Debug, PartialEq)]
struct SourceSnapshot {
    len: u64,
    modified: Option<SystemTime>,
    sha256: String,
}

/// Why a checked send stopped before the iPhone could keep the file.
#[derive(Debug, PartialEq)]
enum SendStop {
    Cancelled,
    Shorter,
    Changed,
    Write,
}

fn source_stat(path: &Path) -> Option<(u64, Option<SystemTime>)> {
    fs::metadata(path).ok().map(|m| (m.len(), m.modified().ok()))
}

/// Reads the first `len` bytes of the file once to fingerprint them.
fn snapshot_source(path: &Path, len: u64, cancelled: &dyn Fn() -> bool) -> Result<SourceSnapshot, SendStop> {
    let before = source_stat(path).ok_or(SendStop::Changed)?;
    let mut f = fs::File::open(path).map_err(|_| SendStop::Changed)?;
    let mut hash = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    let mut done = 0u64;
    while done < len {
        if cancelled() { return Err(SendStop::Cancelled); }
        let want = ((len - done) as usize).min(buf.len());
        let n = f.read(&mut buf[..want]).map_err(|_| SendStop::Changed)?;
        if n == 0 { return Err(SendStop::Shorter); }
        hash.update(&buf[..n]);
        done += n as u64;
    }
    if before.0 != len || source_stat(path) != Some(before) { return Err(SendStop::Changed); }
    Ok(SourceSnapshot { len, modified: before.1, sha256: hash.finalize_hex() })
}

/// Sends `snap.len` bytes from `src` to `out`. The last chunk is held back until every byte read
/// matches the fingerprint and `still_same()` says the file wasn't touched, so the iPhone never
/// receives a whole file that differs from the one fingerprinted. `progress` sees each chunk sent
/// and stops the send when it returns false.
fn stream_checked<R: Read, W: Write>(
    src: &mut R,
    out: &mut W,
    snap: &SourceSnapshot,
    still_same: &dyn Fn() -> bool,
    progress: &mut dyn FnMut(u64) -> bool,
) -> Result<u64, SendStop> {
    let mut hash = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    let mut sent = 0u64;
    let verify = |hash: Sha256| hash.finalize_hex() == snap.sha256 && still_same();
    if snap.len == 0 {
        return if verify(hash) { Ok(0) } else { Err(SendStop::Changed) };
    }
    while sent < snap.len {
        let want = ((snap.len - sent) as usize).min(buf.len());
        let n = src.read(&mut buf[..want]).map_err(|_| SendStop::Changed)?;
        if n == 0 { return Err(SendStop::Shorter); }
        hash.update(&buf[..n]);
        if sent + n as u64 == snap.len {
            let finished = std::mem::replace(&mut hash, Sha256::new());
            if !verify(finished) { return Err(SendStop::Changed); }
        }
        out.write_all(&buf[..n]).map_err(|_| SendStop::Write)?;
        sent += n as u64;
        // Build 74 review: once the last byte is out, a Cancel is too late; the iPhone decides, and the
        // caller reads its answer instead of reporting a cancel for a file that may have been kept.
        if !progress(n as u64) && sent < snap.len { return Err(SendStop::Cancelled); }
    }
    Ok(sent)
}

/// The error text a send uses for a plain cancel by the user.
const SEND_CANCELLED: &str = "Cancelled";

/// How a send to the iPhone ended, as the job reports it.
#[derive(Debug, PartialEq)]
enum SendEnd {
    Done(usize),
    /// Cancelled before any file reached the iPhone.
    Cancelled,
    /// Cancelled after this many files reached the iPhone: not a clean cancel.
    CancelledAfter(usize),
    /// Any other end, including a cancel that came too late to stop a file whose arrival is unknown.
    Failed(String),
}

/// Build 75 (B74-3): only a plain cancel with nothing delivered is reported as cancelled. A lost or
/// refused answer stays an error even when the user pressed Cancel meanwhile.
fn send_end(res: Result<usize, String>, confirmed: usize) -> SendEnd {
    match res {
        Ok(n) => SendEnd::Done(n),
        Err(e) if e == SEND_CANCELLED && confirmed == 0 => SendEnd::Cancelled,
        Err(e) if e == SEND_CANCELLED => SendEnd::CancelledAfter(confirmed),
        Err(e) => SendEnd::Failed(e),
    }
}

// MARK: - Build 75 (NX075-04): uploads to the iPhone in pieces

/// Build 83 (section 6): engine defaults and shared in-flight byte budget moved out of removed `tuning.rs`.
const DEFAULT_PIECE: u64 = 4 << 20;
const DEFAULT_LANES: u32 = 4;
const BUDGET_BYTES: u64 = 192 << 20;

/// Counts the bytes every transfer holds in memory.
pub(crate) struct ByteBudget {
    cap: u64,
    state: Mutex<BudgetState>,
    room: std::sync::Condvar,
}

#[derive(Default)]
struct BudgetState {
    used: u64,
    high: u64,
    waits: u64,
}

/// Bytes held until dropped.
pub(crate) struct Charge<'a> {
    budget: &'a ByteBudget,
    bytes: u64,
    aside: bool,
}

impl Charge<'_> {
    /// Build 79 (NX079-06): lends these bytes to other copies while the one that holds them is paused.
    pub fn set_aside(&mut self, aside: bool) {
        if aside == self.aside {
            return;
        }
        self.aside = aside;
        let mut s = self.budget.state.lock().unwrap_or_else(|p| p.into_inner());
        if aside {
            s.used = s.used.saturating_sub(self.bytes);
        } else {
            s.used += self.bytes;
            s.high = s.high.max(s.used);
        }
        drop(s);
        self.budget.room.notify_all();
    }
}

impl Drop for Charge<'_> {
    fn drop(&mut self) {
        if !self.aside {
            let mut s = self.budget.state.lock().unwrap_or_else(|p| p.into_inner());
            s.used = s.used.saturating_sub(self.bytes);
        }
        self.budget.room.notify_all();
    }
}

impl ByteBudget {
    pub const fn new(cap: u64) -> ByteBudget {
        ByteBudget {
            cap,
            state: Mutex::new(BudgetState { used: 0, high: 0, waits: 0 }),
            room: std::sync::Condvar::new(),
        }
    }

    pub fn charge(&self, bytes: u64) -> Charge<'_> {
        let mut s = self.state.lock().unwrap_or_else(|p| p.into_inner());
        s.used += bytes;
        s.high = s.high.max(s.used);
        Charge { budget: self, bytes, aside: false }
    }

    pub fn acquire(&self, bytes: u64, stop: &dyn Fn() -> bool) -> Option<(Charge<'_>, bool)> {
        let mut s = self.state.lock().unwrap_or_else(|p| p.into_inner());
        let mut waited = false;
        while s.used > 0 && s.used + bytes > self.cap {
            if stop() {
                return None;
            }
            if !waited {
                waited = true;
                s.waits += 1;
            }
            s = self.room.wait_timeout(s, Duration::from_millis(100)).unwrap_or_else(|p| p.into_inner()).0;
        }
        if stop() {
            return None;
        }
        s.used += bytes;
        s.high = s.high.max(s.used);
        Some((Charge { budget: self, bytes, aside: false }, waited))
    }

    #[cfg(test)]
    pub fn stats(&self) -> (u64, u64, u64) {
        let s = self.state.lock().unwrap_or_else(|p| p.into_inner());
        (s.used, s.high, s.waits)
    }
}

static BUDGET: ByteBudget = ByteBudget::new(BUDGET_BYTES);

/// The size of one piece sent to the iPhone (Build 75's, and the default).
const V2_PIECE: usize = DEFAULT_PIECE as usize;
/// Pieces sent at once, each on its own connection (Build 75's, and the default).
const V2_LANES: usize = DEFAULT_LANES as usize;

/// How one file is sent in pieces.
#[derive(Clone, Copy)]
struct PiecePlan {
    piece: usize,
    lanes: usize,
    budgeted: bool,
    budget: &'static ByteBudget,
}

impl PiecePlan {
    const BUILD_75: PiecePlan = PiecePlan { piece: V2_PIECE, lanes: V2_LANES, budgeted: false, budget: &BUDGET };
}

/// One piece read from the source, with the memory it holds counted until it is dropped.
struct Piece {
    at: u64,
    data: Vec<u8>,
    held: Charge<'static>,
}

/// Counts `bytes` in the memory budget before they are read.
fn hold_piece(plan: &PiecePlan, bytes: u64, cancelled: &dyn Fn() -> bool, pressure: &AtomicU32) -> Result<Charge<'static>, PieceStop> {
    let budget = plan.budget;
    if !plan.budgeted {
        return Ok(budget.charge(bytes));
    }
    match budget.acquire(bytes, cancelled) {
        Some((held, waited)) => {
            if waited {
                pressure.fetch_add(1, Ordering::Relaxed);
            }
            Ok(held)
        }
        None => Err(PieceStop::Cancelled),
    }
}
/// Rounds of sending what the iPhone says is still missing.
const V2_ROUNDS: usize = 3;

/// A connection to the iPhone's server, by cable, over Wi-Fi or (in tests) to a stand-in.
trait Wire: Read + Write + Send {}
impl<T: Read + Write + Send> Wire for T {}
type Opener<'a> = &'a (dyn Fn() -> Result<Box<dyn Wire>, String> + Sync);

/// One request to the iPhone with optional extra header lines and a body; returns the status and body.
fn wire_call(open: Opener, pin: &str, method: &str, target: &str, extra: &str, body: &[u8]) -> Result<(u16, Vec<u8>), String> {
    let mut s = open()?;
    let head = format!(
        "{method} {target} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: {pin}\r\n{extra}Content-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    s.write_all(head.as_bytes()).map_err(|e| e.to_string())?;
    if !body.is_empty() {
        s.write_all(body).map_err(|e| e.to_string())?;
    }
    s.flush().map_err(|e| e.to_string())?;
    read_iphone_answer(BufReader::new(s))
}

/// What the iPhone says it is and takes (`/_nx_usb/caps`); empty for an older iPhone without it,
/// None when it could not be reached.
fn phone_caps(open: Opener, pin: &str) -> Option<PhoneCaps> {
    match wire_call(open, pin, "GET", "/_nx_usb/caps", "", b"") {
        Ok((200, body)) => Some(PhoneCaps::parse(&String::from_utf8_lossy(&body)).1),
        Ok(_) => Some(PhoneCaps::default()),
        Err(_) => None,
    }
}

/// What the iPhone says about an upload: its state, size, the bytes it has and, once kept, the digest.
fn parse_piece_status(body: &[u8]) -> Option<(String, u64, crate::fs_ops::ByteRanges, Option<String>)> {
    let v: serde_json::Value = serde_json::from_slice(body).ok()?;
    let mut got = crate::fs_ops::ByteRanges::default();
    for r in v["received_ranges"].as_array()? {
        got.add(r.get(0)?.as_u64()?, r.get(1)?.as_u64()?);
    }
    Some((v["state"].as_str()?.to_string(), v["expected_size"].as_u64()?, got, v["commit_sha256"].as_str().map(str::to_string)))
}

/// Why sending pieces stopped.
#[derive(Debug, PartialEq)]
enum PieceStop {
    Cancelled,
    /// The source got shorter, longer or could not be read.
    Source,
}

/// Sends pieces on up to `V2_LANES` connections at once. `next` reads the next piece (None at the end).
/// A piece the iPhone didn't take only stops this pass; the iPhone's status says what to send again.
/// `took` sees each piece the iPhone confirmed and returns false to stop (a cancel).
/// Build 76 (NX076-01): `took(0)` says a piece is starting to leave, so the timing starts the copy
/// phase when the first byte goes out; its answer is ignored.
/// Build 79 (NX079-06): every piece passes `gate` right before it leaves, so none starts while the job is
/// paused, and its ticket is given back only after the piece was counted.
#[allow(clippy::too_many_arguments)]
fn send_pieces(
    open: Opener,
    pin: &str,
    id: &str,
    lanes: usize,
    next: &mut dyn FnMut() -> Result<Option<Piece>, PieceStop>,
    took: &(dyn Fn(u64) -> bool + Sync),
    gate: &dyn crate::jobs::Gate,
) -> Result<(), PieceStop> {
    let lanes = lanes.max(1);
    let stop = AtomicBool::new(false);
    let cancelled = AtomicBool::new(false);
    let (tx, rx) = std::sync::mpsc::sync_channel::<Piece>(lanes);
    let rx = Mutex::new(rx);
    thread::scope(|scope| {
        for _ in 0..lanes {
            scope.spawn(|| loop {
                let piece = rx.lock().unwrap_or_else(|p| p.into_inner()).recv();
                let Ok(Piece { at: offset, data, mut held }) = piece else { break };
                if stop.load(Ordering::Relaxed) {
                    continue;
                }
                let Some(_ticket) = gate.enter(&mut |aside| held.set_aside(aside)) else {
                    cancelled.store(true, Ordering::Relaxed);
                    stop.store(true, Ordering::Relaxed);
                    continue;
                };
                // Another connection may have stopped this pass while this one waited.
                if stop.load(Ordering::Relaxed) {
                    continue;
                }
                let target = format!("/_nx_usb/upload/{id}?offset={offset}");
                let _ = took(0);
                match wire_call(open, pin, "PUT", &target, "Content-Type: application/octet-stream\r\n", &data) {
                    Ok((200, _)) => {
                        if !took(data.len() as u64) {
                            cancelled.store(true, Ordering::Relaxed);
                            stop.store(true, Ordering::Relaxed);
                        }
                    }
                    _ => stop.store(true, Ordering::Relaxed),
                }
            });
        }
        let mut result = Ok(());
        while !stop.load(Ordering::Relaxed) {
            match next() {
                Ok(Some(piece)) => {
                    if tx.send(piece).is_err() {
                        break;
                    }
                }
                Ok(None) => break,
                Err(e) => {
                    stop.store(true, Ordering::Relaxed);
                    result = Err(e);
                }
            }
        }
        drop(tx);
        result
    })?;
    if cancelled.load(Ordering::Relaxed) { Err(PieceStop::Cancelled) } else { Ok(()) }
}

/// Reads a file once, front to back, in pieces, hashing every byte.
struct OnePass<'a> {
    file: &'a mut File,
    hash: Sha256,
    read: u64,
    size: u64,
    plan: PiecePlan,
    cancelled: &'a (dyn Fn() -> bool + Sync),
    pressure: &'a AtomicU32,
}

impl OnePass<'_> {
    /// The next piece, or None once exactly `size` bytes were read. A file that is shorter or longer
    /// than it was is a changed source. Build 76 (NX076-05): its memory is counted before it is read.
    fn next_piece(&mut self) -> Result<Option<Piece>, PieceStop> {
        let want = ((self.size - self.read) as usize).min(self.plan.piece.max(1));
        if want == 0 {
            let mut one = [0u8; 1];
            return match self.file.read(&mut one) { Ok(0) => Ok(None), _ => Err(PieceStop::Source) };
        }
        let held = hold_piece(&self.plan, want as u64, self.cancelled, self.pressure)?;
        let mut buf = vec![0u8; want];
        let mut got = 0;
        while got < want {
            match self.file.read(&mut buf[got..]) {
                Ok(0) => return Err(PieceStop::Source),
                Ok(n) => got += n,
                Err(e) if e.kind() == io::ErrorKind::Interrupted => {}
                Err(_) => return Err(PieceStop::Source),
            }
        }
        self.hash.update(&buf);
        let at = self.read;
        self.read += want as u64;
        Ok(Some(Piece { at, data: buf, held }))
    }
}

/// What is said when the iPhone no longer has an upload in pieces: its app was closed, or it dropped an
/// upload nobody wrote to for an hour.
const UPLOAD_STOPPED: &str = "The iPhone stopped this upload. Nothing was kept.";

/// How sending one file in pieces ended.
#[derive(Debug, PartialEq)]
enum PieceSend {
    /// Kept by the iPhone: the HTTP status of the commit (or 200 when confirmed from its status).
    Kept(u16),
    /// The iPhone refused it with this status and message; nothing was kept.
    Refused(u16, String),
    Cancelled,
    /// The file changed, shrank or grew while it was read; nothing was kept.
    SourceChanged,
    /// The connection broke and the iPhone's status could not be read.
    Lost,
    /// The commit's answer was lost and the iPhone's status didn't say whether it kept the file.
    Uncertain,
}

/// Build 75 (NX075-04): sends one file to the iPhone in pieces. The file is opened once and read once,
/// hashing as it goes (no read before the first byte); the iPhone keeps it only after every piece is
/// in, its own copy is read back and matches that hash, and the destination is still what was approved.
/// `params` is the query of the legacy upload (root, path, scope, overwrite, version).
/// Build 76 (NX076-01): `resent` sees each piece sent a second time, with its length.
/// Build 76 (NX076-05): `plan` sets the piece size and connections for this file; `pressure` counts the
/// pieces that waited for memory.
/// Build 79 (NX079-06): no request to the iPhone starts before `gate` lets it through. The commit keeps its
/// ticket until its outcome is known, so a job never says it is paused while a file is being kept.
#[allow(clippy::too_many_arguments)]
fn send_in_pieces(
    open: Opener,
    pin: &str,
    path: &Path,
    size: u64,
    params: &str,
    progress_query: &str,
    plan: PiecePlan,
    pressure: &AtomicU32,
    cancelled: &(dyn Fn() -> bool + Sync),
    took: &(dyn Fn(u64) -> bool + Sync),
    resent: &mut dyn FnMut(u64),
    gate: &dyn crate::jobs::Gate,
) -> PieceSend {
    let Ok(mut f) = File::open(path) else { return PieceSend::SourceChanged };
    let Some(first) = file_identity(&f) else { return PieceSend::SourceChanged };
    if first.len != size {
        return PieceSend::SourceChanged;
    }
    let Some(ticket) = gate.enter(&mut |_| {}) else { return PieceSend::Cancelled };
    let id = match wire_call(open, pin, "POST", &format!("/_nx_usb/upload/init?{params}&size={size}{progress_query}"), "", b"") {
        Ok((code, body)) if (200..300).contains(&code) => {
            match serde_json::from_slice::<serde_json::Value>(&body).ok().and_then(|v| v["id"].as_str().map(str::to_string)) {
                Some(id) if id.len() <= 128 && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_') => id,
                _ => return PieceSend::Refused(code, "The iPhone's answer could not be read.".into()),
            }
        }
        Ok((code, body)) => return PieceSend::Refused(code, String::from_utf8_lossy(&body).trim().to_string()),
        Err(_) => return PieceSend::Lost,
    };
    drop(ticket);
    let drop_upload = || { let _ = wire_call(open, pin, "DELETE", &format!("/_nx_usb/upload/{id}"), "", b""); };

    // One pass over the file: each piece is hashed as it is read and sent.
    let mut reader = OnePass { file: &mut f, hash: Sha256::new(), read: 0, size, plan, cancelled, pressure };
    let pass = send_pieces(open, pin, &id, plan.lanes, &mut || {
        if cancelled() { return Err(PieceStop::Cancelled); }
        reader.next_piece()
    }, took, gate);
    let fail = |stop: PieceStop| {
        drop_upload();
        match stop { PieceStop::Cancelled => PieceSend::Cancelled, PieceStop::Source => PieceSend::SourceChanged }
    };
    if let Err(stop) = pass {
        return fail(stop);
    }
    // A broken pass leaves the file partly read; finish reading it for the hash, sending nothing.
    loop {
        if cancelled() { return fail(PieceStop::Cancelled); }
        match reader.next_piece() {
            Ok(Some(_)) => {}
            Ok(None) => break,
            Err(stop) => return fail(stop),
        }
    }
    let OnePass { hash, .. } = reader;
    let sha = hash.finalize_hex();
    if !same_file(&f, path, &first) {
        return fail(PieceStop::Source);
    }

    // Send again only what the iPhone says is missing, read from the same open file.
    let mut complete = false;
    for _ in 0..=V2_ROUNDS {
        if cancelled() { return fail(PieceStop::Cancelled); }
        let Some(ticket) = gate.enter(&mut |_| {}) else { return fail(PieceStop::Cancelled) };
        let status = match wire_call(open, pin, "GET", &format!("/_nx_usb/upload/{id}/status"), "", b"") {
            Ok((200, body)) => parse_piece_status(&body),
            Ok((404, _)) => return PieceSend::Refused(404, UPLOAD_STOPPED.into()),
            Ok((code, body)) => return PieceSend::Refused(code, String::from_utf8_lossy(&body).trim().to_string()),
            Err(_) => return PieceSend::Lost,
        };
        drop(ticket);
        let Some((state, expected, got, _)) = status else { return PieceSend::Lost };
        if state != "open" || expected != size {
            return PieceSend::Refused(409, UPLOAD_STOPPED.into());
        }
        let missing = got.missing(size);
        if missing.is_empty() {
            complete = true;
            break;
        }
        let step = plan.piece.max(1);
        let mut pieces = missing.into_iter().flat_map(|(a, b)| {
            (a..b).step_by(step).map(move |s| (s, (s + step as u64).min(b)))
        });
        let mut again = || -> Result<Option<Piece>, PieceStop> {
            if cancelled() { return Err(PieceStop::Cancelled); }
            let Some((a, b)) = pieces.next() else { return Ok(None) };
            let held = hold_piece(&plan, b - a, cancelled, pressure)?;
            let mut buf = vec![0u8; (b - a) as usize];
            use std::io::Seek;
            f.seek(io::SeekFrom::Start(a)).map_err(|_| PieceStop::Source)?;
            f.read_exact(&mut buf).map_err(|_| PieceStop::Source)?;
            resent(b - a);
            Ok(Some(Piece { at: a, data: buf, held }))
        };
        if let Err(stop) = send_pieces(open, pin, &id, plan.lanes, &mut again, took, gate) {
            return fail(stop);
        }
        if !same_file(&f, path, &first) {
            return fail(PieceStop::Source);
        }
    }
    if !complete {
        drop_upload();
        return PieceSend::Lost;
    }
    if cancelled() {
        return fail(PieceStop::Cancelled);
    }
    let Some(_ticket) = gate.enter(&mut |_| {}) else { return fail(PieceStop::Cancelled) };
    if !same_file(&f, path, &first) {
        return fail(PieceStop::Source);
    }

    // Commit. A lost answer is settled from the iPhone's status, never by sending the file again.
    let commit = || wire_call(open, pin, "POST", &format!("/_nx_usb/upload/{id}/commit"), &format!("X-NX-SHA256: {sha}\r\n"), b"");
    match commit() {
        Ok((code, _)) if (200..300).contains(&code) => PieceSend::Kept(code),
        Ok((code, body)) => PieceSend::Refused(code, String::from_utf8_lossy(&body).trim().to_string()),
        Err(_) => {
            let status = || match wire_call(open, pin, "GET", &format!("/_nx_usb/upload/{id}/status"), "", b"") {
                Ok((200, body)) => parse_piece_status(&body),
                _ => None,
            };
            let again = || {
                if !same_file(&f, path, &first) {
                    return Err(PieceStop::Source);
                }
                Ok(commit().ok().map(|(c, b)| (c, String::from_utf8_lossy(&b).trim().to_string())))
            };
            match settle_lost_commit(&status, &again, &sha, size, cancelled, COMMIT_POLL, COMMIT_WAIT) {
                Settled::Kept(code) => PieceSend::Kept(code),
                Settled::Refused(code, text) => PieceSend::Refused(code, text),
                Settled::Stop(stop) => fail(stop),
                Settled::Uncertain => PieceSend::Uncertain,
            }
        }
    }
}

/// Build 79 (NX079-06): sends one file, and sends it again from its first byte when the iPhone dropped what it
/// had of it while the job was paused (its app was closed, or an hour went by). Nothing was kept there then, so
/// this never makes a second copy. `counted` holds the bytes the job counted for the file.
fn send_through_pauses(job: &crate::jobs::Job, counted: &AtomicU64, send: &mut dyn FnMut() -> PieceSend) -> PieceSend {
    let mut pauses = job.pauses().0;
    loop {
        let outcome = send();
        let dropped = matches!(&outcome, PieceSend::Refused(_, why) if why == UPLOAD_STOPPED);
        let now = job.pauses().0;
        if !dropped || now == pauses {
            return outcome;
        }
        pauses = now;
        crate::nxlog::event("phone_item_again", &job.id, serde_json::json!({"reason": "dropped_while_paused"}));
        job.take_back(counted.swap(0, Ordering::Relaxed));
    }
}

/// Build 75 review (FIX-06): how often a lost commit answer is looked up, and how long the iPhone
/// may stay "committing" (hashing and saving a large file) before the answer counts as unknown.
#[cfg(not(test))]
const COMMIT_POLL: Duration = Duration::from_millis(1500);
#[cfg(test)]
const COMMIT_POLL: Duration = Duration::from_millis(30);
#[cfg(not(test))]
const COMMIT_WAIT: Duration = Duration::from_secs(120);
#[cfg(test)]
const COMMIT_WAIT: Duration = Duration::from_secs(3);
/// Looks in a row that may fail to reach the iPhone before the answer counts as unknown.
const COMMIT_UNREACHABLE_LOOKS: u32 = 4;
/// Times the commit may be sent again when the iPhone says it never got it.
const COMMIT_RESENDS: u32 = 2;

#[derive(Debug, PartialEq)]
enum Settled {
    Kept(u16),
    Refused(u16, String),
    Stop(PieceStop),
    Uncertain,
}

/// Settles a commit whose answer was lost, from the iPhone's upload status:
/// "committing" is waited on (up to `wait`, Cancel looked at between looks); "committed" with our hash
/// is kept; "aborted" is refused; "open" with every byte there means the commit never arrived, so it
/// is sent again (the caller checks the file first); the file's bytes are never sent again.
fn settle_lost_commit(
    status: &dyn Fn() -> Option<(String, u64, crate::fs_ops::ByteRanges, Option<String>)>,
    again: &dyn Fn() -> Result<Option<(u16, String)>, PieceStop>,
    sha: &str,
    size: u64,
    cancelled: &(dyn Fn() -> bool + Sync),
    poll: Duration,
    wait: Duration,
) -> Settled {
    let start = Instant::now();
    let mut unreachable = 0u32;
    let mut resends = 0u32;
    let mut first = true;
    loop {
        if !first {
            thread::sleep(poll);
        }
        first = false;
        if cancelled() {
            return Settled::Stop(PieceStop::Cancelled);
        }
        let Some((state, expected, got, digest)) = status() else {
            unreachable += 1;
            if unreachable >= COMMIT_UNREACHABLE_LOOKS {
                return Settled::Uncertain;
            }
            continue;
        };
        unreachable = 0;
        match state.as_str() {
            "committed" if digest.as_deref().is_some_and(|d| d.eq_ignore_ascii_case(sha)) => return Settled::Kept(200),
            "committed" => return Settled::Uncertain,
            "aborted" => return Settled::Refused(409, "The iPhone didn't keep the file.".into()),
            "committing" => {
                if start.elapsed() >= wait {
                    return Settled::Uncertain;
                }
            }
            "open" if expected == size && got.missing(size).is_empty() && resends < COMMIT_RESENDS => {
                resends += 1;
                match again() {
                    Ok(Some((code, _))) if (200..300).contains(&code) => return Settled::Kept(code),
                    Ok(Some((code, text))) => return Settled::Refused(code, text),
                    Ok(None) => {} // that answer was lost too: look again
                    Err(stop) => return Settled::Stop(stop),
                }
            }
            _ => return Settled::Uncertain,
        }
    }
}

// MARK: - Build 75 (NX075-05): one iPhone, by cable first, over Wi-Fi when the cable goes

/// How long a cable that stopped answering gets to come back before a transfer moves to Wi-Fi.
const USB_GRACE: Duration = Duration::from_secs(2);
/// How long a transfer waits when neither the cable nor Wi-Fi reaches the iPhone.
const BOTH_DOWN_WAIT: Duration = Duration::from_secs(60);

/// What the router needs from the world: the iPhone on the cable, the iPhones on Wi-Fi, and a
/// connection to one of them. Tests give their own.
trait RouteEnv: Sync {
    /// The iPhone the watcher sees on the cable now, with the id it gave.
    fn usb(&self) -> Option<(u32, Option<String>)>;
    /// This iPhone has connections waiting over Wi-Fi.
    fn wifi_present(&self, phone_id: &str) -> bool;
    /// A connection to the iPhone; over Wi-Fi, to the iPhone with this id only (when given).
    fn connect(&self, link: IphoneLink, phone_id: Option<&str>) -> Result<UsbStream, String>;
}

struct LiveRoutes<'a> {
    cfg: &'a UsbBridgeConfig,
    status: &'a RwLock<UsbStatusSnapshot>,
}

impl RouteEnv for LiveRoutes<'_> {
    fn usb(&self) -> Option<(u32, Option<String>)> {
        let st = self.status.read().unwrap_or_else(|p| p.into_inner());
        if st.state != "connected" || st.link != "usb" {
            return None;
        }
        st.device_id.map(|d| (d, st.phone.phone_id.clone()))
    }

    fn wifi_present(&self, phone_id: &str) -> bool {
        self.cfg.phone_tunnels.is_present(phone_id)
    }

    fn connect(&self, link: IphoneLink, phone_id: Option<&str>) -> Result<UsbStream, String> {
        match (link, phone_id) {
            (IphoneLink::Wifi, Some(id)) => self
                .cfg
                .phone_tunnels
                .open_from(id)
                .map(UsbStream::Tcp)
                .ok_or_else(|| "Could not reach NewExplorer on the iPhone over Wi-Fi.".to_string()),
            _ => connect_iphone(self.cfg, link),
        }
    }
}

/// Build 79 (NX079-02): the same for a look on the side, which may outlast the job it was made for.
struct OwnRoutes {
    cfg: Arc<UsbBridgeConfig>,
    status: Arc<RwLock<UsbStatusSnapshot>>,
}

impl OwnRoutes {
    fn live(&self) -> LiveRoutes<'_> {
        LiveRoutes { cfg: &self.cfg, status: &self.status }
    }
}

impl RouteEnv for OwnRoutes {
    fn usb(&self) -> Option<(u32, Option<String>)> {
        self.live().usb()
    }

    fn wifi_present(&self, phone_id: &str) -> bool {
        self.live().wifi_present(phone_id)
    }

    fn connect(&self, link: IphoneLink, phone_id: Option<&str>) -> Result<UsbStream, String> {
        self.live().connect(link, phone_id)
    }
}

/// Build 75 review (FIX-05): how long a caps probe waits on a route that connected but says nothing.
const PROBE_TIMEOUT: Duration = Duration::from_secs(5);
/// Build 75 CI fix: on Windows, shutting a socket down from another thread does not end a read already
/// waiting on it, so the probe reads in short slices and looks for a Cancel between them.
const PROBE_SLICE: Duration = Duration::from_millis(100);

/// The probe connection: reads in `PROBE_SLICE` steps until data, `stop`, or the probe limit.
struct ProbeWire {
    s: UsbStream,
    stop: Arc<AtomicBool>,
    deadline: Instant,
}

impl Read for ProbeWire {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        loop {
            if self.stop.load(Ordering::SeqCst) {
                return Err(io::Error::other("probe cancelled"));
            }
            if Instant::now() >= self.deadline {
                return Err(io::Error::new(io::ErrorKind::TimedOut, "probe timed out"));
            }
            match self.s.read(buf) {
                Err(e) if matches!(e.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut) => continue,
                other => return other,
            }
        }
    }
}

impl Write for ProbeWire {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.s.write(buf)
    }
    fn flush(&mut self) -> io::Result<()> {
        self.s.flush()
    }
}

/// Asks the iPhone on `link` what it is. The probe connection gives up after `PROBE_TIMEOUT` when the
/// route connected but says nothing, and is closed at once when the job is cancelled, so neither a
/// bind nor a reroute can hang on a silent iPhone.
fn probe_route(
    env: &dyn RouteEnv,
    link: IphoneLink,
    phone_id: Option<&str>,
    pin: &str,
    cancelled: &(dyn Fn() -> bool + Sync),
) -> Option<PhoneCaps> {
    let open_conn: Mutex<Option<UsbStream>> = Mutex::new(None);
    let done = AtomicBool::new(false);
    let stop = Arc::new(AtomicBool::new(false));
    thread::scope(|scope| {
        let asking = scope.spawn(|| {
            let open = || -> Result<Box<dyn Wire>, String> {
                let s = env.connect(link, phone_id)?;
                let _ = s.set_read_timeout(Some(PROBE_SLICE));
                let _ = s.set_write_timeout(Some(PROBE_TIMEOUT));
                if let Ok(c) = s.try_clone() {
                    *open_conn.lock().unwrap_or_else(|p| p.into_inner()) = Some(c);
                }
                Ok(Box::new(ProbeWire { s, stop: stop.clone(), deadline: Instant::now() + PROBE_TIMEOUT }))
            };
            let caps = phone_caps(&open, pin);
            done.store(true, Ordering::SeqCst);
            caps
        });
        let mut stopped = false;
        while !done.load(Ordering::SeqCst) {
            if stopped || cancelled() {
                stopped = true;
                stop.store(true, Ordering::SeqCst);
                // Closing the connection ends the read at once; a connection opened just after is
                // closed on the next look.
                if let Some(c) = open_conn.lock().unwrap_or_else(|p| p.into_inner()).as_ref() {
                    c.shutdown_both();
                }
            }
            thread::sleep(Duration::from_millis(50));
        }
        let caps = asking.join().ok().flatten();
        if stopped { None } else { caps }
    })
}

/// What answered on a route the router wants to move to.
#[derive(Debug, PartialEq)]
enum RouteCheck {
    /// The same iPhone, with the same running server (its uploads are still there).
    Same,
    /// Another iPhone, or the same one whose server restarted.
    Other,
    Unreachable,
}

/// Build 75 (NX075-05): keeps one job on one iPhone. It starts on the link the job was given; when
/// that link stops answering it waits `USB_GRACE` for the cable, then moves to Wi-Fi, and goes back to
/// the cable as soon as it returns. It moves only to the iPhone with the same id and the same server
/// start (`server_epoch`), and only when that iPhone says it takes moved transfers (`resumable-switch`).
/// An older iPhone stays on its first link, as in Build 74.
struct IphoneLinkRouter<'a> {
    env: &'a dyn RouteEnv,
    pin: String,
    phone: PhoneCaps,
    switchable: bool,
    /// The link in use and how many times it changed.
    now: Mutex<(IphoneLink, u64)>,
    /// Build 75 (NX075-09): how many times the job moved between the cable and Wi-Fi.
    switches: std::sync::atomic::AtomicU32,
    /// Build 76 (NX076-01): every route the job used, in order, and how often it waited for one.
    route: Mutex<Vec<&'static str>>,
    waits: std::sync::atomic::AtomicU32,
    /// Build 76 (NX076-01): the iPhone app's build number, for the timing record.
    peer_build: Option<u64>,
    moving: Mutex<()>,
    cancelled: &'a (dyn Fn() -> bool + Sync),
    job: String,
    grace: Duration,
    wait: Duration,
}

impl<'a> IphoneLinkRouter<'a> {
    /// Binds a job to the iPhone on `link`, asking it what it is (`/_nx_usb/caps`).
    fn bind(env: &'a dyn RouteEnv, pin: &str, link: IphoneLink, cancelled: &'a (dyn Fn() -> bool + Sync), job: &str) -> Self {
        let phone = probe_route(env, link, None, pin, cancelled).unwrap_or_default();
        Self::known(env, pin, link, phone, cancelled, job)
    }

    /// Binds to the iPhone on `link` that said `phone` about itself.
    fn known(env: &'a dyn RouteEnv, pin: &str, link: IphoneLink, phone: PhoneCaps, cancelled: &'a (dyn Fn() -> bool + Sync), job: &str) -> Self {
        let switchable = phone.phone_id.is_some() && phone.server_epoch.is_some() && phone.has("resumable-switch");
        Self {
            env,
            pin: pin.to_string(),
            phone,
            switchable,
            now: Mutex::new((link, 0)),
            switches: std::sync::atomic::AtomicU32::new(0),
            route: Mutex::new(vec![transport_token(link)]),
            waits: std::sync::atomic::AtomicU32::new(0),
            peer_build: None,
            moving: Mutex::new(()),
            cancelled,
            job: job.to_string(),
            grace: USB_GRACE,
            wait: BOTH_DOWN_WAIT,
        }
    }

    fn link(&self) -> IphoneLink {
        self.now.lock().unwrap_or_else(|p| p.into_inner()).0
    }

    fn switches(&self) -> u32 {
        self.switches.load(Ordering::Relaxed)
    }

    /// Build 76 (NX076-01): the route history for the timing record.
    fn stats(&self) -> RouteStats {
        let route = self.route.lock().unwrap_or_else(|p| p.into_inner());
        RouteStats {
            transport: transport_token(self.link()),
            seq: route_seq(&route),
            changes: self.switches(),
            waits: self.waits.load(Ordering::Relaxed),
        }
    }

    fn phone_id(&self) -> Option<&str> {
        if self.switchable { self.phone.phone_id.as_deref() } else { None }
    }

    /// A connection to the bound iPhone. On Wi-Fi it first goes back to the cable when the same iPhone
    /// is there again; a link that doesn't answer is replaced as described above.
    fn open(&self) -> Result<UsbStream, String> {
        let (link, seen) = *self.now.lock().unwrap_or_else(|p| p.into_inner());
        if self.switchable && link == IphoneLink::Wifi {
            if let Some(dev) = self.usb_back() {
                let _moving = self.moving.lock().unwrap_or_else(|p| p.into_inner());
                if self.check(IphoneLink::Usb(dev)) == RouteCheck::Same {
                    self.moved(seen, IphoneLink::Usb(dev));
                }
            }
        }
        let (link, seen) = *self.now.lock().unwrap_or_else(|p| p.into_inner());
        match self.env.connect(link, self.phone_id()) {
            Ok(s) => return Ok(s),
            Err(e) if !self.switchable => return Err(e),
            Err(_) => {}
        }
        self.reroute(seen)?;
        let link = self.link();
        self.env.connect(link, self.phone_id())
    }

    /// One small request to the bound iPhone. Build 75 review (MED-07): a request that can safely be
    /// asked twice (a look, a folder made, a stop) and broke after its connection opened is asked
    /// once more on the route the router finds, so a cable pulled mid-request doesn't fail the job.
    fn call(&self, method: &str, target: &str) -> Result<(u16, Vec<u8>), String> {
        let s = self.open()?;
        let seen = self.now.lock().unwrap_or_else(|p| p.into_inner()).1;
        match self.ask(s, method, target) {
            Ok(answer) => Ok(answer),
            Err(e) if !self.switchable || !Self::idempotent(method, target) || (self.cancelled)() => Err(e),
            Err(_) => {
                self.reroute(seen)?;
                let s = self.open()?;
                self.ask(s, method, target)
            }
        }
    }

    fn ask(&self, mut s: UsbStream, method: &str, target: &str) -> Result<(u16, Vec<u8>), String> {
        let _ = s.set_read_timeout(Some(Duration::from_secs(60)));
        let _ = s.set_write_timeout(Some(Duration::from_secs(60)));
        let pin = &self.pin;
        let req = format!("{method} {target} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: {pin}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        s.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
        read_iphone_answer(BufReader::new(s))
    }

    /// Requests that change nothing when asked twice.
    fn idempotent(method: &str, target: &str) -> bool {
        method == "GET"
            || (method == "POST"
                && (target.starts_with("/_nx_usb/files/mkdir?") || target.starts_with("/_nx_usb/upload-cancel?")))
    }

    /// The same iPhone is on the cable (by the id its ping gave).
    fn usb_back(&self) -> Option<u32> {
        let ours = self.phone.phone_id.as_deref()?;
        match self.env.usb()? {
            (dev, Some(id)) if id == ours => Some(dev),
            _ => None,
        }
    }

    fn check(&self, link: IphoneLink) -> RouteCheck {
        match probe_route(self.env, link, self.phone_id(), &self.pin, self.cancelled) {
            None => RouteCheck::Unreachable,
            Some(caps)
                if caps.phone_id == self.phone.phone_id
                    && caps.server_epoch == self.phone.server_epoch
                    && caps.has("resumable-switch") =>
            {
                RouteCheck::Same
            }
            Some(_) => RouteCheck::Other,
        }
    }

    /// Build 79 (NX079-02): the save itself found this iPhone on `to` and goes on there.
    fn move_to(&self, to: IphoneLink) {
        let seen = self.now.lock().unwrap_or_else(|p| p.into_inner()).1;
        self.moved(seen, to);
    }

    /// Build 79 (NX079-06): the same iPhone after its app was started again, or after the window was unlocked
    /// with another PIN. Only for a job the person told to go on.
    fn rebind(&mut self, phone: PhoneCaps, pin: &str) {
        self.switchable = phone.phone_id.is_some() && phone.server_epoch.is_some() && phone.has("resumable-switch");
        self.phone = phone;
        self.pin = pin.to_string();
    }

    fn moved(&self, seen: u64, to: IphoneLink) {
        let mut now = self.now.lock().unwrap_or_else(|p| p.into_inner());
        if now.1 != seen {
            return;
        }
        let from = now.0;
        *now = (to, seen + 1);
        if from != to {
            self.switches.fetch_add(1, Ordering::Relaxed);
            self.route.lock().unwrap_or_else(|p| p.into_inner()).push(transport_token(to));
            crate::nxlog::event(
                "route_switched",
                &self.job,
                serde_json::json!({"from": transport_token(from), "to": transport_token(to)}),
            );
        }
    }

    /// Finds a link to the same iPhone after `seen`'s link stopped answering.
    fn reroute(&self, seen: u64) -> Result<(), String> {
        let _moving = self.moving.lock().unwrap_or_else(|p| p.into_inner());
        if self.now.lock().unwrap_or_else(|p| p.into_inner()).1 != seen {
            return Ok(());
        }
        // Build 76 (NX076-01): a run that had to find its route again never informs tuning.
        self.waits.fetch_add(1, Ordering::Relaxed);
        let start = Instant::now();
        let mut told = false;
        loop {
            if (self.cancelled)() {
                return Err(SEND_CANCELLED.into());
            }
            let waited = start.elapsed();
            let mut tries: Vec<IphoneLink> = Vec::new();
            if let Some(dev) = self.usb_back() {
                tries.push(IphoneLink::Usb(dev));
            }
            if waited >= self.grace && self.phone.phone_id.as_deref().is_some_and(|id| self.env.wifi_present(id)) {
                tries.push(IphoneLink::Wifi);
            }
            for to in tries {
                match self.check(to) {
                    RouteCheck::Same => {
                        self.moved(seen, to);
                        return Ok(());
                    }
                    RouteCheck::Other => {
                        crate::nxlog::event("route_refused", &self.job, serde_json::json!({"to": transport_token(to)}));
                        return Err("A different iPhone answered, or NewExplorer restarted on the iPhone, so the transfer was not moved. Nothing was replaced; send it again.".into());
                    }
                    RouteCheck::Unreachable => {}
                }
            }
            if waited >= self.grace && !told {
                told = true;
                crate::nxlog::event("route_reconnecting", &self.job, serde_json::json!({"from": transport_token(self.link())}));
            }
            if waited >= self.grace + self.wait {
                return Err("NewExplorer on the iPhone could not be reached over the cable or Wi-Fi for 60 seconds.".into());
            }
            thread::sleep(Duration::from_millis(200));
        }
    }

    /// For `send_in_pieces` and other callers that take an opener.
    fn wire(&self) -> Result<Box<dyn Wire>, String> {
        let s = self.open()?;
        let _ = s.set_read_timeout(Some(Duration::from_secs(300)));
        let _ = s.set_write_timeout(Some(Duration::from_secs(120)));
        Ok(Box::new(s))
    }
}

fn start_send_to_iphone(
    body: &[u8],
    cfg: &Arc<UsbBridgeConfig>,
    status: &Arc<RwLock<UsbStatusSnapshot>>,
    pin: String,
    jobs: &crate::jobs::SharedJobs,
) -> crate::pc_files::Reply {
    let Some(link) = current_connected_device(status) else { return not_connected() };
    let v: serde_json::Value = serde_json::from_slice(body).unwrap_or_default();
    let root = v["root"].as_str().unwrap_or("").to_string();
    let folder = v["folder"].as_str().unwrap_or("/").to_string();
    let scope = v["scope"].as_str().unwrap_or("").to_string();
    if scope.len() != 32 || !scope.bytes().all(|c| c.is_ascii_hexdigit()) {
        return bad("Refresh the iPhone folder before sending files.");
    }
    let files: Vec<PathBuf> = v["files"].as_array().map(|a| a.iter().filter_map(|s| s.as_str().map(PathBuf::from)).collect()).unwrap_or_default();
    if root.is_empty() || files.is_empty() {
        return bad("Nothing was selected.");
    }
    let id = spawn_send_to_iphone(link, root, folder, scope, files, cfg, status, pin, jobs);
    started(&id)
}

/// Build 87: the question "Name already exists" for a file that goes to the phone, from what the phone says about the one that is there.
/// The phone says its level here too. An older app says neither level nor date, and refuses a Replace that it doesn't allow itself.
fn phone_clash(name: &str, dest: &str, size: u64, changed: f64, stat: &serde_json::Value) -> crate::jobs::Conflict {
    let dst_is_dir = stat["folder"].as_bool() != Some(false);
    let adds = stat["level"].as_str().is_some_and(|level| level != "all");
    crate::jobs::Conflict {
        name: name.into(),
        dest_dir: dest.into(),
        is_dir: false,
        dst_is_dir,
        src_size: size,
        dst_size: stat["size"].as_u64().unwrap_or(0),
        src_mtime: changed,
        dst_mtime: stat["mtime"].as_f64().unwrap_or(0.0),
        no_replace: if adds { "On this device, this PC may look, copy and add. What is there already stays as it is." }
            else { crate::jobs::Conflict::no_replace(false, dst_is_dir, !dst_is_dir) },
    }
}

/// Starts the copy job and returns its id. The same code runs a normal copy and a benchmark trial.
#[allow(clippy::too_many_arguments)]
fn spawn_send_to_iphone(
    link: IphoneLink,
    root: String,
    folder: String,
    scope: String,
    files: Vec<PathBuf>,
    cfg: &Arc<UsbBridgeConfig>,
    status: &Arc<RwLock<UsbStatusSnapshot>>,
    pin: String,
    jobs: &crate::jobs::SharedJobs,
) -> String {
    let what = if files.len() == 1 {
        format!("“{}”", files[0].file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default())
    } else {
        format!("{} items", files.len())
    };
    let title = format!("Sending {what} to your iPhone");
    let job = jobs.start("upload", &title);
    let id = job.id.clone();
    let cfg = cfg.clone();
    let status = status.clone();
    thread::spawn(move || {
        // Build 75 (NX075-05): the job stays with this iPhone; it starts on the link it was given and
        // moves between the cable and Wi-Fi only to the same iPhone (see IphoneLinkRouter).
        let env = LiveRoutes { cfg: &cfg, status: &status };
        // Build 76 (NX076-09): a revoked or disconnected pairing stops the job before anything else
        // is published; what the iPhone already confirmed stays and is reported.
        let job_cancelled = || job.cancelled() || cfg.phone_tunnels.key_withdrawn(&pin);
        let mut router = IphoneLinkRouter::bind(&env, &pin, link, &job_cancelled, &job.id);
        router.peer_build = status.read().ok().and_then(|st| st.iphone_version.as_deref().and_then(build_number));
        // Flatten into (pc file, iPhone folder) pairs, creating folders first.
        let mut plan: Vec<(PathBuf, String, u64)> = Vec::new();
        let mut folders: Vec<String> = Vec::new();
        fn walk(p: &Path, dest: &str, plan: &mut Vec<(PathBuf, String, u64)>, folders: &mut Vec<String>, level: usize, job: &crate::jobs::Job) -> Result<(), String> {
            job.checkpoint().map_err(|_| SEND_CANCELLED.to_string())?;
            let meta = fs::symlink_metadata(p).map_err(|e| e.to_string())?;
            #[cfg(windows)]
            {
                use std::os::windows::fs::MetadataExt;
                if meta.file_attributes() & 0x400 != 0 { return Err("Cannot safely follow a reparse point.".into()); }
            }
            if level > 128 || meta.file_type().is_symlink() { return Err("Cannot safely follow a link or deep folder.".into()); }
            let name = p.file_name().and_then(|n| n.to_str()).ok_or("Unsupported file name.")?;
            if meta.is_dir() {
                let sub = iphone_join(dest, name);
                folders.push(sub.clone());
                let mut kids = fs::read_dir(p).map_err(|e| e.to_string())?
                    .map(|v| v.map(|e| e.path())).collect::<io::Result<Vec<_>>>().map_err(|e| e.to_string())?;
                kids.sort();
                for k in kids { walk(&k, &sub, plan, folders, level + 1, job)?; }
            } else if meta.is_file() {
                plan.push((p.to_path_buf(), dest.to_string(), meta.len()));
            } else { return Err("Unsupported file type.".into()); }
            Ok(())
        }
        // Build 75 (B74-3): files the iPhone confirmed, so a cancel after some of them is never reported as
        // a clean cancel.
        let confirmed = std::cell::Cell::new(0usize);
        // Build 75 (NX075-09): start, first and last byte for the `transfer_timing` record.
        let clock = Mutex::new(PhaseClock::new());
        let used_sizes: Mutex<Vec<u64>> = Mutex::new(Vec::new());
        let pressure = AtomicU32::new(0);
        let res = (|| -> Result<usize, String> {
            for f in &files { walk(f, &folder, &mut plan, &mut folders, 0, &job)?; }
            job.set_totals(plan.len(), plan.iter().map(|p| p.2).sum());
            let depth = |p: &str| p.split('/').filter(|v| !v.is_empty()).count();
            let guard = |p: &str| format!("&scope={scope}&depth={}", depth(p).saturating_sub(depth(&folder)+1));
            for f in &folders {
                job.checkpoint().map_err(|_| SEND_CANCELLED.to_string())?;
                let target = format!("/_nx_usb/files/mkdir?root={}&path={}", encode_query_component(&root), encode_query_component(f));
                let (code, body) = router.call("POST", &(target + &guard(f)))?;
                if !(200..300).contains(&code) && code != 409 {
                    return Err(String::from_utf8_lossy(&body).trim().to_string());
                }
            }
            let count = plan.len();
            let mut sent_files = 0;
            // What this job has put there.
            let mut reserved = std::collections::HashSet::new();
            // Build 87: "Replace" for all counts for the files that were there when it was said, each with the iPhone's mark of its state.
            let mut seen: HashMap<String, String> = HashMap::new();
            let look = |rest: &[(PathBuf, String, u64)]| {
                let mut seen = HashMap::new();
                let folders: std::collections::BTreeSet<&String> = rest.iter().map(|(_, dest, _)| dest).collect();
                for dest in folders {
                    if job.cancelled() { break; }
                    let target = format!("/_nx_usb/files/list?root={}&path={}", encode_query_component(&root), encode_query_component(dest));
                    // Without an answer these are asked one by one.
                    let Ok((200, body)) = router.call("GET", &target) else { continue };
                    let list: serde_json::Value = serde_json::from_slice(&body).unwrap_or_default();
                    for row in list["entries"].as_array().into_iter().flatten() {
                        if let (Some(name), Some(version)) = (row["name"].as_str(), row["version"].as_str()) { seen.insert(iphone_join(dest, name), version.to_string()); }
                    }
                }
                seen
            };
            // Build 75 (NX075-04): an iPhone that takes uploads in pieces gets each file read once, with
            // no read before the first byte; an older one gets the Build 74 upload.
            let opener = || router.wire();
            let in_pieces = router.phone.has("upload-v2");
            // Build 79 (NX079-06): an older iPhone takes a file as one request, which can't stop and go on:
            // Pause waits for the end of that file.
            if !in_pieces { job.set_pause(crate::jobs::Pause::AfterItem); }
            crate::nxlog::event("phone_protocol",&job.id,serde_json::json!({"pieces":in_pieces,"switch":router.switchable,"transport":transport_token(router.link())}));
            for (i, (path, dest, size)) in plan.iter().enumerate() {
                job.checkpoint().map_err(|_| SEND_CANCELLED.to_string())?;
                let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
                job.set_item(&name, i + 1);
                let upload_job = &job.id;
                crate::nxlog::event("phone_prepare",&job.id,serde_json::json!({"item":i+1,"bytes":size,"transport":transport_token(router.link())}));
                let changed = crate::pc_files::epoch(fs::metadata(path).and_then(|m| m.modified()));
                let mut candidate = name.clone();
                let mut suffix = 1;
                // Build 87: the iPhone has refused this file, because another one has the name by now. Then it is asked again, and the file
                // is sent once more. `refused`: what was approved then, and the iPhone's words.
                let mut refused: Option<(String, String)> = None;
                'again: loop {
                let target = loop {
                    job.checkpoint().map_err(|_| SEND_CANCELLED.to_string())?;
                    let path = iphone_join(dest, &candidate);
                    let params = format!("root={}&path={}{}", encode_query_component(&root), encode_query_component(&path), guard(&path));
                    let (code, body) = router.call("GET", &format!("/_nx_usb/files/check?{params}"))?;
                    if code == 403 { return Err(String::from_utf8_lossy(&body).trim().to_string()); }
                    if code != 200 {
                            return Err("The destination changed. Refresh the iPhone folder and check both app versions.".into());
                    }
                    let stat: serde_json::Value = serde_json::from_slice(&body).map_err(|e| e.to_string())?;
                    let version = stat["version"].as_str().ok_or("Missing iPhone file version.")?;
                    // Nothing has changed there, so it isn't about the name.
                    if let Some((_, words)) = refused.take().filter(|(approved, _)| approved == version) {
                        return Err(if words.is_empty() { format!("The iPhone refused “{name}” (HTTP 412).") } else { words });
                    }
                    if version.is_empty() { break Some((format!("{params}&overwrite=0"), params, path, String::new())); }
                    let choice = if suffix > 1 || reserved.contains(&path.to_lowercase()) { crate::jobs::Choice::KeepBoth } else {
                        let known = seen.get(&path).is_some_and(|then| then == version);
                        let (choice, for_all) = job.ask(phone_clash(&name, dest, *size, changed, &stat), known).map_err(|_| SEND_CANCELLED.to_string())?;
                        if for_all && choice == crate::jobs::Choice::Replace {
                            seen = look(&plan[i..]);
                            // This one as the question has shown it.
                            seen.insert(path.clone(), version.to_string());
                        }
                        choice
                    };
                    match choice {
                        crate::jobs::Choice::Skip => { job.add_bytes(*size); break None; }
                        crate::jobs::Choice::Replace => {
                            if stat["folder"].as_bool() != Some(false) { return Err("A file cannot replace a folder.".into()); }
                            break Some((format!("{params}&overwrite=1&version={}",encode_query_component(version)), params.clone(), path, version.to_string()));
                        }
                        crate::jobs::Choice::KeepBoth => {
                            suffix += 1;
                            candidate = match name.rsplit_once('.') {
                                Some((stem,ext)) if !stem.is_empty() => format!("{stem} ({suffix}).{ext}"),
                                _ => format!("{name} ({suffix})"),
                            };
                        }
                    }
                };
                let Some((params, check_params, sent_to, approved)) = target else { break 'again };
                if in_pieces {
                    let cancelled = || job.cancelled() || cfg.phone_tunnels.key_withdrawn(&pin);
                    let item_bytes = AtomicU64::new(0);
                    let took = |n: u64| {
                        let mut c = clock.lock().unwrap_or_else(|p| p.into_inner());
                        if n == 0 { c.sending(); return true; }
                        crate::awake::bytes_moved();
                        job.add_bytes(n);
                        item_bytes.fetch_add(n, Ordering::Relaxed);
                        c.took(n);
                        // Build 79 (NX079-06): Pause waits at the gate before the next piece, not here.
                        !job.cancelled()
                    };
                    let mut resent = |n: u64| {
                        clock.lock().unwrap_or_else(|p| p.into_inner()).retried(n)
                    };
                    let progress_query = format!("&job={upload_job}&index={}&count={count}", i + 1);
                    let file_plan = PiecePlan::BUILD_75;
                    note_size(&mut used_sizes.lock().unwrap_or_else(|p| p.into_inner()), V2_PIECE as u64);
                    let outcome = send_through_pauses(&job, &item_bytes, &mut || {
                        send_in_pieces(&opener, &pin, path, *size, &params, &progress_query, file_plan, &pressure, &cancelled, &took, &mut resent, &*job)
                    });
                    let (word, code) = match &outcome {
                        PieceSend::Kept(c) => ("kept", *c),
                        PieceSend::Refused(c, _) => ("refused", *c),
                        PieceSend::Cancelled => ("cancelled", 0),
                        PieceSend::SourceChanged => ("source_changed", 0),
                        PieceSend::Lost => ("lost", 0),
                        PieceSend::Uncertain => ("uncertain", 0),
                    };
                    crate::nxlog::event("phone_reply",&job.id,serde_json::json!({"item":i+1,"status":code,"outcome":word}));
                    match outcome {
                        PieceSend::Kept(_) => clock.lock().unwrap_or_else(|p| p.into_inner()).kept(*size),
                        PieceSend::Refused(412, msg) => {
                            let counted = item_bytes.swap(0, Ordering::Relaxed);
                            job.take_back(counted);
                            clock.lock().unwrap_or_else(|p| p.into_inner()).retried(counted);
                            refused = Some((approved, msg));
                            continue 'again;
                        }
                        PieceSend::Refused(code, msg) => {
                                    return Err(if msg.is_empty() { format!("The iPhone refused “{name}” (HTTP {code}).") } else { msg });
                        }
                        PieceSend::Cancelled => return Err(SEND_CANCELLED.into()),
                        PieceSend::SourceChanged => {
                            return Err(format!("“{name}” changed on this PC while it was being sent, so the iPhone kept nothing. Send it again."));
                        }
                        PieceSend::Lost => {
                            return Err(format!("The connection to the iPhone was lost. “{name}” was not kept there and is still on this PC; send it again."));
                        }
                        PieceSend::Uncertain => {
                            return Err(format!("NewExplorer couldn't confirm whether “{name}” was saved on the iPhone. It is still on this PC. Check the iPhone folder before sending it again."));
                        }
                    }
                    reserved.insert(sent_to.to_lowercase());
                    sent_files += 1;
                    confirmed.set(sent_files);
                    break 'again;
                }
                // Build 74 (NX074-05): fingerprint the file first; the iPhone keeps it only with these bytes.
                let cancelled = || job.cancelled() || cfg.phone_tunnels.key_withdrawn(&pin);
                let snap = snapshot_source(path, *size, &cancelled).map_err(|stop| match stop {
                    SendStop::Cancelled => SEND_CANCELLED.to_string(),
                    SendStop::Shorter => format!("“{name}” got shorter while it was being sent."),
                    _ => format!("“{name}” changed on this PC before it was sent. Nothing was sent; send it again."),
                })?;
                let target = format!("/_nx_usb/files/upload?{params}&job={upload_job}&index={}&count={count}",i+1);
                let mut s = router.open()?;
                let _ = s.set_read_timeout(Some(Duration::from_secs(300)));
                let _ = s.set_write_timeout(Some(Duration::from_secs(120)));
                let req = format!("PUT {target} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-NX-Pin: {pin}\r\nContent-Type: application/octet-stream\r\nContent-Length: {size}\r\nX-NX-SHA256: {}\r\nConnection: close\r\n\r\n", snap.sha256);
                s.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
                let mut f = fs::File::open(path).map_err(|e| e.to_string())?;
                let still_same = || source_stat(path) == Some((snap.len, snap.modified));
                // Build 79 (NX079-06): never held open while paused; the iPhone would close it.
                let mut progress = |n: u64| { crate::awake::bytes_moved(); job.add_bytes(n); clock.lock().unwrap_or_else(|p| p.into_inner()).took(n); !job.cancelled() };
                clock.lock().unwrap_or_else(|p| p.into_inner()).sending();
                let streamed = stream_checked(&mut f, &mut s, &snap, &still_same, &mut progress);
                let sent = match streamed {
                    Ok(sent) => sent,
                    Err(stop) => {
                        // The last bytes were not sent, so the iPhone discards what it received.
                        drop(s);
                        if stop == SendStop::Cancelled || job.cancelled() {
                            let _ = router.call("POST", &format!("/_nx_usb/upload-cancel?job={upload_job}"));
                            return Err(SEND_CANCELLED.into());
                        }
                        crate::nxlog::event("phone_source_changed",&job.id,serde_json::json!({"item":i+1}));
                        return Err(match stop {
                            SendStop::Shorter => format!("“{name}” got shorter while it was being sent."),
                            SendStop::Write => "The iPhone stopped answering.".to_string(),
                            _ => format!("“{name}” changed on this PC while it was being sent, so the iPhone kept nothing. Send it again."),
                        });
                    }
                };
                let _ = s.flush();
                if job.cancelled() {
                    crate::nxlog::event("phone_cancel_too_late",&job.id,serde_json::json!({"item":i+1}));
                }
                crate::nxlog::event("phone_wait",&job.id,serde_json::json!({"item":i+1,"bytes":sent}));
                let (code, body) = match read_iphone_answer(BufReader::new(s)) {
                    Ok(answer) => answer,
                    Err(_) => {
                        // The answer was lost, empty or cut off. Check what the iPhone kept before saying
                        // anything, so a sent file isn't reported as failed (and then sent again).
                        let mut ask = || router.call("GET", &format!("/_nx_usb/files/check?{check_params}&digest=1&job={}", job.id));
                        let delivery = confirm_delivery(&mut ask, &snap.sha256, 4, Duration::from_millis(1500));
                        let outcome = match delivery { Delivery::Arrived => "arrived", Delivery::NotKept => "not_kept", Delivery::Unknown => "unknown" };
                        crate::nxlog::event("phone_reply_lost",&job.id,serde_json::json!({"item":i+1,"outcome":outcome}));
                        match delivery {
                            Delivery::Arrived => (201, Vec::new()),
                            Delivery::NotKept => return Err(format!("“{name}” didn't arrive on the iPhone. It is still on this PC; send it again.")),
                            Delivery::Unknown => return Err(format!("NewExplorer couldn't confirm whether “{name}” was saved on the iPhone. It is still on this PC. Check the iPhone folder before sending it again.")),
                        }
                    }
                };
                crate::nxlog::event("phone_reply",&job.id,serde_json::json!({"item":i+1,"status":code}));
                if !(200..300).contains(&code) {
                    let msg = String::from_utf8_lossy(&body).trim().to_string();
                    if code == 412 {
                        job.take_back(sent);
                        refused = Some((approved, msg));
                        continue 'again;
                    }
                    return Err(if msg.is_empty() { format!("The iPhone refused “{name}” (HTTP {code}).") } else { msg });
                }
                clock.lock().unwrap_or_else(|p| p.into_inner()).kept(*size);
                reserved.insert(sent_to.to_lowercase());
                sent_files += 1;
                confirmed.set(sent_files);
                break 'again;
                }
            }
            Ok(sent_files)
        })();
        let end = send_end(res, confirmed.get());
        let outcome = match &end { SendEnd::Done(_) => "done", SendEnd::Cancelled | SendEnd::CancelledAfter(_) => "cancelled", SendEnd::Failed(_) => "failed" };
        // Build 76 (NX076-01): both upload engines have the iPhone check the whole file's SHA-256 before
        // it keeps it, so a completed job is verified.
        let sizes = used_sizes.lock().unwrap_or_else(|p| p.into_inner()).clone();
        let (engine, chunk, workers) = if router.phone.has("upload-v2") {
            ("pc_upload_v2", sizes.last().copied().unwrap_or(V2_PIECE as u64), V2_LANES as u64)
        } else {
            ("pc_upload_v1", 1u64 << 20, 1)
        };
        let tuning = TuningFacts {
            profile: "default",
            adaptive: false,
            chunk_req: 0,
            workers_req: 0,
            sizes,
            changes: 0,
            pressure: pressure.load(Ordering::Relaxed),
            revalidated: false,
            trial: None,
            workload: (if plan.len() <= 1 { "one" } else { "batch" }).to_string(),
        };
        let route = router.stats();
        let mut c = clock.lock().unwrap_or_else(|p| p.into_inner());
        let (pauses, paused) = job.pauses();
        c.paused(pauses, paused);
        c.record(&job.id, &TimingFacts {
            kind: "to_iphone", outcome, engine, initiator: "pc", route: route.clone(), verified: true,
            peer_build: router.peer_build, chunk, workers, tuning,
        });
        drop(c);
        match end {
            // Build 87: what didn't go was skipped at the question, for the words at the end.
            SendEnd::Done(n) => job.finish_ok(format!("{{\"files\":{n},\"skipped\":{},\"root\":{},\"folder\":{}}}", plan.len().saturating_sub(n), json_escape(&root), json_escape(&folder))),
            SendEnd::Cancelled => job.finish_cancelled(),
            SendEnd::CancelledAfter(n) => {
                crate::nxlog::event("phone_cancel_partial",&job.id,serde_json::json!({"item":n}));
                job.finish_err(&format!("Stopped after {n} file{} reached the iPhone. Those are kept there; the rest were not sent.", if n == 1 { "" } else { "s" }));
            }
            SendEnd::Failed(e) => job.finish_err(&e),
        }
    });
    id
}

/// Adds `size` to the list of piece sizes used, unless it is the last one there.
fn note_size(sizes: &mut Vec<u64>, size: u64) {
    if sizes.last() != Some(&size) {
        sizes.push(size);
    }
}

/// Saves photos and files from the iPhone into one ZIP file on this PC.
fn start_zip_from_iphone(
    body: &[u8],
    cfg: &Arc<UsbBridgeConfig>,
    status: &Arc<RwLock<UsbStatusSnapshot>>,
    pin: String,
    ui: &Arc<UiSession>,
    binding: Option<String>,
) -> crate::pc_files::Reply {
    let jobs = &ui.jobs;
    let Some(link) = current_connected_device(status) else { return not_connected() };
    let text = String::from_utf8_lossy(body).into_owned();
    let items = match parse_pull_items(&text) {
        Ok(list) if !list.is_empty() => list,
        _ => return bad("No items selected."),
    };
    let v: serde_json::Value = serde_json::from_str(&text).unwrap_or_default();
    let dest = PathBuf::from(v["dest"].as_str().unwrap_or(""));
    let Some(dir) = dest.parent().filter(|d| d.is_dir()).map(Path::to_path_buf) else {
        return bad("Choose a folder on this PC for the ZIP.");
    };
    let fname = dest.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let Some(fname) = crate::pc_files::clean_name(&fname) else { return bad("That ZIP name can't be used on Windows.") };
    let dest = crate::pc_files::unique_in(&dir, &fname, false);
    let session = ReadSession::capture(ui, cfg, status, binding.as_deref());
    let job = jobs.start("zip", &format!("Saving {} from your iPhone as {}", if items.len() == 1 { "1 item".to_string() } else { format!("{} items", items.len()) }, fname));
    // Build 79 (NX079-06): each file goes straight from the iPhone's answer into the ZIP. Held back, the iPhone
    // closes that answer after three minutes and the whole ZIP is lost, so there is no Pause here.
    job.set_pause(crate::jobs::Pause::No);
    let id = job.id.clone();
    let cfg = cfg.clone();
    let ui = ui.clone();
    let status = status.clone();
    thread::spawn(move || {
        job.set_totals(items.len(), 0);
        let check_access = || {
            job.checkpoint().map_err(|_| io::Error::new(io::ErrorKind::Interrupted, "Cancelled"))?;
            if cfg.phone_tunnels.key_withdrawn(&pin) ||
                !session.current(&ui, &cfg, &status) {
                return Err(io::Error::new(io::ErrorKind::PermissionDenied, ACCESS_ENDED));
            }
            Ok(())
        };
        let Ok(random) = generate_hex_id() else { job.finish_err("Could not start the ZIP."); return };
        let stage = dir.join(format!(".NX-{random}.part"));
        let mut owned = false;
        let res = (|| -> io::Result<usize> {
            check_access()?;
            let file = io::BufWriter::with_capacity(1 << 20, fs::File::create_new(&stage)?);
            owned = true;
            let mut zip = crate::pc_files::ZipWriter::new(file);
            let mut used: HashMap<String, usize> = HashMap::new();
            let mut done = 0;
            for (i, item) in items.iter().enumerate() {
                check_access()?;
                let mut name = item.safe_filename();
                let n = used.entry(name.to_lowercase()).or_insert(0);
                *n += 1;
                if *n > 1 {
                    name = match name.rsplit_once('.') {
                        Some((s, e)) => format!("{s} ({n}).{e}"),
                        None => format!("{name} ({n})"),
                    };
                }
                job.set_item(&name, i + 1);
                let (upstream, len) = open_iphone_get(&cfg, link, &pin, &session.target(item.iphone_download_target()))
                    .map_err(|e| io::Error::other(download_error(&e).1))?;
                if let Some(l) = len {
                    job.add_total(l);
                }
                let expected = len.ok_or_else(|| io::Error::other("Cannot verify ZIP entry length."))?;
                zip32(expected)?;
                let src = upstream.take(expected);
                let mut received = 0;
                let deflate = crate::pc_files::worth_deflating(&name);
                // Build 76 review (B76-11): the ZIP stops when the iPhone is revoked or disconnected.
                let mut access = AccessWatch::new(&cfg.phone_tunnels, Some(&pin));
                zip.add_file(&name, Ok(SystemTime::now()), src, deflate, |k| {
                    job.checkpoint().map_err(|_| io::Error::new(io::ErrorKind::Interrupted, "Cancelled"))?;
                    if access.ended(k) {
                        return Err(io::Error::new(io::ErrorKind::PermissionDenied, ACCESS_ENDED));
                    }
                    received += k as u64;
                    crate::awake::bytes_moved();
                    job.add_bytes(k as u64);
                    Ok(())
                })?;
                require_length(received, expected)?;
                done += 1;
            }
            let file = zip.finish()?;
            file.into_inner().map_err(|e| e.into_error())?.sync_all()?;
            check_access()?;
            crate::pc_files::publish_new(&stage, &dest)?;
            Ok(done)
        })();
        match res {
            Ok(n) => job.finish_ok(format!("{{\"files\":{n},\"path\":{}}}", json_escape(&strip_verbatim_prefix(&dest)))),
            Err(e) => {
                if owned { let _ = fs::remove_file(&stage); }
                if job.cancelled() { job.finish_cancelled() } else { job.finish_err(&format!("Couldn't save the ZIP: {e}")) }
            }
        }
    });
    started(&id)
}

fn write_resp(
    writer: &mut TcpStream,
    code: u16,
    reason: &str,
    content_type: &str,
    body: &[u8],
    extra: &[(&str, &str)],
) -> io::Result<()> {
    let mut hdr = format!(
        "HTTP/1.1 {code} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (k, v) in extra {
        hdr.push_str(&format!("{k}: {v}\r\n"));
    }
    hdr.push_str("\r\n");
    writer.write_all(hdr.as_bytes())?;
    writer.write_all(body)?;
    writer.flush()
}

#[cfg(test)]
mod answer_watch_tests {
    use super::{pin_is_for, AccessWatch, AnswerWatch, ACCESS_CHECK_BYTES, require_length, zip32};

    #[test]
    fn b76_11_revoking_another_iphone_keeps_the_pin() {
        // The PIN belongs to the iPhone connected now, or the one the window was unlocked for over the cable.
        assert!(!pin_is_for(Some("A"), Some("B"), None));
        assert!(!pin_is_for(Some("A"), None, Some("B")));
        assert!(pin_is_for(Some("A"), Some("A"), None));
        assert!(pin_is_for(Some("A"), Some("B"), Some("A")));
        // Can't tell whose it is: it ends, to be safe.
        assert!(pin_is_for(None, Some("B"), None));
        assert!(pin_is_for(Some("A"), None, None));
    }

    #[test]
    fn b76_11_a_stream_stops_once_its_key_is_withdrawn() {
        let tunnels = crate::phone_tunnel::PhoneTunnels::new();
        tunnels.use_trust_in_memory("AB:CD");
        let key = "k".repeat(43);
        let pa = crate::phone_tunnel::PhoneInfo { id: "A".into(), name: "iPhone".into(), version: "2.0.76".into(), key: Some(key.clone()), ..Default::default() };
        let pid = "pair-a-000000000000000000000021";
        tunnels.offer_pairing(pid, &pa).unwrap();
        tunnels.change_trust("approve", pid).unwrap();
        let mut watch = AccessWatch::new(&tunnels, Some(&key));
        assert!(!watch.ended(ACCESS_CHECK_BYTES as usize));
        tunnels.change_trust("revoke", pid).unwrap();
        // Checked once per MiB: the next MiB stops it.
        assert!(!watch.ended(1));
        assert!(watch.ended(ACCESS_CHECK_BYTES as usize));
        // A typed PIN, or no PIN, is never stopped by it.
        let mut pin = AccessWatch::new(&tunnels, Some("2468"));
        assert!(!pin.ended(4 * ACCESS_CHECK_BYTES as usize));
        let mut none = AccessWatch::new(&tunnels, None);
        assert!(!none.ended(4 * ACCESS_CHECK_BYTES as usize));
    }

    #[test]
    fn zip_rejects_truncation_and_overflow() {
        assert!(require_length(1023,1024).is_err());
        assert!(require_length(0,0).is_ok());
        assert!(zip32(1u64 << 32).is_err());
        assert!(zip32(10).is_ok());
    }

    #[test]
    fn notices_an_answer_that_stops_early() {
        let mut w = AnswerWatch::default();
        w.feed(b"HTTP/1.1 200 OK\r\nContent-Le");
        w.feed(b"ngth: 10\r\n\r\nabc");
        w.feed(b"def");
        assert_eq!(w.short(), Some((6, 10)));
        w.feed(b"ghij");
        assert_eq!(w.short(), None);
        let mut none = AnswerWatch::default();
        none.feed(b"HTTP/1.1 200 OK\r\n\r\nabc");
        assert_eq!(none.short(), None);
    }
}

#[cfg(test)]
mod send_table;

#[cfg(test)]
mod tests {

    #[test]
    fn wake_probes_reject_partial_and_misidentified_answers() {
        for reply in [
            "HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\n{}",
            "HTTP/1.1 200 OK\r\n\r\n{",
            "HTTP/1.1 500 Error\r\n\r\n{\"version\":\"200\"}",
        ] {
            assert!(probe_identity(reply.as_bytes()).is_none());
        }
        let mut cache = WifiCaps::default();
        let t = Instant::now();
        let phone = |id: &str, epoch: &str| PhoneCaps {
            phone_id: Some(id.into()), server_epoch: Some(epoch.into()), ..PhoneCaps::default()
        };
        let old = cache.for_phone("A", t, || Some(phone("A", "old")));
        for n in 1..=50 {
            let retained = cache.for_phone("A", t + WIFI_CAPS_REFRESH * n, || Some(phone("B", "foreign")));
            assert_eq!(retained, old);
            assert!(!cache.reachable);
        }
        let fresh = cache.for_phone("A", t + WIFI_CAPS_REFRESH * 51, || Some(phone("A", "new")));
        assert!(cache.reachable);
        assert_eq!(fresh.server_epoch.as_deref(), Some("new"));
    }

    /// Build 75 review (FIX-04): an iPhone connected only over Wi-Fi gets its real caps (photo previews,
    /// moving onto the cable, server epoch), kept for a while, never borrowed from another iPhone.
    #[test]
    fn b75r_wifi_phone_gets_its_caps() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let fake = thread::spawn(move || {
            let mut asked = Vec::new();
            for _ in 0..2 {
                let (mut s, _) = listener.accept().unwrap();
                let mut head = [0u8; 512];
                let n = s.read(&mut head).unwrap();
                asked.push(String::from_utf8_lossy(&head[..n]).lines().next().unwrap_or("").to_string());
                let body = r#"{"ok":true,"version":"2.0.75","phone_id":"PHONE-A","server_epoch":"e1","features":["upload-v2","resumable-switch","photo-preview"]}"#;
                let _ = write!(s, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
            }
            asked
        });
        let open = || TcpStream::connect(addr).ok();
        let mut cache = WifiCaps::default();
        let t0 = Instant::now();
        let caps = cache.for_phone("PHONE-A", t0, || probe_caps_over(open));
        assert!(caps.has("photo-preview") && caps.has("resumable-switch"), "{caps:?}");
        assert_eq!((caps.phone_id.as_deref(), caps.server_epoch.as_deref()), (Some("PHONE-A"), Some("e1")));
        // The router can now move this Wi-Fi transfer onto the cable.
        let switchable = caps.phone_id.is_some() && caps.server_epoch.is_some() && caps.has("resumable-switch");
        assert!(switchable);
        // Within the refresh time: no new question.
        let again = cache.for_phone("PHONE-A", t0 + Duration::from_secs(5), || panic!("asked again too soon"));
        assert_eq!(again, caps);
        // Not reachable on the next refresh: the same iPhone keeps what it said.
        let later = cache.for_phone("PHONE-A", t0 + WIFI_CAPS_REFRESH, || None);
        assert_eq!(later, caps);
        assert!(!cache.reachable, "remembered caps are not proof of browse readiness");
        // Another iPhone never takes PHONE-A's answer.
        let other = cache.for_phone("PHONE-B", t0 + WIFI_CAPS_REFRESH, || probe_caps_over(open));
        assert_eq!(other, PhoneCaps { phone_id: Some("PHONE-B".into()), ..PhoneCaps::default() });
        assert_eq!(fake.join().unwrap(), vec!["GET /_nx_usb/caps HTTP/1.1"; 2]);
        // Nothing listening: no caps, no wait.
        assert_eq!(probe_caps_over(|| None), None);
    }
    use super::*;

    /// Build 75 (NX075-08): a broken read shows "reconnecting", then the speed is measured afresh once
    /// bytes flow again, so the time left isn't dragged down by the pause; every phase counts as running.
    /// Build 75 (NX075-09): the benchmark's split of one job into preparation, copy and final commit.
    #[test]
    fn b75_phase_clock_splits_preparation_copy_and_commit() {
        let t0 = Instant::now();
        let mut c = PhaseClock::starting(t0);
        assert_eq!(c.split(t0 + Duration::from_millis(900)), (900, 0, 0, 900), "no byte yet: all preparation");
        c.took_at(0, t0 + Duration::from_millis(100));
        c.took_at(10, t0 + Duration::from_millis(250));
        c.took_at(20, t0 + Duration::from_millis(1250));
        assert_eq!(c.bytes, 30);
        assert_eq!(c.split(t0 + Duration::from_millis(1600)), (250, 1000, 350, 1600));
        let (p, x, f, t) = c.split(t0 + Duration::from_millis(1600));
        assert_eq!(p + x + f, t);
    }

    /// Build 76 (NX076-01): a job of one piece has a real copy phase, from the moment the piece starts
    /// to leave until it is confirmed, instead of zero (first and last byte were both the confirmation).
    #[test]
    fn b76_one_piece_has_a_copy_phase_from_the_first_byte_sent() {
        let t0 = Instant::now();
        let mut c = PhaseClock::starting(t0);
        c.sending_at(t0 + Duration::from_millis(40));
        c.sending_at(t0 + Duration::from_millis(60)); // a second lane starting changes nothing
        c.took_at(4 << 20, t0 + Duration::from_millis(540));
        assert_eq!(c.split(t0 + Duration::from_millis(600)), (40, 500, 60, 600));
        // With no confirmed byte the whole job is still preparation.
        let mut d = PhaseClock::starting(t0);
        d.sending_at(t0 + Duration::from_millis(40));
        assert_eq!(d.split(t0 + Duration::from_millis(600)), (600, 0, 0, 600));
    }

    /// Build 76 (NX076-01): the record carries the context the parser groups by; `bytes` is the payload
    /// completed once, not every confirmed piece; retries and their bytes are counted apart; a short
    /// last piece counts its real length.
    #[test]
    fn b76_timing_record_has_context_and_unique_bytes() {
        let t0 = Instant::now();
        let mut c = PhaseClock::starting(t0);
        let size = (4u64 << 20) + 17; // one full piece and a 17-byte tail
        c.sending_at(t0);
        c.took_at(4 << 20, t0 + Duration::from_millis(100));
        c.retried(4 << 20); // the iPhone said the first piece was missing
        c.took_at(4 << 20, t0 + Duration::from_millis(200));
        c.took_at(17, t0 + Duration::from_millis(210));
        c.kept(size);
        let facts = TimingFacts {
            kind: "to_iphone", outcome: "done", engine: "pc_upload_v2", initiator: "pc",
            route: RouteStats { transport: "usb", seq: "usb_wifi_usb".into(), changes: 2, waits: 1 },
            verified: true, peer_build: Some(76), chunk: V2_PIECE as u64, workers: V2_LANES as u64,
            tuning: TuningFacts::default(),
        };
        let v = c.fields("0123456789ABCDEF0123456789abcdef", &facts, t0 + Duration::from_millis(250));
        assert_eq!(v["timing_v"], 2);
        assert_eq!(v["bytes"], size);
        assert_eq!(v["files"], 1);
        assert_eq!((v["retries"].as_u64(), v["retry_bytes"].as_u64()), (Some(1), Some(4 << 20)));
        assert_eq!((v["route_seq"].as_str(), v["route_changes"].as_u64(), v["switches"].as_u64(), v["waits"].as_u64()),
                   (Some("usb_wifi_usb"), Some(2), Some(2), Some(1)));
        assert_eq!(v["run"], "0123456789abcdef0123456789abcdef");
        assert_eq!((v["engine"].as_str(), v["initiator"].as_str(), v["peer_build"].as_u64()), (Some("pc_upload_v2"), Some("pc"), Some(76)));
        assert_eq!((v["prep_ms"].as_u64(), v["xfer_ms"].as_u64(), v["final_ms"].as_u64(), v["total_ms"].as_u64()),
                   (Some(0), Some(210), Some(40), Some(250)));
        assert_eq!(v["verified"], true);
        // A job that didn't finish is never marked verified, and an id that isn't random hex is left out.
        let failed = TimingFacts { outcome: "failed", ..facts.clone() };
        let v = c.fields("not-an-id", &failed, t0 + Duration::from_millis(250));
        assert_eq!(v["verified"], false);
        assert!(v.get("run").is_none());
    }

    /// B76-05/13: the PC's timing record names its workload and keeps an adaptive job's piece sizes after
    /// the export clean-up. Writes the exported line to $NX_WRITE_TIMING_SAMPLE for the parser check.
    #[test]
    fn b76_05_exported_timing_record_has_workload_and_sizes() {
        let t0 = Instant::now();
        let mut c = PhaseClock::starting(t0);
        c.sending_at(t0);
        c.took_at(8 << 20, t0 + Duration::from_millis(400));
        c.kept(8 << 20);
        let facts = TimingFacts {
            kind: "to_iphone", outcome: "done", engine: "pc_upload_v2", initiator: "pc",
            route: RouteStats { transport: "usb", seq: "usb".into(), changes: 0, waits: 0 },
            verified: true, peer_build: Some(76), chunk: 2 << 20, workers: 4,
            tuning: TuningFacts { profile: "optimized", adaptive: true, sizes: vec![2 << 20, 4 << 20], changes: 1,
                                  workload: "batch".into(), ..TuningFacts::default() },
        };
        let id = "0123456789abcdef0123456789abcdef";
        let line = crate::nxlog::export_line("transfer_timing", id, c.fields(id, &facts, t0 + Duration::from_millis(500)))
            .expect("the record passes the export clean-up");
        let v: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(v["data"]["workload"], "batch");
        assert_eq!(v["data"]["chunk_sizes"], serde_json::json!([2u64 << 20, 4u64 << 20]));
        assert_eq!(v["data"]["profile"], "optimized");
        // Anything that isn't a workload word becomes "?", which the parser leaves out.
        assert_eq!(workload_word("../x"), "?");
        assert_eq!(workload_word(""), "?");
        assert_eq!(workload_word("screen_batch"), "screen_batch");
        if let Some(path) = std::env::var_os("NX_WRITE_TIMING_SAMPLE") {
            std::fs::write(path, format!("{line}\n")).unwrap();
        }
    }

    /// Build 76 (NX076-01): route history words and build numbers.
    #[test]
    fn b76_route_history_and_build_number() {
        assert_eq!(route_seq(&["usb"]), "usb");
        assert_eq!(route_seq(&["usb", "wifi", "usb"]), "usb_wifi_usb");
        let long = ["usb", "wifi", "usb", "wifi", "usb", "wifi", "usb", "wifi"];
        let seq = route_seq(&long);
        assert_eq!(seq, "usb_wifi_usb_wifi_usb_more");
        assert!(seq.len() <= 32);
        assert_eq!(build_number("2.0.76"), Some(76));
        assert_eq!(build_number("1.0"), Some(0));
        assert_eq!(build_number("2.0.x"), None);
        assert_eq!(build_number(""), None);
    }

    #[test]
    fn b77_save_clock_rollback_and_restart_reports_are_ordered() {
        let clock = Mutex::new(0);
        assert_eq!([700, 600, 600, 900].map(|now| next_save_start(&clock, now)), [700,701,702,900]);
        let mut p = SaveProgress::new("job".into(), 701, "item".into(), 1);
        p.bytes = 95;
        p.total = Some(100);
        p.state = "copying";
        assert!(p.report_target().contains("&attempt=0&report=1"));
        p.set_phase("reconnecting");
        p.set_phase("copying");
        assert_eq!((p.bytes,p.rate_base,p.attempt), (95,95,0));
        p.restart();
        assert_eq!((p.bytes,p.rate_base,p.total), (0,0,None));
        assert!(p.report_target().contains("&attempt=1&report=2"));
        p.set_phase("copying");
        assert!(p.report_target().contains("&attempt=1&report=3"));
    }

    #[test]
    fn b75_save_phases_reset_the_speed_after_reconnecting() {
        let mut p = SaveProgress::new("a".into(), 0, "f".into(), 1);
        p.total = Some(100);
        assert!(p.active());
        assert_eq!(p.speed(), 0, "no speed while preparing");
        p.set_phase("copying");
        p.bytes = 61;
        p.item_start = Instant::now() - Duration::from_secs(10);
        assert_eq!(p.speed(), 6);
        p.set_phase("reconnecting");
        assert!(p.active());
        assert_eq!(p.speed(), 0, "no speed while reconnecting");
        assert!(p.report_target().contains("state=reconnecting"));
        p.set_phase("copying");
        assert_eq!(p.rate_base, 61, "the speed restarts from the bytes already there");
        assert_eq!(p.speed(), 0, "too soon to measure after the pause");
        p.bytes = 82;
        p.item_start = Instant::now() - Duration::from_secs(2);
        assert_eq!(p.speed(), 10, "measured only from the bytes after the pause");
        p.set_phase("verifying");
        assert!(p.active());
        assert!(p.json().contains("\"state\":\"verifying\""));
        // However the work ends, the job ends: here nobody finished it.
        let job = Arc::new(SaveJob::new(p));
        drop(SaveEnds(job.clone()));
        assert_eq!(job.lock().state, "failed");
    }

    /// Build 75 (NX075-07): the viewer's read stops once the window closes its connection, and not before:
    /// an open connection, or one that sent more bytes, is still waiting.
    #[test]
    fn b75_window_left_only_when_the_window_closed() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let client = TcpStream::connect(addr).unwrap();
        let (server, _) = listener.accept().unwrap();
        assert!(!window_left(&server), "an open connection is still waiting");
        (&client).write_all(b"x").unwrap();
        std::thread::sleep(Duration::from_millis(50));
        assert!(!window_left(&server), "bytes from the window don't count as leaving");
        let mut byte = [0u8; 1];
        (&server).read_exact(&mut byte).unwrap();
        drop(client);
        let deadline = Instant::now() + Duration::from_secs(2);
        while !window_left(&server) {
            assert!(Instant::now() < deadline, "a closed connection is seen within 2 s");
            std::thread::sleep(Duration::from_millis(10));
        }
        // The probe leaves the socket blocking, as the rest of the request expects.
        let mut buf = [0u8; 1];
        server.set_read_timeout(Some(Duration::from_millis(200))).unwrap();
        assert!(matches!((&server).read(&mut buf), Ok(0)));
    }

    /// Build 75 (NX075-03): the iPhone's ping. A Build 75 app sends its id, its server's epoch and its
    /// features as text (a Build 74 Companion's flat reader still finds the version); /caps sends a list.
    #[test]
    fn b75_phone_caps_read_from_ping_and_caps() {
        let ping = r#"{"ok":true,"version":"2.0.75","phone_id":"3F2A-11","server_epoch":"e1","features":"upload-v2,resumable-switch,photo-preview"}"#;
        let (version, caps) = PhoneCaps::parse(ping);
        assert_eq!(version.as_deref(), Some("2.0.75"));
        assert_eq!(caps.phone_id.as_deref(), Some("3F2A-11"));
        assert_eq!(caps.server_epoch.as_deref(), Some("e1"));
        assert!(caps.has("upload-v2") && caps.has("resumable-switch") && caps.has("photo-preview"));
        // The Build 74 reader still reads this ping.
        assert!(matches!(crate::protocol::parse_flat_json_object(ping).and_then(|o| o.get("version").cloned()),
                         Some(crate::protocol::JsonVal::Str(v)) if v == "2.0.75"));

        let (_, listed) = PhoneCaps::parse(r#"{"version":"2.0.75","phone_id":"A","features":["Upload-V2"]}"#);
        assert!(listed.has("upload-v2"));

        // An older iPhone: no id, no features, so no switching.
        let (old_version, old) = PhoneCaps::parse(r#"{"ok":true,"version":"2.0.74"}"#);
        assert_eq!(old_version.as_deref(), Some("2.0.74"));
        assert_eq!(old, PhoneCaps::default());
        // A strange id is not taken.
        let (_, odd) = PhoneCaps::parse(r#"{"phone_id":"a b/../c"}"#);
        assert!(odd.phone_id.is_none());
        assert_eq!(PhoneCaps::parse("not json"), (None, PhoneCaps::default()));
    }
    /// Takes one off, if any is left.
    pub(super) fn take_one(left: &AtomicU32) -> bool {
        let mut now = left.load(Ordering::SeqCst);
        while now > 0 {
            match left.compare_exchange(now, now - 1, Ordering::SeqCst, Ordering::SeqCst) {
                Ok(_) => return true,
                Err(other) => now = other,
            }
        }
        false
    }

    // Build 75 (NX075-04): a small stand-in for the iPhone's /_nx_usb/upload/* receiver.
    #[derive(Default)]
    struct FakePhone {
        caps: Option<String>,
        fail_first_put_at_or_above: Option<u64>,
        grow_on_first_put: Option<PathBuf>,
        drop_commit_answer: bool,
        commit_code: Option<u16>,
        /// FIX-06: after the commit, the status says "committing" for this many looks.
        committing_polls: u32,
        /// FIX-06: the first commit never reaches the iPhone (no answer, nothing done).
        lose_first_commit: bool,
        /// MED-07: the cable comes out while a request for this path is answered by cable.
        unplug_on: Option<&'static str>,
        /// NX075-05: the cable; requests that come by cable get no answer once it is out.
        cable: Option<Arc<AtomicBool>>,
        /// NX075-05: the cable comes out while the piece after this many is sent.
        unplug_after_puts: Option<u32>,
        /// NX076-05: every piece takes this long to be taken (a slow iPhone).
        put_delay: Duration,
        /// NX076-05: the first piece takes this much longer, so later pieces are answered before it.
        first_put_extra: Duration,
        /// NX079-06: how many more pieces are taken; the others stay on their way until there is more.
        takes: Option<Arc<AtomicU32>>,
        state: Mutex<FakeState>,
    }

    #[derive(Default)]
    struct FakeState {
        size: u64,
        data: Vec<u8>,
        got: crate::fs_ops::ByteRanges,
        stored: HashMap<u64, u32>,
        failed: std::collections::HashSet<u64>,
        puts: u32,
        commits: u32,
        deletes: u32,
        ended: Option<&'static str>,
        sha: Option<String>,
        committing_left: u32,
        committing_seen: u32,
        /// NX076-05: pieces being taken now, the most at once, and the offsets and lengths in the
        /// order the iPhone finished taking them.
        inflight: u32,
        peak: u32,
        taken: Vec<(u64, u64)>,
        /// NX079-06: the upload is gone until another one is opened (the app was closed, or it was idle).
        dropped: bool,
        /// Build 80 (R1-09): the test folders the PC asked to remove, as sent.
        bench_removed: Vec<String>,
    }

    impl FakePhone {
        fn answer(&self, method: &str, target: &str, head: &str, body: Vec<u8>, via_cable: bool) -> Option<(u16, String)> {
            let (path, query) = target.split_once('?').unwrap_or((target, ""));
            let q = |k: &str| query.split('&').find_map(|p| p.strip_prefix(&format!("{k}=")).map(str::to_string));
            if method == "PUT" && (!self.put_delay.is_zero() || !self.first_put_extra.is_zero() || self.takes.is_some()) {
                {
                    let mut st = self.state.lock().unwrap();
                    st.inflight += 1;
                    st.peak = st.peak.max(st.inflight);
                }
                let extra = if q("offset").as_deref() == Some("0") { self.first_put_extra } else { Duration::ZERO };
                thread::sleep(self.put_delay + extra);
                if let Some(takes) = &self.takes {
                    let end = Instant::now() + Duration::from_secs(20);
                    while !take_one(takes) && Instant::now() < end {
                        thread::sleep(Duration::from_millis(1));
                    }
                }
                self.state.lock().unwrap().inflight -= 1;
            }
            let mut st = self.state.lock().unwrap();
            if via_cable && self.unplug_on == Some(path) {
                if let Some(c) = &self.cable { c.store(false, Ordering::SeqCst); }
                return None;
            }
            if path == "/_nx_usb/files/check" {
                return Some((200, r#"{"version":""}"#.into()));
            }
            // Build 80 (R1-09): one test folder for a trial, and its removal.
            if let Some(rest) = path.strip_prefix("/_nx_usb/bench/") {
                return Some(match (method, rest.split_once('/').map(|(_, sub)| sub)) {
                    ("POST", Some("trial")) => (200, r#"{"folder":"/t1","scope":"0123456789abcdef0123456789abcdef"}"#.into()),
                    ("DELETE", Some("trial")) => {
                        st.bench_removed.push(q("folder").unwrap_or_default());
                        (200, "{}".into())
                    }
                    _ => (404, "{}".into()),
                });
            }
            if path == "/_nx_usb/caps" {
                return Some(match &self.caps { Some(c) => (200, c.clone()), None => (404, "{}".into()) });
            }
            if path == "/_nx_usb/upload/init" {
                st.size = q("size")?.parse().ok()?;
                st.data = vec![0u8; st.size as usize];
                if std::mem::take(&mut st.dropped) { st.got = Default::default(); }
                return Some((201, format!(r#"{{"id":"up1","expected_size":{}}}"#, st.size)));
            }
            if st.dropped { return Some((404, "{}".into())); }
            let rest = path.strip_prefix("/_nx_usb/upload/up1")?;
            match (method, rest) {
                ("PUT", "") => {
                    let offset: u64 = q("offset")?.parse().ok()?;
                    st.puts += 1;
                    if via_cable && self.unplug_after_puts.is_some_and(|n| st.puts > n) {
                        if let Some(c) = &self.cable { c.store(false, Ordering::SeqCst); }
                        return None;
                    }
                    if st.puts == 1 {
                        if let Some(p) = &self.grow_on_first_put {
                            let mut f = fs::OpenOptions::new().append(true).open(p).unwrap();
                            f.write_all(b"more").unwrap();
                        }
                    }
                    if self.fail_first_put_at_or_above.is_some_and(|t| offset >= t) && st.failed.insert(offset) {
                        return Some((500, "{}".into()));
                    }
                    let end = offset + body.len() as u64;
                    if end > st.size { return Some((416, "{}".into())); }
                    st.data[offset as usize..end as usize].copy_from_slice(&body);
                    st.taken.push((offset, body.len() as u64));
                    st.got.add(offset, end);
                    *st.stored.entry(offset).or_default() += 1;
                    Some((200, format!(r#"{{"ok":true,"written":{}}}"#, body.len())))
                }
                ("GET", "/status") => {
                    if st.committing_left > 0 {
                        st.committing_left -= 1;
                        st.committing_seen += 1;
                        let v = serde_json::json!({"state": "committing", "expected_size": st.size, "received_ranges": [[0, st.size]]});
                        return Some((200, v.to_string()));
                    }
                    let ranges: Vec<[u64; 2]> = st.got.list().iter().map(|(a, b)| [*a, *b]).collect();
                    let v = serde_json::json!({"state": st.ended.unwrap_or("open"), "expected_size": st.size,
                                               "received_ranges": ranges, "commit_sha256": st.sha});
                    Some((200, v.to_string()))
                }
                ("POST", "/commit") => {
                    st.commits += 1;
                    if self.lose_first_commit && st.commits == 1 { return None; }
                    if let Some(code) = self.commit_code { return Some((code, "The file changed on the iPhone.".into())); }
                    let want = head.lines().find_map(|l| l.strip_prefix("X-NX-SHA256: ")).unwrap_or("").trim().to_string();
                    let mut h = Sha256::new();
                    h.update(&st.data);
                    let sha = h.finalize_hex();
                    if !st.got.is_complete(st.size) || !sha.eq_ignore_ascii_case(&want) { return Some((422, "{}".into())); }
                    st.ended = Some("committed");
                    st.sha = Some(sha);
                    st.committing_left = self.committing_polls;
                    if self.drop_commit_answer { return None; }
                    Some((201, r#"{"ok":true}"#.into()))
                }
                ("DELETE", "") => {
                    st.deletes += 1;
                    st.ended = Some("aborted");
                    Some((200, "{}".into()))
                }
                _ => Some((404, "{}".into())),
            }
        }

        fn start(self) -> (Arc<Self>, std::net::SocketAddr) {
            let phone = Arc::new(self);
            let addr = Self::serve(&phone, false);
            (phone, addr)
        }

        /// Serves this phone on a new port; `via_cable` marks the port that stands for the cable.
        fn serve(phone: &Arc<Self>, via_cable: bool) -> std::net::SocketAddr {
            let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
            let addr = listener.local_addr().unwrap();
            let served = phone.clone();
            thread::spawn(move || {
                for conn in listener.incoming().flatten() {
                    let phone = served.clone();
                    thread::spawn(move || {
                        let mut r = BufReader::new(conn.try_clone().unwrap());
                        let mut first = String::new();
                        if r.read_line(&mut first).unwrap_or(0) == 0 { return; }
                        let mut head = String::new();
                        let mut len = 0usize;
                        loop {
                            let mut l = String::new();
                            if r.read_line(&mut l).unwrap_or(0) == 0 || l == "\r\n" { break; }
                            if let Some(v) = l.strip_prefix("Content-Length: ") { len = v.trim().parse().unwrap_or(0); }
                            head.push_str(&l);
                        }
                        let mut body = vec![0u8; len];
                        if r.read_exact(&mut body).is_err() { return; }
                        let mut parts = first.split_whitespace();
                        let (m, t) = (parts.next().unwrap_or("").to_string(), parts.next().unwrap_or("").to_string());
                        let mut conn = conn;
                        if via_cable && phone.cable.as_ref().is_some_and(|c| !c.load(Ordering::SeqCst)) {
                            return;
                        }
                        if let Some((code, text)) = phone.answer(&m, &t, &head, body, via_cable) {
                            let _ = write!(conn, "HTTP/1.1 {code} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{text}", text.len());
                        }
                    });
                }
            });
            addr
        }
    }

    fn b75_source(name: &str) -> (PathBuf, Vec<u8>) {
        let dir = std::env::temp_dir().join(format!("nx-b75-v2-{}", crate::crypto::generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let data: Vec<u8> = (0..(9 * 1024 * 1024 + 123) as u32).map(|i| (i.wrapping_mul(2_654_435_761) >> 13) as u8).collect();
        let path = dir.join(name);
        fs::write(&path, &data).unwrap();
        (path, data)
    }

    fn b75_send(addr: std::net::SocketAddr, path: &Path, size: u64) -> PieceSend {
        let open = move || -> Result<Box<dyn Wire>, String> {
            std::net::TcpStream::connect(addr).map(|s| Box::new(s) as Box<dyn Wire>).map_err(|e| e.to_string())
        };
        send_in_pieces(&open, "1234", path, size, "root=r&path=%2Fa.bin", "", PiecePlan::BUILD_75, &AtomicU32::new(0), &|| false, &|_| true, &mut |_| {}, &crate::jobs::OpenGate)
    }

    fn b76_budget(cap: u64) -> &'static ByteBudget {
        Box::leak(Box::new(ByteBudget::new(cap)))
    }

    fn b76_send(addr: std::net::SocketAddr, path: &Path, size: u64, plan: PiecePlan, pressure: &AtomicU32, cancelled: &(dyn Fn() -> bool + Sync)) -> PieceSend {
        let open = move || -> Result<Box<dyn Wire>, String> {
            std::net::TcpStream::connect(addr).map(|s| Box::new(s) as Box<dyn Wire>).map_err(|e| e.to_string())
        };
        send_in_pieces(&open, "1234", path, size, "root=r&path=%2Fa.bin", "", plan, pressure, cancelled, &|_| true, &mut |_| {}, &crate::jobs::OpenGate)
    }

    /// NX076-05: a smaller piece size sends the whole file in that size, with a short last piece.
    #[test]
    fn b76_smaller_pieces_with_a_short_tail() {
        let (path, data) = b75_source("t1.bin");
        let (phone, addr) = FakePhone::default().start();
        let budget = b76_budget(64 * 1024 * 1024);
        let plan = PiecePlan { piece: 1024 * 1024, lanes: 2, budgeted: true, budget };
        assert_eq!(b76_send(addr, &path, data.len() as u64, plan, &AtomicU32::new(0), &|| false), PieceSend::Kept(201));
        let st = phone.state.lock().unwrap();
        assert_eq!(st.data, data);
        let mut lens: Vec<u64> = st.taken.iter().map(|t| t.1).collect();
        lens.sort();
        assert_eq!(lens.len(), 10);
        assert_eq!(lens[0], 123, "the last piece is the short tail");
        assert!(lens[1..].iter().all(|l| *l == 1024 * 1024));
        assert!(st.taken.iter().all(|(at, _)| at % (1024 * 1024) == 0));
        assert_eq!(budget.stats().0, 0, "every piece's memory is given back");
    }

    /// NX076-05: a slow iPhone that answers pieces out of order still gets every byte once; no more
    /// pieces are in flight than the lanes allow, and memory stays within pieces × (2 × lanes + 1).
    #[test]
    fn b76_slow_iphone_out_of_order_stays_within_lanes_and_memory() {
        let (path, data) = b75_source("t2.bin");
        let (phone, addr) = FakePhone { put_delay: Duration::from_millis(20), first_put_extra: Duration::from_millis(400), ..Default::default() }.start();
        let budget = b76_budget(64 * 1024 * 1024);
        let plan = PiecePlan { piece: 2 * 1024 * 1024, lanes: 4, budgeted: true, budget };
        assert_eq!(b76_send(addr, &path, data.len() as u64, plan, &AtomicU32::new(0), &|| false), PieceSend::Kept(201));
        let st = phone.state.lock().unwrap();
        assert_eq!(st.data, data);
        assert_ne!(st.taken[0].0, 0, "the first piece was answered after later ones");
        assert!(st.peak <= 4, "in flight at once: {}", st.peak);
        assert!(st.stored.values().all(|n| *n == 1));
        let (used, high, _) = budget.stats();
        assert_eq!(used, 0);
        assert!(high <= 2 * 1024 * 1024 * 9, "most held: {high}");
    }

    /// NX076-05: a tuned send waits for memory before reading a piece; the waits are counted as
    /// pressure and the budget is never passed.
    #[test]
    fn b76_tuned_pieces_wait_for_memory_and_count_pressure() {
        let (path, data) = b75_source("t3.bin");
        let (phone, addr) = FakePhone { put_delay: Duration::from_millis(30), ..Default::default() }.start();
        let budget = b76_budget(3 * 1024 * 1024);
        let plan = PiecePlan { piece: 1024 * 1024, lanes: 4, budgeted: true, budget };
        let pressure = AtomicU32::new(0);
        assert_eq!(b76_send(addr, &path, data.len() as u64, plan, &pressure, &|| false), PieceSend::Kept(201));
        assert_eq!(phone.state.lock().unwrap().data, data);
        let (used, high, waits) = budget.stats();
        assert_eq!(used, 0);
        assert!(high <= 3 * 1024 * 1024, "most held: {high}");
        assert!(waits > 0 && pressure.load(Ordering::Relaxed) > 0);
    }

    /// NX076-05: Cancel while a piece waits for memory stops at once; nothing is read or kept.
    #[test]
    fn b76_cancel_while_waiting_for_memory() {
        let (path, data) = b75_source("t4.bin");
        let (phone, addr) = FakePhone::default().start();
        let budget = b76_budget(2 * 1024 * 1024);
        let other_job = budget.charge(2 * 1024 * 1024);
        let plan = PiecePlan { piece: 1024 * 1024, lanes: 2, budgeted: true, budget };
        let t = Instant::now();
        let cancelled = move || t.elapsed() > Duration::from_millis(200);
        assert_eq!(b76_send(addr, &path, data.len() as u64, plan, &AtomicU32::new(0), &cancelled), PieceSend::Cancelled);
        assert!(t.elapsed() < Duration::from_secs(2));
        let st = phone.state.lock().unwrap();
        assert_eq!((st.puts, st.commits, st.deletes), (0, 0, 1));
        assert_eq!(budget.stats().0, 2 * 1024 * 1024, "only the other job's memory is still held");
        drop(other_job);
    }

    /// NX076-05: the Build 75 values are counted but never wait, even when the budget is full, so a
    /// default send runs exactly as before.
    #[test]
    fn b76_build_75_values_never_wait() {
        let (path, data) = b75_source("t5.bin");
        let (phone, addr) = FakePhone::default().start();
        let budget = b76_budget(1024 * 1024);
        let _full = budget.charge(1024 * 1024);
        let plan = PiecePlan { budget, ..PiecePlan::BUILD_75 };
        let pressure = AtomicU32::new(0);
        assert_eq!(b76_send(addr, &path, data.len() as u64, plan, &pressure, &|| false), PieceSend::Kept(201));
        assert_eq!(phone.state.lock().unwrap().data, data);
        assert_eq!((pressure.load(Ordering::Relaxed), budget.stats().2), (0, 0));
        let mut lens: Vec<u64> = phone.state.lock().unwrap().taken.iter().map(|t| t.1).collect();
        lens.sort();
        assert_eq!(lens, vec![123 + 1024 * 1024, 4 * 1024 * 1024, 4 * 1024 * 1024], "Build 75's 4 MB pieces");
    }

    /// Sends `path` as the job does: every request through the job's own gate, its bytes counted there.
    fn b79_send(addr: std::net::SocketAddr, path: &Path, size: u64, plan: PiecePlan, job: &crate::jobs::Job, counted: &AtomicU64) -> PieceSend {
        let open = move || -> Result<Box<dyn Wire>, String> {
            std::net::TcpStream::connect(addr).map(|s| Box::new(s) as Box<dyn Wire>).map_err(|e| e.to_string())
        };
        let took = |n: u64| { job.add_bytes(n); counted.fetch_add(n, Ordering::Relaxed); !job.cancelled() };
        send_through_pauses(job, counted, &mut || {
            send_in_pieces(&open, "1234", path, size, "root=r&path=%2Fa.bin", "", plan, &AtomicU32::new(0), &|| job.cancelled(), &took, &mut |_| {}, job)
        })
    }

    fn b79_job_json(jobs: &crate::jobs::Jobs) -> serde_json::Value {
        serde_json::from_str::<serde_json::Value>(&jobs.json()).unwrap()["jobs"][0].clone()
    }

    fn b79_until(what: &str, ok: impl Fn() -> bool) {
        let end = Instant::now() + Duration::from_secs(10);
        while !ok() {
            assert!(Instant::now() < end, "never: {what}");
            thread::sleep(Duration::from_millis(2));
        }
    }

    /// NX079-06: a job is "pausing" while pieces are on their way. Once it says "paused" none is, none starts and
    /// nothing more is counted, with one connection or several. Resume finishes the same upload, each byte once.
    #[test]
    fn b79_paused_means_nothing_leaves_and_resume_finishes_the_same_upload() {
        let (path, data) = b75_source("p1.bin");
        for lanes in [1usize, 4] {
            let takes = Arc::new(AtomicU32::new(0));
            let (phone, addr) = FakePhone { takes: Some(takes.clone()), ..Default::default() }.start();
            let budget = b76_budget(64 * 1024 * 1024);
            let plan = PiecePlan { piece: 512 * 1024, lanes, budgeted: true, budget };
            let jobs = crate::jobs::Jobs::default();
            let job = jobs.start("upload", "Sending");
            let sender = {
                let (job, path, len) = (job.clone(), path.clone(), data.len() as u64);
                thread::spawn(move || b79_send(addr, &path, len, plan, &job, &AtomicU64::new(0)))
            };
            let taken_and_out = || { let st = phone.state.lock().unwrap(); (st.puts as usize, st.inflight as usize) };
            for turn in 1..=2usize {
                b79_until("a piece on every connection", || taken_and_out() == ((turn - 1) * lanes, lanes));
                assert!(jobs.control(&job.id, "pause"));
                thread::sleep(Duration::from_millis(100));
                assert_eq!(b79_job_json(&jobs)["state"], "pausing", "pieces are still on their way");
                takes.store(lanes as u32, Ordering::SeqCst);
                b79_until("paused", || b79_job_json(&jobs)["state"] == "paused");
                let bytes = b79_job_json(&jobs)["bytes"].clone();
                assert_eq!(bytes, (turn * lanes * plan.piece) as u64, "what was on its way is counted");
                thread::sleep(Duration::from_millis(200));
                assert_eq!(taken_and_out(), (turn * lanes, 0), "no piece starts while paused");
                assert_eq!((&b79_job_json(&jobs)["bytes"], &b79_job_json(&jobs)["state"]), (&bytes, &"paused".into()));
                assert!(jobs.control(&job.id, "resume"));
            }
            takes.store(u32::MAX, Ordering::SeqCst);
            assert_eq!(sender.join().unwrap(), PieceSend::Kept(201));
            let st = phone.state.lock().unwrap();
            assert_eq!(st.data, data);
            assert!(st.stored.values().all(|n| *n == 1), "each piece kept once");
            assert_eq!((st.commits, st.deletes, budget.stats().0), (1, 0, 0));
            assert_eq!(b79_job_json(&jobs)["bytes"], data.len() as u64);
            assert_eq!(job.pauses().0, 2);
        }
    }

    /// NX079-06: Cancel while paused stops for good and the iPhone keeps nothing; the memory is given back.
    #[test]
    fn b79_cancel_while_paused_keeps_nothing() {
        let (path, data) = b75_source("p2.bin");
        let takes = Arc::new(AtomicU32::new(2));
        let (phone, addr) = FakePhone { takes: Some(takes.clone()), ..Default::default() }.start();
        let budget = b76_budget(64 * 1024 * 1024);
        let plan = PiecePlan { piece: 512 * 1024, lanes: 2, budgeted: true, budget };
        let jobs = crate::jobs::Jobs::default();
        let job = jobs.start("upload", "Sending");
        let sender = {
            let (job, len) = (job.clone(), data.len() as u64);
            thread::spawn(move || b79_send(addr, &path, len, plan, &job, &AtomicU64::new(0)))
        };
        let taken_and_out = || { let st = phone.state.lock().unwrap(); (st.puts, st.inflight) };
        b79_until("two pieces taken and two on their way", || taken_and_out() == (2, 2));
        assert!(jobs.control(&job.id, "pause"));
        takes.store(u32::MAX, Ordering::SeqCst);
        b79_until("paused", || b79_job_json(&jobs)["state"] == "paused");
        assert!(jobs.control(&job.id, "cancel"));
        assert_eq!(sender.join().unwrap(), PieceSend::Cancelled);
        let st = phone.state.lock().unwrap();
        assert_eq!((st.puts, st.commits, st.deletes, budget.stats().0), (4, 0, 1, 0));
    }

    /// NX079-06: the iPhone dropped the upload while the job was paused: the file goes again from its start and
    /// its bytes are counted once. The same end without a pause is a refusal, as before.
    #[test]
    fn b79_an_upload_dropped_during_a_pause_starts_again() {
        let (path, data) = b75_source("p3.bin");
        let plan = PiecePlan { piece: 1024 * 1024, lanes: 2, budgeted: false, budget: b76_budget(64 * 1024 * 1024) };
        for paused in [true, false] {
            let takes = Arc::new(AtomicU32::new(4));
            let (phone, addr) = FakePhone { takes: Some(takes.clone()), ..Default::default() }.start();
            let jobs = crate::jobs::Jobs::default();
            let job = jobs.start("upload", "Sending");
            let sender = {
                let (job, path, len) = (job.clone(), path.clone(), data.len() as u64);
                thread::spawn(move || b79_send(addr, &path, len, plan, &job, &AtomicU64::new(0)))
            };
            b79_until("four pieces taken and two on their way", || { let st = phone.state.lock().unwrap(); (st.puts, st.inflight) == (4, 2) });
            if !paused {
                phone.state.lock().unwrap().dropped = true;
                takes.store(u32::MAX, Ordering::SeqCst);
                assert_eq!(sender.join().unwrap(), PieceSend::Refused(404, UPLOAD_STOPPED.into()));
                continue;
            }
            assert!(jobs.control(&job.id, "pause"));
            takes.store(u32::MAX, Ordering::SeqCst);
            b79_until("paused", || b79_job_json(&jobs)["state"] == "paused");
            phone.state.lock().unwrap().dropped = true;
            assert!(jobs.control(&job.id, "resume"));
            assert_eq!(sender.join().unwrap(), PieceSend::Kept(201));
            assert_eq!(phone.state.lock().unwrap().data, data);
            assert_eq!(b79_job_json(&jobs)["bytes"], data.len() as u64);
        }
    }


    /// NX079-06: a paused job's time is in none of a copy's times, and the record says it was paused.
    #[test]
    fn b79_paused_time_is_left_out_of_the_timing_record() {
        let start = Instant::now();
        let at = |ms: u64| start + Duration::from_millis(ms);
        let mut c = PhaseClock::starting(start);
        c.sending_at(at(100));
        c.took_at(10, at(5_100));
        assert_eq!(c.split(at(5_300)), (100, 5_000, 200, 5_300));
        c.paused(1, Duration::from_millis(4_000));
        assert_eq!(c.split(at(5_300)), (100, 1_000, 200, 1_300));
        // Paused before the first byte: no phase goes below zero and they still add up.
        c.paused(1, Duration::from_millis(5_250));
        let (prep, xfer, fin, total) = c.split(at(5_300));
        assert_eq!((prep + xfer + fin, total), (50, 50));
    }

    /// Pieces lost on the first pass are sent again from the iPhone's status, each kept once.
    #[test]
    fn b75_pieces_resume_from_status_and_store_each_once() {
        let (path, data) = b75_source("a.bin");
        let (phone, addr) = FakePhone { fail_first_put_at_or_above: Some(V2_PIECE as u64), ..Default::default() }.start();
        assert_eq!(b75_send(addr, &path, data.len() as u64), PieceSend::Kept(201));
        let st = phone.state.lock().unwrap();
        assert_eq!(st.data, data);
        assert_eq!(st.stored.len(), 3);
        assert!(st.stored.values().all(|n| *n == 1), "each piece kept once: {:?}", st.stored);
        assert!(!st.failed.is_empty());
        assert_eq!((st.commits, st.deletes), (1, 0));
    }

    /// The commit was kept but its answer was lost: the status settles it, with no second commit.
    #[test]
    fn b75_lost_commit_answer_is_confirmed_from_status() {
        let (path, data) = b75_source("b.bin");
        let (phone, addr) = FakePhone { drop_commit_answer: true, ..Default::default() }.start();
        assert_eq!(b75_send(addr, &path, data.len() as u64), PieceSend::Kept(200));
        let st = phone.state.lock().unwrap();
        assert_eq!((st.commits, st.deletes), (1, 0));
        assert_eq!(st.data, data);
    }

    /// FIX-06 (a): the commit answer is lost while the iPhone is still hashing and saving; the PC
    /// keeps looking while it says "committing" (more than the old 4 looks) and then sees it kept.
    #[test]
    fn b75r_long_committing_is_waited_on_then_kept() {
        let (path, data) = b75_source("f6a.bin");
        let (phone, addr) = FakePhone { drop_commit_answer: true, committing_polls: 7, ..Default::default() }.start();
        assert_eq!(b75_send(addr, &path, data.len() as u64), PieceSend::Kept(200));
        let st = phone.state.lock().unwrap();
        assert!(st.committing_seen >= 5, "looked while committing: {}", st.committing_seen);
        assert_eq!((st.commits, st.deletes), (1, 0));
        assert_eq!(st.data, data);
    }

    /// FIX-06 (b): the commit never reached the iPhone; its status says "open" with every byte there,
    /// so the commit is sent again (no piece is sent twice) and the file is kept.
    #[test]
    fn b75r_commit_that_never_arrived_is_sent_again() {
        let (path, data) = b75_source("f6b.bin");
        let (phone, addr) = FakePhone { lose_first_commit: true, ..Default::default() }.start();
        assert_eq!(b75_send(addr, &path, data.len() as u64), PieceSend::Kept(201));
        let st = phone.state.lock().unwrap();
        assert_eq!((st.commits, st.deletes), (2, 0));
        assert!(st.stored.values().all(|n| *n == 1), "no piece sent twice: {:?}", st.stored);
        assert_eq!(st.data, data);
    }

    /// FIX-06: Cancel while the iPhone is still committing stops the wait (and asks it to drop the upload).
    #[test]
    fn b75r_cancel_while_committing_stops_the_wait() {
        let looks = std::sync::atomic::AtomicU32::new(0);
        let status = || {
            looks.fetch_add(1, Ordering::SeqCst);
            Some(("committing".to_string(), 10, crate::fs_ops::ByteRanges::default(), None))
        };
        let again = || -> Result<Option<(u16, String)>, PieceStop> { panic!("not sent again while committing") };
        let stop = AtomicBool::new(false);
        let cancelled = || { if looks.load(Ordering::SeqCst) >= 3 { stop.store(true, Ordering::SeqCst); } stop.load(Ordering::SeqCst) };
        let t = Instant::now();
        let out = settle_lost_commit(&status, &again, "x", 10, &cancelled, Duration::from_millis(10), Duration::from_secs(120));
        assert_eq!(out, Settled::Stop(PieceStop::Cancelled));
        assert!(t.elapsed() < Duration::from_secs(1));
    }

    /// The file grows while it is sent: nothing is committed and the upload is dropped.
    #[test]
    fn b75_changed_source_is_never_committed() {
        let (path, data) = b75_source("c.bin");
        let (phone, addr) = FakePhone { grow_on_first_put: Some(path.clone()), ..Default::default() }.start();
        assert_eq!(b75_send(addr, &path, data.len() as u64), PieceSend::SourceChanged);
        let st = phone.state.lock().unwrap();
        assert_eq!((st.commits, st.deletes), (0, 1));
    }

    /// The iPhone refuses the commit (its file changed since it was checked): refused, nothing kept.
    #[test]
    fn b75_refused_commit_is_reported() {
        let (path, data) = b75_source("d.bin");
        let (phone, addr) = FakePhone { commit_code: Some(412), ..Default::default() }.start();
        assert!(matches!(b75_send(addr, &path, data.len() as u64), PieceSend::Refused(412, _)));
        assert_eq!(fs::read(&path).unwrap(), data);
        assert_eq!(phone.state.lock().unwrap().commits, 1);
    }

    /// Pieces are used only when the iPhone says it takes them; an older iPhone gets the old way.
    #[test]
    fn b75_pieces_only_for_an_iphone_that_takes_them() {
        let (_, old) = FakePhone::default().start();
        let (_, new) = FakePhone { caps: Some(r#"{"version":"2.0.75","features":["upload-v2"]}"#.into()), ..Default::default() }.start();
        let opener = |addr: std::net::SocketAddr| move || -> Result<Box<dyn Wire>, String> {
            std::net::TcpStream::connect(addr).map(|s| Box::new(s) as Box<dyn Wire>).map_err(|e| e.to_string())
        };
        assert!(!phone_caps(&opener(old), "1234").unwrap().has("upload-v2"));
        assert!(phone_caps(&opener(new), "1234").unwrap().has("upload-v2"));
        let nobody = || -> Result<Box<dyn Wire>, String> { Err("unplugged".into()) };
        assert!(phone_caps(&nobody, "1234").is_none());
    }

    // Build 75 (NX075-05): the cable and Wi-Fi as the router sees them.
    struct FakeRoutes {
        usb_addr: std::net::SocketAddr,
        wifi_addr: std::net::SocketAddr,
        cable: Arc<AtomicBool>,
        wifi: AtomicBool,
        usb_id: Mutex<Option<String>>,
    }

    impl RouteEnv for FakeRoutes {
        fn usb(&self) -> Option<(u32, Option<String>)> {
            self.cable.load(Ordering::SeqCst).then(|| (7, self.usb_id.lock().unwrap().clone()))
        }
        fn wifi_present(&self, _phone_id: &str) -> bool {
            self.wifi.load(Ordering::SeqCst)
        }
        fn connect(&self, link: IphoneLink, _phone_id: Option<&str>) -> Result<UsbStream, String> {
            let addr = match link {
                IphoneLink::Usb(_) if self.cable.load(Ordering::SeqCst) => self.usb_addr,
                IphoneLink::Wifi if self.wifi.load(Ordering::SeqCst) => self.wifi_addr,
                _ => return Err("not reachable".into()),
            };
            std::net::TcpStream::connect(addr).map(UsbStream::Tcp).map_err(|e| e.to_string())
        }
    }

    const B75_CAPS: &str = r#"{"version":"2.0.75","phone_id":"P1","server_epoch":"E1","features":["upload-v2","resumable-switch"]}"#;

    /// One phone served on a "cable" port and a "Wi-Fi" port, sharing its uploads.
    fn b75_two_links(phone: FakePhone, wifi_caps: Option<&str>) -> (Arc<FakePhone>, FakeRoutes) {
        let cable = phone.cable.clone().unwrap_or_else(|| Arc::new(AtomicBool::new(true)));
        let phone = Arc::new(phone);
        let usb_addr = FakePhone::serve(&phone, true);
        let wifi_addr = match wifi_caps {
            Some(other) => FakePhone { caps: Some(other.into()), ..Default::default() }.start().1,
            None => FakePhone::serve(&phone, false),
        };
        let env = FakeRoutes { usb_addr, wifi_addr, cable, wifi: AtomicBool::new(true), usb_id: Mutex::new(Some("P1".into())) };
        (phone, env)
    }

    /// Build 75 review (FIX-05): a route that connects and then says nothing.
    struct SilentRoutes {
        wifi_addr: std::net::SocketAddr,
    }

    impl RouteEnv for SilentRoutes {
        fn usb(&self) -> Option<(u32, Option<String>)> {
            None
        }
        fn wifi_present(&self, _phone_id: &str) -> bool {
            true
        }
        fn connect(&self, _link: IphoneLink, _phone_id: Option<&str>) -> Result<UsbStream, String> {
            std::net::TcpStream::connect(self.wifi_addr).map(UsbStream::Tcp).map_err(|e| e.to_string())
        }
    }

    fn b75r_silent_routes() -> SilentRoutes {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let wifi_addr = listener.local_addr().unwrap();
        thread::spawn(move || {
            let mut held = Vec::new();
            for conn in listener.incoming().flatten() {
                held.push(conn); // accepted, never answered
            }
        });
        SilentRoutes { wifi_addr }
    }

    /// FIX-05: a silent probe gives up after the probe limit instead of hanging, and a Cancel during
    /// a reroute that is probing a silent route ends it within 2 s.
    #[test]
    fn b75r_silent_probe_times_out_and_reroute_honours_cancel() {
        let env = b75r_silent_routes();
        let caps = PhoneCaps::parse(B75_CAPS).1;
        let never = || false;
        let r = IphoneLinkRouter::known(&env, "1234", IphoneLink::Usb(7), caps.clone(), &never, "");
        let t = Instant::now();
        assert_eq!(r.check(IphoneLink::Wifi), RouteCheck::Unreachable);
        let took = t.elapsed();
        assert!(took >= PROBE_TIMEOUT - Duration::from_millis(200), "waited the probe limit, took {took:?}");
        assert!(took < PROBE_TIMEOUT + Duration::from_secs(2), "silent probe gave up, took {took:?}");

        let stop = AtomicBool::new(false);
        let cancelled = || stop.load(Ordering::SeqCst);
        let mut r = IphoneLinkRouter::known(&env, "1234", IphoneLink::Usb(7), caps, &cancelled, "");
        r.grace = Duration::ZERO;
        r.wait = Duration::from_secs(60);
        thread::scope(|scope| {
            scope.spawn(|| {
                thread::sleep(Duration::from_millis(300));
                stop.store(true, Ordering::SeqCst);
            });
            let t = Instant::now();
            let err = r.reroute(0).unwrap_err();
            assert_eq!(err, SEND_CANCELLED);
            assert!(t.elapsed() < Duration::from_millis(2300), "Cancel honoured within 2 s, took {:?}", t.elapsed());
        });
    }

    fn b75_quick(mut r: IphoneLinkRouter<'_>) -> IphoneLinkRouter<'_> {
        r.grace = Duration::from_millis(150);
        r.wait = Duration::from_millis(800);
        r
    }

    /// MED-03: the Save to PC progress follows the save when it moves to Wi-Fi, so the iPhone keeps
    /// showing it (and keeps its screen awake) instead of timing it out.
    #[test]
    fn b75r_save_progress_follows_the_route() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let wifi = listener.local_addr().unwrap();
        let got = Arc::new(AtomicUsize::new(0));
        let seen = got.clone();
        thread::spawn(move || {
            for conn in listener.incoming().flatten() {
                let mut r = BufReader::new(conn.try_clone().unwrap());
                let mut first = String::new();
                let _ = r.read_line(&mut first);
                if first.starts_with("POST /_nx_usb/transfer-status?") { seen.fetch_add(1, Ordering::SeqCst); }
                let mut c = conn;
                let _ = c.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
            }
        });
        let on_wifi = Arc::new(AtomicBool::new(false));
        let route = on_wifi.clone();
        let connect = move || -> Result<UsbStream, String> {
            if route.load(Ordering::SeqCst) { std::net::TcpStream::connect(wifi).map(UsbStream::Tcp).map_err(|e| e.to_string()) }
            else { Err("cable gone".into()) }
        };
        let progress = Arc::new(SaveJob::new(SaveProgress::new("s1".into(), 0, "a.bin".into(), 1)));
        progress.phase("copying");
        let p = progress.clone();
        let reporter = thread::spawn(move || report_progress_over(&connect, &|| "1234".into(), &p, Duration::from_millis(20), Duration::from_secs(5)));
        thread::sleep(Duration::from_millis(100));
        assert_eq!(got.load(Ordering::SeqCst), 0, "nothing reaches the iPhone while its route is gone");
        on_wifi.store(true, Ordering::SeqCst);
        // A busy machine may need longer than the 20 ms between two reports.
        let end = Instant::now() + Duration::from_secs(4);
        while got.load(Ordering::SeqCst) < 2 && Instant::now() < end { thread::sleep(Duration::from_millis(10)); }
        assert!(got.load(Ordering::SeqCst) >= 2, "progress goes on over the new route");
        progress.done();
        reporter.join().unwrap();
    }

    /// NX079-04: the iPhone's Cancel comes back in the answer to a report. It counts only for the save it names,
    /// once per press; the last report says how that ended and is sent until the iPhone says it has it. An
    /// older iPhone is told nothing new and gets the last report once, as before.
    #[test]
    fn b79_reports_bring_back_the_iphones_cancel_and_repeat_the_last_one() {
        let job = "ab".repeat(16);
        let press = "cd".repeat(16);
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let asked: Arc<Mutex<Vec<String>>> = Default::default();
        // What the iPhone answers next: (job, cancel, last), or None to drop the connection.
        let answers: Arc<Mutex<Option<(String, String, bool)>>> = Arc::new(Mutex::new(Some((job.clone(), String::new(), false))));
        {
            let (asked, answers) = (asked.clone(), answers.clone());
            thread::spawn(move || for conn in listener.incoming().flatten() {
                let mut r = BufReader::new(conn.try_clone().unwrap());
                let Ok(Some(head)) = read_request_head(&mut r) else { continue };
                let q = |k: &str| head.query.get(k).cloned().unwrap_or_default();
                asked.lock().unwrap().push(format!("{} {} {} {}", q("state"), q("control"), q("cancel"), q("saved")));
                let Some((job, cancel, last)) = answers.lock().unwrap().clone() else { continue };
                let body = serde_json::json!({"ok": true, "job": job, "cancel": cancel, "last": last}).to_string();
                let mut c = conn;
                let _ = write!(c, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len());
            });
        }
        let start = |knows: bool| {
            let save = Arc::new(SaveJob::new(SaveProgress::new(job.clone(), 1, "film.mov".into(), 1)));
            save.lock().knows = knows;
            save.phase("copying");
            let reporter = {
                let save = save.clone();
                thread::spawn(move || report_progress_over(&|| std::net::TcpStream::connect(addr).map(UsbStream::Tcp).map_err(|e| e.to_string()),
                    &|| "1234".into(), &save, Duration::from_millis(10), Duration::from_secs(5)))
            };
            (save, reporter)
        };
        let heard = |what: &str| asked.lock().unwrap().iter().filter(|l| *l == what).count();

        let (save, reporter) = start(true);
        b79_until("reports", || heard("copying 1  0") > 1);
        // Another save's Cancel, and one without a proper id, change nothing.
        *answers.lock().unwrap() = Some(("ef".repeat(16), press.clone(), true));
        thread::sleep(Duration::from_millis(60));
        *answers.lock().unwrap() = Some((job.clone(), "now".into(), false));
        thread::sleep(Duration::from_millis(60));
        assert!(!save.lock().cancel);
        *answers.lock().unwrap() = Some((job.clone(), press.clone(), false));
        b79_until("the iPhone's Cancel", || save.lock().cancel);
        assert_eq!(save.lock().cancel_by, "iphone");
        b79_until("the press is given back", || heard(&format!("copying 1 {press} 0")) > 0);
        // The save ends. The iPhone doesn't get the last report at first, then says it has it.
        *answers.lock().unwrap() = None;
        drop(SaveEnds(save.clone()));
        b79_until("the last report again", || heard(&format!("cancelled 1 {press} 0")) > 2);
        assert!(!reporter.is_finished());
        *answers.lock().unwrap() = Some((job.clone(), String::new(), true));
        reporter.join().unwrap();

        // An older iPhone: no control, its own words, one last report.
        asked.lock().unwrap().clear();
        *answers.lock().unwrap() = Some((job.clone(), press.clone(), false));
        let (save, reporter) = start(false);
        b79_until("reports", || heard("copying   ") > 1);
        assert_eq!(save.pause(), Asked::Taken);
        thread::sleep(Duration::from_millis(60));
        assert!(!save.lock().cancel, "an answer without the new words is not read");
        save.done();
        reporter.join().unwrap();
        assert_eq!(heard("done   "), 1);
        assert_eq!(asked.lock().unwrap().iter().filter(|l| !l.starts_with("copying ") && !l.starts_with("done ")).count(), 0);
    }

    /// NX079-06: the list of leftovers says how many and how large, never where; removing needs their ids.
    #[test]
    fn b79_leftovers_are_shown_without_their_place() {
        let dir = std::env::temp_dir().join(format!("nx-left-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join(format!("{}abc", crate::stages::PREFIX));
        let mut f = File::create_new(&path).unwrap();
        f.write_all(&[1u8; 2048]).unwrap();
        crate::stages::Stages::open(Some(&dir)).began(&path, &f).unwrap();
        drop(f);
        let next = crate::stages::Stages::open(Some(&dir));
        let text = String::from_utf8(leftovers_route("GET", b"", &next).body).unwrap();
        assert!(!text.contains("NX-usb") && !text.contains("nx-left"), "{text}");
        let v: serde_json::Value = serde_json::from_str(&text).unwrap();
        assert_eq!(v["files"][0]["size"], 2048);
        assert_eq!(leftovers_route("POST", b"{}", &next).code, 400);
        let body = serde_json::json!({"action": "remove", "ids": [v["files"][0]["id"]]}).to_string();
        let v: serde_json::Value = serde_json::from_slice(&leftovers_route("POST", body.as_bytes(), &next).body).unwrap();
        assert_eq!((v["removed"].as_u64(), v["left"].as_u64()), (Some(1), Some(0)));
        assert!(!path.exists());
        let _ = fs::remove_dir_all(&dir);
    }

    /// MED-07 (b): the cable comes out while a look at the iPhone is answered; the look is asked again
    /// over Wi-Fi instead of failing the job. A request that is not safe to repeat is not asked again.
    #[test]
    fn b75r_safe_request_broken_mid_way_is_asked_again_on_the_new_route() {
        let cable = Arc::new(AtomicBool::new(true));
        let phone = FakePhone { caps: Some(B75_CAPS.into()), cable: Some(cable.clone()), unplug_on: Some("/_nx_usb/files/check"), ..Default::default() };
        let (_, env) = b75_two_links(phone, None);
        let never = || false;
        let r = b75_quick(IphoneLinkRouter::bind(&env, "1234", IphoneLink::Usb(7), &never, ""));
        let (code, body) = r.call("GET", "/_nx_usb/files/check?root=r&path=%2Fa").unwrap();
        assert_eq!((code, String::from_utf8_lossy(&body).into_owned()), (200, r#"{"version":""}"#.to_string()));
        assert_eq!(r.link(), IphoneLink::Wifi);
        assert!(IphoneLinkRouter::idempotent("POST", "/_nx_usb/files/mkdir?root=r&path=%2Fa"));
        assert!(!IphoneLinkRouter::idempotent("POST", "/_nx_usb/upload/up1/commit"));
        assert!(!IphoneLinkRouter::idempotent("PUT", "/_nx_usb/upload?x"));
    }

    /// The cable stops answering: after the grace the same iPhone is used over Wi-Fi, and the cable is
    /// used again as soon as it is back.
    #[test]
    fn b75_router_moves_to_wifi_after_grace_and_back_to_the_cable() {
        let (_, env) = b75_two_links(FakePhone { caps: Some(B75_CAPS.into()), ..Default::default() }, None);
        let never = || false;
        let r = b75_quick(IphoneLinkRouter::bind(&env, "1234", IphoneLink::Usb(7), &never, ""));
        assert!(r.switchable);
        env.cable.store(false, Ordering::SeqCst);
        let t = Instant::now();
        assert!(r.open().is_ok());
        assert_eq!(r.link(), IphoneLink::Wifi);
        assert!(t.elapsed() >= Duration::from_millis(150), "waited for the cable first");
        env.cable.store(true, Ordering::SeqCst);
        assert!(r.open().is_ok());
        assert_eq!(r.link(), IphoneLink::Usb(7));
        // Build 76 (NX076-01): the record keeps the whole history, not only where the job ended.
        assert_eq!(r.stats(), RouteStats { transport: "usb", seq: "usb_wifi_usb".into(), changes: 2, waits: 1 });
    }

    /// Wi-Fi answers with another iPhone, or the app restarted (a new server epoch): never moved.
    #[test]
    fn b75_router_refuses_another_iphone_or_a_restarted_app() {
        for other in [
            r#"{"phone_id":"P2","server_epoch":"E1","features":["resumable-switch"]}"#,
            r#"{"phone_id":"P1","server_epoch":"E9","features":["resumable-switch"]}"#,
        ] {
            let (_, env) = b75_two_links(FakePhone { caps: Some(B75_CAPS.into()), ..Default::default() }, Some(other));
            let never = || false;
            let r = b75_quick(IphoneLinkRouter::bind(&env, "1234", IphoneLink::Usb(7), &never, ""));
            env.cable.store(false, Ordering::SeqCst);
            let err = r.open().err().unwrap();
            assert!(err.contains("different iPhone"), "{err}");
            assert_eq!(r.link(), IphoneLink::Usb(7));
        }
        // A different iPhone on the cable is not taken either.
        let (_, env) = b75_two_links(FakePhone { caps: Some(B75_CAPS.into()), ..Default::default() }, None);
        let never = || false;
        let r = b75_quick(IphoneLinkRouter::bind(&env, "1234", IphoneLink::Usb(7), &never, ""));
        *env.usb_id.lock().unwrap() = Some("P2".into());
        env.wifi.store(false, Ordering::SeqCst);
        env.cable.store(false, Ordering::SeqCst);
        assert!(r.usb_back().is_none());
    }

    /// Neither link answers: a bounded wait, then a clear error; a cancel ends the wait at once.
    #[test]
    fn b75_router_waits_then_fails_and_stops_on_cancel() {
        let (_, env) = b75_two_links(FakePhone { caps: Some(B75_CAPS.into()), ..Default::default() }, None);
        let never = || false;
        let r = b75_quick(IphoneLinkRouter::bind(&env, "1234", IphoneLink::Usb(7), &never, ""));
        env.cable.store(false, Ordering::SeqCst);
        env.wifi.store(false, Ordering::SeqCst);
        let t = Instant::now();
        assert!(r.open().err().unwrap().contains("60 seconds"));
        assert!(t.elapsed() >= Duration::from_millis(900));

        let stop = AtomicBool::new(false);
        let cancelled = || stop.load(Ordering::SeqCst);
        env.wifi.store(true, Ordering::SeqCst);
        let r = b75_quick(IphoneLinkRouter::bind(&env, "1234", IphoneLink::Wifi, &cancelled, ""));
        assert!(r.switchable);
        env.wifi.store(false, Ordering::SeqCst);
        stop.store(true, Ordering::SeqCst);
        assert_eq!(r.open().err().unwrap(), SEND_CANCELLED);
    }

    /// An older iPhone (no "resumable-switch") stays on its first link, as in Build 74.
    #[test]
    fn b75_router_keeps_an_older_iphone_on_its_link() {
        let (_, env) = b75_two_links(FakePhone { caps: Some(r#"{"version":"2.0.74"}"#.into()), ..Default::default() }, None);
        let never = || false;
        let r = b75_quick(IphoneLinkRouter::bind(&env, "1234", IphoneLink::Usb(7), &never, ""));
        assert!(!r.switchable);
        env.cable.store(false, Ordering::SeqCst);
        let t = Instant::now();
        assert!(r.open().is_err());
        assert!(t.elapsed() < Duration::from_millis(100));
        assert_eq!(r.link(), IphoneLink::Usb(7));
    }

    /// The cable comes out in the middle of a file: the rest goes over Wi-Fi to the same iPhone, each
    /// piece is kept once and the file is committed once.
    #[test]
    fn b75_unplug_mid_file_finishes_over_wifi_without_duplicates() {
        let (path, data) = b75_source("u.bin");
        let cable = Arc::new(AtomicBool::new(true));
        let phone = FakePhone { caps: Some(B75_CAPS.into()), cable: Some(cable), unplug_after_puts: Some(1), ..Default::default() };
        let (phone, env) = b75_two_links(phone, None);
        let never = || false;
        let r = b75_quick(IphoneLinkRouter::bind(&env, "1234", IphoneLink::Usb(7), &never, ""));
        let open = || r.wire();
        let out = send_in_pieces(&open, "1234", &path, data.len() as u64, "root=r&path=%2Fu.bin", "", PiecePlan::BUILD_75, &AtomicU32::new(0), &|| false, &|_| true, &mut |_| {}, &crate::jobs::OpenGate);
        assert_eq!(out, PieceSend::Kept(201));
        assert_eq!(r.link(), IphoneLink::Wifi);
        let st = phone.state.lock().unwrap();
        assert_eq!(st.data, data);
        assert!(st.stored.values().all(|n| *n == 1), "{:?}", st.stored);
        assert_eq!((st.commits, st.deletes), (1, 0));
    }

    use crate::server::{AuthMode, CompanionServer, ServerConfig};

    // Build 74 (NX074-06): USB photo retries.
    fn answer(code: u16, len: u64, range: Option<(u64, u64, u64)>, version: Option<&str>) -> AnswerMeta {
        AnswerMeta { code, content_length: Some(len), range, version: version.map(str::to_string), content_type: None }
    }

    #[test]
    fn photo_resume_appends_only_the_right_part_of_the_same_export() {
        let rest = answer(206, 600, Some((400, 999, 1000)), Some("v1"));
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &rest), ResumePlan::Append(Some(1000)));
        // Another export of the photo: never joined to the first.
        let other = answer(206, 600, Some((400, 999, 1000)), Some("v2"));
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &other), ResumePlan::Discard);
        // Wrong start or another total.
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &answer(206, 500, Some((500, 999, 1000)), Some("v1"))), ResumePlan::Discard);
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &answer(206, 800, Some((400, 1199, 1200)), Some("v1"))), ResumePlan::Discard);
        // No version from an older iPhone app: can't prove the pieces match.
        assert_eq!(plan_resume(400, Some(1000), None, &answer(206, 600, Some((400, 999, 1000)), None)), ResumePlan::Discard);
    }

    #[test]
    fn photo_resume_never_appends_a_whole_file_to_partial_bytes() {
        // The iPhone ignored the Range and sent the whole photo again (200): start over with it.
        let whole = answer(200, 1000, None, Some("v1"));
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &whole), ResumePlan::Restart(Some(1000)));
        assert_eq!(plan_resume(0, None, None, &whole), ResumePlan::Restart(Some(1000)));
        // A 206 that covers the whole file counts as whole.
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &answer(206, 1000, Some((0, 999, 1000)), Some("v2"))), ResumePlan::Restart(Some(1000)));
        // A first answer that is only a part can't be used.
        assert_eq!(plan_resume(0, None, None, &answer(206, 10, Some((5, 14, 100)), Some("v1"))), ResumePlan::Discard);
    }

    // Build 74 review, finding 5: the whole range must agree before anything is appended.
    #[test]
    fn photo_resume_refuses_a_range_that_does_not_add_up() {
        let fits = answer(206, 600, Some((400, 999, 1000)), Some("v1"));
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &fits), ResumePlan::Append(Some(1000)));
        // Reversed range.
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &answer(206, 600, Some((400, 300, 1000)), Some("v1"))), ResumePlan::Discard);
        // Ends past the file, or stops short of its end.
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &answer(206, 700, Some((400, 1099, 1000)), Some("v1"))), ResumePlan::Discard);
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &answer(206, 100, Some((400, 499, 1000)), Some("v1"))), ResumePlan::Discard);
        // Content-Length that disagrees with the range.
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &answer(206, 599, Some((400, 999, 1000)), Some("v1"))), ResumePlan::Discard);
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &answer(206, 9999, Some((400, 999, 1000)), Some("v1"))), ResumePlan::Discard);
        // No Content-Length: the range alone bounds the read.
        let mut no_len = fits.clone();
        no_len.content_length = None;
        assert_eq!(plan_resume(400, Some(1000), Some("v1"), &no_len), ResumePlan::Append(Some(1000)));
        // A whole 206 whose length disagrees is not whole; a 200 with a range header is not trusted.
        assert_eq!(plan_resume(0, None, None, &answer(206, 999, Some((0, 999, 1000)), Some("v1"))), ResumePlan::Discard);
        assert_eq!(plan_resume(0, None, None, &answer(200, 1000, Some((0, 999, 1000)), Some("v1"))), ResumePlan::Discard);
        assert_eq!(plan_resume(0, None, None, &answer(206, 0, Some((0, 0, 0)), None)), ResumePlan::Discard);
    }

    #[test]
    fn photo_reads_stop_at_the_size_and_the_memory_limit() {
        assert_eq!(read_budget(0, Some(1000), 256), Ok(256));
        assert_eq!(read_budget(900, Some(1000), 256), Ok(100));
        assert_eq!(read_budget(1000, Some(1000), 256), Ok(0));
        // No size given: read up to the limit, then stop with an error instead of growing.
        assert_eq!(read_budget(VIEWER_MAX_BYTES - 10, None, 256), Ok(10));
        assert_eq!(read_budget(VIEWER_MAX_BYTES, None, 256), Err(()));
    }

    #[test]
    fn photo_bytes_are_checked_against_the_named_export() {
        let data = b"photo bytes";
        let mut h = Sha256::new();
        h.update(data);
        let full = h.finalize_hex();
        assert_eq!(version_matches(data, Some(&full[..32])), Some(true));
        assert_eq!(version_matches(&data[..5], Some(&full[..32])), Some(false));
        assert_eq!(version_matches(data, Some(&full[..32].to_ascii_uppercase())), Some(true));
        // No version, or one that isn't a digest prefix: nothing to check.
        assert_eq!(version_matches(data, None), None);
        assert_eq!(version_matches(data, Some("v1")), None);
    }

    /// Repeated cuts and a changed export, played against a fixture: the result is the fixture's bytes.
    #[test]
    fn photo_resume_over_repeated_cuts_ends_with_the_fixture() {
        let fixture: Vec<u8> = (0..10_000u32).map(|i| (i * 7 % 251) as u8).collect();
        let mut h = Sha256::new();
        h.update(&fixture);
        let v = h.finalize_hex()[..32].to_string();
        let mut data: Vec<u8> = Vec::new();
        let mut total = None;
        let mut version: Option<String> = None;
        // First try: whole answer, cut after 3000 bytes.
        let first = answer(200, 10_000, None, Some(&v));
        if let ResumePlan::Restart(t) = plan_resume(0, total, None, &first) { total = t; version = first.version.clone(); }
        data.extend_from_slice(&fixture[..3000]);
        // Second try: another export answers; nothing of it is appended.
        let other = answer(206, 7000, Some((3000, 9999, 10_000)), Some("ffffffffffffffffffffffffffffffff"));
        assert_eq!(plan_resume(3000, total, version.as_deref(), &other), ResumePlan::Discard);
        // Third try: the right part, cut again at 6500.
        let rest = answer(206, 7000, Some((3000, 9999, 10_000)), Some(&v));
        assert_eq!(plan_resume(3000, total, version.as_deref(), &rest), ResumePlan::Append(Some(10_000)));
        data.extend_from_slice(&fixture[3000..6500]);
        // Fourth try: the rest.
        let last = answer(206, 3500, Some((6500, 9999, 10_000)), Some(&v));
        assert_eq!(plan_resume(6500, total, version.as_deref(), &last), ResumePlan::Append(Some(10_000)));
        data.extend_from_slice(&fixture[6500..]);
        assert_eq!(data, fixture);
        assert_eq!(version_matches(&data, version.as_deref()), Some(true));
    }

    #[test]
    fn answer_meta_reads_content_range_and_version() {
        let mut h = HashMap::new();
        h.insert("content-length".to_string(), "600".to_string());
        h.insert("content-range".to_string(), "bytes 400-999/1000".to_string());
        h.insert("x-nx-version".to_string(), " abc ".to_string());
        assert_eq!(AnswerMeta::from_headers(206, &h), answer(206, 600, Some((400, 999, 1000)), Some("abc")));
        h.insert("content-range".to_string(), "bytes */1000".to_string());
        assert_eq!(AnswerMeta::from_headers(206, &h).range, None);
    }

    // Build 74 (NX074-05): safe Send to iPhone.
    fn send_fixture(bytes: &[u8]) -> (PathBuf, PathBuf) {
        let dir = std::env::temp_dir().join(format!("nx-send-test-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let file = dir.join("a.bin");
        fs::write(&file, bytes).unwrap();
        (dir, file)
    }

    #[test]
    fn checked_send_delivers_every_byte_of_an_unchanged_file() {
        let data: Vec<u8> = (0..(3 << 20) + 17).map(|i| (i % 251) as u8).collect();
        let (dir, file) = send_fixture(&data);
        let snap = snapshot_source(&file, data.len() as u64, &|| false).unwrap();
        let mut expected = Sha256::new();
        expected.update(&data);
        assert_eq!(snap.sha256, expected.finalize_hex());
        let mut out = Vec::new();
        let mut seen = 0u64;
        let sent = stream_checked(&mut fs::File::open(&file).unwrap(), &mut out, &snap, &|| true, &mut |n| { seen += n; true }).unwrap();
        assert_eq!((sent, seen), (data.len() as u64, data.len() as u64));
        assert_eq!(out, data);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn checked_send_holds_back_the_last_bytes_when_the_file_changed() {
        let data = vec![7u8; (2 << 20) + 5];
        let (dir, file) = send_fixture(&data);
        let snap = snapshot_source(&file, data.len() as u64, &|| false).unwrap();
        // Same length, different bytes: the iPhone must not receive a whole file.
        let mut changed = data.clone();
        changed[100] = 8;
        let mut out = Vec::new();
        let stop = stream_checked(&mut &changed[..], &mut out, &snap, &|| true, &mut |_| true).unwrap_err();
        assert_eq!(stop, SendStop::Changed);
        assert!(out.len() < data.len(), "the last chunk was sent");
        // Same bytes but the file was touched on the PC after the fingerprint.
        let mut out = Vec::new();
        assert_eq!(stream_checked(&mut &data[..], &mut out, &snap, &|| false, &mut |_| true).unwrap_err(), SendStop::Changed);
        assert!(out.len() < data.len());
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn checked_send_stops_on_a_shorter_file_and_on_cancel() {
        let data = vec![1u8; 4096];
        let (dir, file) = send_fixture(&data);
        let snap = snapshot_source(&file, data.len() as u64, &|| false).unwrap();
        let mut out = Vec::new();
        assert_eq!(stream_checked(&mut &data[..100], &mut out, &snap, &|| true, &mut |_| true).unwrap_err(), SendStop::Shorter);
        assert_eq!(snapshot_source(&file, 9999, &|| false).unwrap_err(), SendStop::Shorter);
        assert_eq!(snapshot_source(&file, 4096, &|| true).unwrap_err(), SendStop::Cancelled);
        let big = vec![2u8; (2 << 20) + 1];
        let (dir2, file2) = send_fixture(&big);
        let snap2 = snapshot_source(&file2, big.len() as u64, &|| false).unwrap();
        let mut out = Vec::new();
        assert_eq!(stream_checked(&mut &big[..], &mut out, &snap2, &|| true, &mut |_| false).unwrap_err(), SendStop::Cancelled);
        fs::remove_dir_all(dir).unwrap();
        fs::remove_dir_all(dir2).unwrap();
    }

    // Build 74 review, finding 3: a lost, empty or cut-off final answer.
    fn answer_from(raw: &[u8]) -> Result<(u16, Vec<u8>), String> {
        read_iphone_answer(BufReader::new(raw))
    }

    #[test]
    fn an_empty_or_cut_off_answer_is_an_error_and_never_a_refusal() {
        assert!(answer_from(b"").is_err(), "closed before the status line");
        assert!(answer_from(b"HTTP/1.1 20").is_err(), "status line cut off");
        assert!(answer_from(b"garbage\r\n\r\n").is_err(), "not an HTTP answer");
        assert!(answer_from(b"HTTP/1.1 201 Created\r\nContent-Length: 4\r\n").is_err(), "headers cut off");
        assert!(answer_from(b"HTTP/1.1 201 Created\r\nContent-Length: 10\r\n\r\n{\"ok\"").is_err(), "body cut off");
        assert!(answer_from(b"HTTP/1.1 201 Created\r\nContent-Length: x\r\n\r\n").is_err(), "bad length");
    }

    #[test]
    fn a_whole_answer_and_a_genuine_refusal_are_read_as_sent() {
        assert_eq!(answer_from(b"HTTP/1.1 201 Created\r\nContent-Length: 2\r\n\r\nok"), Ok((201, b"ok".to_vec())));
        assert_eq!(answer_from(b"HTTP/1.1 412 Precondition Failed\r\nContent-Length: 4\r\n\r\nNope"), Ok((412, b"Nope".to_vec())));
        assert_eq!(answer_from(b"HTTP/1.1 422 Unprocessable\r\n\r\nchanged"), Ok((422, b"changed".to_vec())));
        assert_eq!(answer_from(b"HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\n\r\n"), Ok((502, Vec::new())));
    }

    #[test]
    fn delivery_is_judged_only_from_the_iphone_check() {
        let sent = "a".repeat(64);
        let ok = |body: &str| -> Result<(u16, Vec<u8>), String> { Ok((200, body.as_bytes().to_vec())) };
        assert_eq!(judge_delivery(&ok(&format!("{{\"version\":\"v\",\"sha256\":\"{}\"}}", "A".repeat(64))), &sent), Delivery::Arrived);
        // Published before the disconnect but the old file is still there: not kept.
        assert_eq!(judge_delivery(&ok(&format!("{{\"version\":\"v\",\"sha256\":\"{}\"}}", "b".repeat(64))), &sent), Delivery::NotKept);
        // Disconnected before publish of a new file: nothing at the name.
        assert_eq!(judge_delivery(&ok("{\"version\":\"\",\"folder\":false,\"size\":0}"), &sent), Delivery::NotKept);
        // An older iPhone app that gives no digest, a refusal, a lost connection or an unreadable answer.
        assert_eq!(judge_delivery(&ok("{\"version\":\"v\",\"folder\":false}"), &sent), Delivery::Unknown);
        assert_eq!(judge_delivery(&Ok((409, b"Conflict".to_vec())), &sent), Delivery::Unknown);
        assert_eq!(judge_delivery(&Err("down".into()), &sent), Delivery::Unknown);
        assert_eq!(judge_delivery(&ok("not json"), &sent), Delivery::Unknown);
    }

    #[test]
    fn delivery_is_asked_again_while_the_iphone_may_still_be_saving() {
        let sent = "c".repeat(64);
        let answers = [
            Ok((200, b"{\"version\":\"\"}".to_vec())),
            Err("busy".to_string()),
            Ok((200, format!("{{\"version\":\"v\",\"sha256\":\"{sent}\"}}").into_bytes())),
        ];
        let mut calls = 0;
        let mut ask = || { calls += 1; answers[(calls - 1).min(2)].clone() };
        assert_eq!(confirm_delivery(&mut ask, &sent, 4, Duration::from_millis(1)), Delivery::Arrived);
        assert_eq!(calls, 3);
        let mut never = || -> Result<(u16, Vec<u8>), String> { Err("down".into()) };
        assert_eq!(confirm_delivery(&mut never, &sent, 3, Duration::from_millis(1)), Delivery::Unknown);
    }

    #[test]
    fn a_cancel_during_the_last_write_is_too_late_to_report_as_a_cancel() {
        let data = vec![3u8; (1 << 20) + 9];
        let (dir, file) = send_fixture(&data);
        let snap = snapshot_source(&file, data.len() as u64, &|| false).unwrap();
        let mut out = Vec::new();
        let mut calls = 0;
        // Cancel is pressed while the last chunk is written: every byte is already out.
        let result = stream_checked(&mut &data[..], &mut out, &snap, &|| true, &mut |_| { calls += 1; calls < 2 });
        assert_eq!(result, Ok(data.len() as u64));
        assert_eq!(out, data);
        // A cancel before the last chunk still stops the send.
        let mut out = Vec::new();
        assert_eq!(stream_checked(&mut &data[..], &mut out, &snap, &|| true, &mut |_| false), Err(SendStop::Cancelled));
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn checked_send_of_an_empty_file() {
        let (dir, file) = send_fixture(b"");
        let snap = snapshot_source(&file, 0, &|| false).unwrap();
        let mut out = Vec::new();
        assert_eq!(stream_checked(&mut &b""[..], &mut out, &snap, &|| true, &mut |_| true), Ok(0));
        assert_eq!(stream_checked(&mut &b""[..], &mut out, &snap, &|| false, &mut |_| true), Err(SendStop::Changed));
        fs::remove_dir_all(dir).unwrap();
    }

    /// Build 86: the card's steps, and what the window's status says. Without a way in there is nothing to press.
    #[test]
    fn b86_the_window_opens_and_closes_away_and_this_version_cant() {
        use crate::away::{Away, AwayError, NoWay, WayIn};
        struct Way;
        impl WayIn for Way {
            fn open(&self, _port: u16, _: &crate::away::keys::Own) -> Result<(), NoWay> { Ok(()) }
            fn close(&self) {}
        }
        let go = |away: &crate::away::SharedAway, v: serde_json::Value| {
            let r = away_route(&v, away, &Default::default());
            (r.code, serde_json::from_slice::<serde_json::Value>(&r.body).unwrap_or_default(), String::from_utf8(r.body).unwrap())
        };
        let none = Arc::new(Away::default());
        for step in ["open", "close", "port", "address", "name", "rule_made", "router_page", "dynu_page", ""] {
            assert_eq!((go(&none, serde_json::json!({ "action": step, "hours": 12 })).0, none.left()), (409, 0), "{step}");
        }
        let away = Arc::new(Away::default());
        away.use_way(Arc::new(Way));
        for v in [serde_json::json!({}), serde_json::json!([]), serde_json::json!({ "action": "always" })] { assert_eq!(go(&away, v).0, 400); }
        for hours in [serde_json::json!(null), serde_json::json!("12"), serde_json::json!(-12), serde_json::json!(8760)] {
            assert_eq!(go(&away, serde_json::json!({ "action": "open", "hours": hours })).0, 409, "{hours}");
        }
        let (code, now, _) = go(&away, serde_json::json!({ "action": "open", "hours": 168 }));
        assert_eq!((code, &now["built"], &now["open"]), (200, &serde_json::json!(true), &serde_json::json!(true)));
        assert!((604_790..=604_800).contains(&now["left"].as_u64().unwrap()));
        assert_eq!(go(&away, serde_json::json!({ "action": "port", "port": 23456 })).2, AwayError::IsOpen.message());
        assert_eq!(now["always"], serde_json::json!(false));
        go(&away, serde_json::json!({ "action": "close" }));
        let (code, now, _) = go(&away, serde_json::json!({ "action": "open", "hours": "always" }));
        assert_eq!((code, &now["open"], &now["always"]), (200, &serde_json::json!(true), &serde_json::json!(true)));
        let (_, now, _) = go(&away, serde_json::json!({ "action": "close" }));
        assert_eq!((&now["open"], &now["left"]), (&serde_json::json!(false), &serde_json::json!(0)));
        assert_eq!(go(&away, serde_json::json!({ "action": "address", "address": "100.64.1.1" })).2, AwayError::Shared.message());
        assert_eq!(go(&away, serde_json::json!({ "action": "address", "address": "203.0.113.7" })).1["address"], "203.0.113.7");
        assert_eq!(go(&away, serde_json::json!({ "action": "port", "port": 23456 })).1["port"], 23456);

        // An iPhone asks to be let in. The window is told who, and only a clear yes for this question is one.
        let phones = crate::phone_tunnel::SharedPhoneTunnels::default();
        phones.use_trust_in_memory("");
        let (pair, number, key) = ("pair-a-000000000000000000000001", "1".repeat(32), crate::away::keys::clean_public_key(&format!("04{}", "6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c2964fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5")).unwrap());
        phones.offer_pairing(pair, &crate::phone_tunnel::PhoneInfo { id: "PHONE-A".into(), name: "My phone".into(), key: Some("a".repeat(43)), ..Default::default() }).unwrap();
        phones.change_trust("approve", pair).unwrap();
        let window = || away_window(&away, &phones);
        assert!(window().get("ask").is_none());
        away.key_asked(&phones, pair, &number, &key).unwrap();
        assert_eq!((&window()["ask"]["pairing_id"], &window()["ask"]["number"], &window()["ask"]["name"]), (&serde_json::json!(pair), &serde_json::json!(number), &serde_json::json!("My phone")));
        let answer = |v: serde_json::Value| away_route(&v, &away, &phones).code;
        assert_eq!(answer(serde_json::json!({ "action": "answer", "pairing_id": pair, "number": "2".repeat(32), "yes": true })), 409, "another question");
        assert_eq!(answer(serde_json::json!({ "action": "answer", "pairing_id": pair, "number": number, "yes": "true" })), 200);
        assert!(!phones.has_away_key(pair) && window().get("ask").is_none(), "not a clear yes: no");
        away.key_asked(&phones, pair, &"3".repeat(32), &key).unwrap();
        assert_eq!(answer(serde_json::json!({ "action": "answer", "pairing_id": pair, "number": "3".repeat(32), "yes": true })), 200);
        assert!(phones.has_away_key(pair) && window().get("ask").is_none());
    }

    /// Build 86: an iPhone's question to be let in from outside ends with what the window does to it, and isn't there again after "Connect".
    #[test]
    fn b86_a_question_goes_when_the_window_ends_the_trust() {
        struct Way;
        impl crate::away::WayIn for Way {
            fn open(&self, _port: u16, _: &crate::away::keys::Own) -> Result<(), crate::away::NoWay> { Ok(()) }
            fn close(&self) {}
        }
        let (cfg, st, ui, local, _phone) = ir_fixture();
        cfg.away.use_way(Arc::new(Way));
        let (pair, other) = ("pair-a-000000000000000000000031", "pair-b-000000000000000000000031");
        for (n, one) in [pair, other].iter().enumerate() {
            let info = crate::phone_tunnel::PhoneInfo { id: format!("PHONE-{n}"), name: "Phone".into(), key: Some(format!("{n}").repeat(43)), ..Default::default() };
            cfg.phone_tunnels.offer_pairing(one, &info).unwrap();
            cfg.phone_tunnels.change_trust("approve", one).unwrap();
        }
        let addr = local.local_addr().unwrap();
        let does = |body: serde_json::Value| {
            let (c, s, u) = (cfg.clone(), st.clone(), ui.clone());
            thread::scope(|scope| {
                let task = scope.spawn(|| handle_ui_connection(local.accept().unwrap().0, c, s, Default::default(), u).unwrap());
                let (code, _) = http_call(addr, "POST", "/_nx_ui/trust", &[("Cookie", "nx_ui=test")], body.to_string().as_bytes());
                task.join().unwrap();
                code
            })
        };
        let public = crate::away::keys::clean_public_key(&format!("04{}", "ab".repeat(64))).unwrap();
        let asks = |n: &str| cfg.away.key_asked(&cfg.phone_tunnels, pair, &n.repeat(32), &public).unwrap()["state"].clone();
        let asked = || cfg.away.question(&cfg.phone_tunnels).map(|q| q.0);
        // Another word, and another iPhone, have nothing to do with it.
        assert_eq!((asks("1"), does(serde_json::json!({ "action": "deny", "pairing_id": pair, "word": "clipboard" }))), (serde_json::json!("waiting"), 200));
        does(serde_json::json!({ "action": "disconnect", "pairing_id": other }));
        assert_eq!(asked().as_deref(), Some(pair));
        does(serde_json::json!({ "action": "deny", "pairing_id": pair, "word": "away" }));
        assert_eq!(asked(), None, "not allowed");
        asks("2");
        does(serde_json::json!({ "action": "disconnect", "pairing_id": pair }));
        does(serde_json::json!({ "action": "connect", "pairing_id": pair }));
        assert_eq!(asked(), None, "disconnected, and connected again");
        assert_eq!((asks("3"), asked().as_deref()), (serde_json::json!("waiting"), Some(pair)), "it may ask again");
        does(serde_json::json!({ "action": "revoke", "pairing_id": pair }));
        assert!(!cfg.away.waits(pair), "the trust has ended");
    }

    fn check_wake_listings(addr: SocketAddr, cookie: (&str, &str), binding: &str, epoch: &str) {
        for path in ["/api/iphone/_nx_usb/photos/items?offset=0", "/api/iphone/_nx_usb/files/list?root=app_files&path=/"] {
            let (code, body) = http_call(addr, "GET", path, &[cookie, ("X-NX-Browse", binding)], b"");
            assert_eq!(code, 200);
            assert_eq!(body, epoch.as_bytes(), "the listing must carry the authenticated session epoch");
            let (stale, _) = http_call(addr, "GET", path, &[cookie, ("X-NX-Browse", "previous")], b"");
            assert_eq!(stale, 409);
        }
    }

    // Drive the same dispatch and proxy functions with real loopback sockets.
    pub(super) fn ir_fixture() -> (Arc<UsbBridgeConfig>, Arc<RwLock<UsbStatusSnapshot>>, Arc<UiSession>, TcpListener, TcpListener) {
        let local = TcpListener::bind("127.0.0.1:0").unwrap();
        let phone = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = phone.local_addr().unwrap().port();
        let cfg = Arc::new(UsbBridgeConfig {
            phone_transfers: Default::default(), transport: UsbTransport::Loopback {
                host: "127.0.0.1".into(), iphone_port: port, reverse_port: port,
            },
            local_dav_addr: local.local_addr().unwrap(), reverse_token: String::new(), hostname: "test".into(),
            shared_root: Default::default(), config_path: None,
            app_config: Arc::new(RwLock::new(AppConfig {
                shared_root: PathBuf::new(), lan_enabled: true, allow_shared_webdav: false,
                lan_port: port, ui_port: 0, lan_token: String::new(),
            })),
            lan: crate::lan::LanAddress::new("127.0.0.1:1".parse().unwrap(), false), lan_token: String::new(), lan_fingerprint: String::new(),
            lan_enabled: Arc::new(AtomicBool::new(true)), shared_password: Default::default(),
            phone_tunnels: Default::default(), away: Default::default(), cable: crate::road::CableSecret::new().unwrap(),
        });
        cfg.phone_tunnels.use_trust_in_memory("AB:CD");
        let ui = Arc::new(UiSession {
            previews: Default::default(), unlock_generation: AtomicUsize::new(0), shutdown: Default::default(),
            secret: "test".into(), port: local.local_addr().unwrap().port(),
            trust_revision: AtomicUsize::new(0),
            wifi_refresh: AtomicBool::new(false),
            wifi_wish: Mutex::new(None),
            pin: RwLock::new(Some(WindowPin {value: "fixture".into(), phone: Some("A".into()), serial: None})),
            save: Mutex::new(None), jobs: crate::pc_files::new_jobs(), book: Default::default(),
        });
        let st = Arc::new(RwLock::new(UsbStatusSnapshot {
            state: "connected".into(), device_id: Some(1), link: "usb", device_serial: Some("serial".into()),
            phone: PhoneCaps {phone_id: Some("A".into()), server_epoch: Some("one".into()), ..Default::default()},
            ..Default::default()
        }));
        ui.observe_trust(&cfg, &st);
        (cfg, st, ui, local, phone)
    }

    #[test]
    fn ir78_stale_after_admission_does_not_dial() {
        for change in ["device", "withdrawn", "credential", "wifi"] {
            let (cfg, st, ui, local, phone) = ir_fixture();
            let id = browse_id(&ui, &cfg, &st);
            assert!(!id.is_empty());
            let mut browser = TcpStream::connect(local.local_addr().unwrap()).unwrap();
            let (mut writer, _) = local.accept().unwrap();
            let mut reader = BufReader::new(writer.try_clone().unwrap());
            write!(browser, "GET /api/iphone/_nx_usb/roots HTTP/1.1\r\nHost: x\r\nX-NX-Browse: {id}\r\n\r\n").unwrap();
            let head = read_request_head(&mut reader).unwrap().unwrap();
            assert_eq!(head.header("x-nx-browse"), Some(browse_id(&ui, &cfg, &st).as_str()));
            // Change after handle_ui_connection validated the header and selected a credential.
            let mut selected = "fixture";
            match change {
                "device" => st.write().unwrap().phone.phone_id = Some("B".into()),
                "withdrawn" => *ui.pin.write().unwrap() = None,
                "credential" => selected = "obsolete",
                "wifi" => {
                    let mut route = st.write().unwrap();
                    route.link = "wifi";
                    route.device_id = None;
                    *ui.pin.write().unwrap() = None;
                }
                _ => unreachable!(),
            }
            proxy_to_iphone(&head, "/_nx_usb/roots", &mut reader, &mut writer, &cfg, &st, false, Some(selected), &ui).unwrap();
            assert!(raw_status(browser).contains(" 409 "));
            phone.set_nonblocking(true).unwrap();
            assert_eq!(phone.accept().unwrap_err().kind(), io::ErrorKind::WouldBlock, "dial before guard");
        }
    }

    fn raw_status(s: TcpStream) -> String {
        s.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let mut line = String::new();
        BufReader::new(s).read_line(&mut line).unwrap();
        line
    }

    #[test]
    fn ir78_revocation_follows_stored_pin_owner() {
        for action in ["revoke", "disconnect"] {
            for (owner, current, keep) in [("A", "B", false), ("B", "A", true), ("B", "B", true), ("A", "A", false)] {
                let (cfg, st, ui, local, _phone) = ir_fixture();
                let pair = "pair-a-000000000000000000000021";
                let a = crate::phone_tunnel::PhoneInfo {id: "A".into(), name: "Phone".into(), version: "2.0.78".into(), key: Some("k".repeat(43)), ..Default::default() };
                cfg.phone_tunnels.offer_pairing(pair, &a).unwrap();
                cfg.phone_tunnels.change_trust("approve", pair).unwrap();
                ui.pin.write().unwrap().as_mut().unwrap().phone = Some(owner.into());
                st.write().unwrap().phone.phone_id = Some(current.into());
                assert_eq!(ui.pin_for(&st.read().unwrap()).is_some(), owner == current);
                let addr = local.local_addr().unwrap();
                let u = ui.clone(); let s = st.clone();
                let task = thread::spawn(move || handle_ui_connection(local.accept().unwrap().0, cfg, s, Default::default(), u).unwrap());
                let body = serde_json::json!({"action": action, "pairing_id": pair}).to_string();
                assert_eq!(http_call(addr, "POST", "/_nx_ui/trust", &[("Cookie", "nx_ui=test")], body.as_bytes()).0, 200);
                task.join().unwrap();
                st.write().unwrap().phone.phone_id = Some(owner.into());
                assert_eq!(ui.pin_for(&st.read().unwrap()).is_some(), keep, "{action}: stored {owner}, attached {current}");
            }
        }
    }

    /// Build 84: only the window on this PC gives a word or takes it away, one at a time. The list always has the field.
    #[test]
    fn b84_the_window_allows_and_denies_one_word() {
        let (cfg, st, ui, local, _phone) = ir_fixture();
        let pair = "pair-a-000000000000000000000021";
        let a = crate::phone_tunnel::PhoneInfo {id: "A".into(), name: "Phone".into(), version: "2.0.84".into(), key: Some("k".repeat(43)), ..Default::default() };
        cfg.phone_tunnels.offer_pairing(pair, &a).unwrap();
        cfg.phone_tunnels.change_trust("approve", pair).unwrap();
        let addr = local.local_addr().unwrap();
        let ask = |method: &str, cookie: &str, body: serde_json::Value| {
            let (c, s, u) = (cfg.clone(), st.clone(), ui.clone());
            thread::scope(|scope| {
                let task = scope.spawn(|| handle_ui_connection(local.accept().unwrap().0, c, s, Default::default(), u).unwrap());
                let body = if method == "GET" { String::new() } else { body.to_string() };
                let answer = http_call(addr, method, "/_nx_ui/trust", &[("Cookie", cookie)], body.as_bytes());
                task.join().unwrap();
                (answer.0, serde_json::from_slice::<serde_json::Value>(&answer.1).unwrap_or_default())
            })
        };
        let none = serde_json::Value::Null;
        let (code, list) = ask("GET", "nx_ui=test", none.clone());
        assert_eq!((code, &list["devices"][0]["allow"]), (200, &serde_json::json!([])));
        let (code, list) = ask("POST", "nx_ui=test", serde_json::json!({"action": "allow", "pairing_id": pair, "word": "clipboard"}));
        assert_eq!((code, &list["devices"][0]["allow"]), (200, &serde_json::json!(["clipboard"])));
        // Another word, no word and an unknown action get the same answer.
        let unknown = ask("POST", "nx_ui=test", serde_json::json!({"action": "unknown", "pairing_id": pair}));
        assert_eq!(unknown.0, 409);
        for body in [
            serde_json::json!({"action": "allow", "pairing_id": pair, "word": "camera"}),
            serde_json::json!({"action": "allow", "pairing_id": pair, "word": "Away"}),
            serde_json::json!({"action": "deny", "pairing_id": pair, "word": "files"}),
            serde_json::json!({"action": "allow", "pairing_id": pair}),
        ] {
            assert_eq!(ask("POST", "nx_ui=test", body.clone()), unknown, "{body}");
        }
        // Without the window's session nothing changes.
        assert_ne!(ask("POST", "nx_ui=other", serde_json::json!({"action": "allow", "pairing_id": pair, "word": "away"})).0, 200);
        let (code, list) = ask("POST", "nx_ui=test", serde_json::json!({"action": "deny", "pairing_id": pair, "word": "clipboard"}));
        assert_eq!((code, &list["devices"][0]["allow"]), (200, &serde_json::json!([])));
    }

    /// Build 87: the question for a file that goes to the phone says size and date of both, and Replace isn't offered where the phone
    /// doesn't allow it or a folder is there. An app of Build 86 says neither level nor date.
    #[test]
    fn b87_the_question_for_the_phone_goes_by_what_the_phone_says() {
        let of = |stat: serde_json::Value| { let c = phone_clash("a.txt", "/Plans", 5, 100.0, &stat); (c.dst_size, c.dst_mtime, c.dst_is_dir, c.no_replace) };
        assert_eq!(of(serde_json::json!({ "version": "v", "folder": false, "size": 7, "mtime": 50.5, "level": "all" })), (7, 50.5, false, ""));
        assert_eq!(of(serde_json::json!({ "version": "v", "folder": false, "size": 7 })), (7, 0.0, false, ""), "an older app");
        for level in ["add", "look", "a word of a later app"] {
            assert!(of(serde_json::json!({ "version": "v", "folder": false, "size": 7, "level": level })).3.contains("stays as it is"), "{level}");
        }
        for folder in [serde_json::json!({ "version": "v", "folder": true, "level": "all" }), serde_json::json!({ "version": "v" })] {
            let (_, _, is_dir, why) = of(folder);
            assert!(is_dir && why.contains("a file can't replace it"));
        }
        let c = phone_clash("a.txt", "/Plans", 5, 100.0, &serde_json::json!({}));
        assert_eq!((c.name.as_str(), c.dest_dir.as_str(), c.src_size, c.src_mtime), ("a.txt", "/Plans", 5, 100.0));
    }

    /// Build 87: the window approves with a level, and changes the folders of a device. Without a level it is the least, and what isn't clear changes nothing.
    #[test]
    fn b87_the_window_sets_the_folders_of_a_device() {
        let (cfg, st, ui, local, _phone) = ir_fixture();
        let dir = std::env::temp_dir().join(format!("nx-window-rules-{}", crate::crypto::generate_hex_id().unwrap()));
        for d in ["shared/inside", "Plans", "secret"] { fs::create_dir_all(dir.join(d)).unwrap(); }
        let dir = fs::canonicalize(dir).unwrap();
        *cfg.shared_root.write().unwrap() = dir.join("shared");
        let addr = local.local_addr().unwrap();
        let pairs = ["pair-a-000000000000000000000031", "pair-b-000000000000000000000031", "pair-c-000000000000000000000031"];
        for (n, pair) in pairs.iter().enumerate() {
            let info = crate::phone_tunnel::PhoneInfo { id: format!("P{n}"), name: "Phone".into(), key: Some(format!("{n}").repeat(43)), ..Default::default() };
            cfg.phone_tunnels.offer_pairing(pair, &info).unwrap();
        }
        let ask = |cookie: &str, body: serde_json::Value| {
            let (c, s, u) = (cfg.clone(), st.clone(), ui.clone());
            thread::scope(|scope| {
                let task = scope.spawn(|| handle_ui_connection(local.accept().unwrap().0, c, s, Default::default(), u).unwrap());
                let answer = http_call(addr, "POST", "/_nx_ui/trust", &[("Cookie", cookie)], body.to_string().as_bytes());
                task.join().unwrap();
                (answer.0, serde_json::from_slice::<serde_json::Value>(&answer.1).unwrap_or_default())
            })
        };
        let now = |list: &serde_json::Value, pair: &str| {
            let d = list["devices"].as_array().unwrap().iter().find(|d| d["pairing_id"] == pair).unwrap().clone();
            (d["rules"]["places"].as_array().cloned().unwrap_or_default().iter().map(|p| format!("{} {}", p["name"].as_str().unwrap(), p["level"].as_str().unwrap())).collect::<Vec<_>>().join(", "), d["rules"]["outside"] == true)
        };
        let of = |action: &str, more: serde_json::Value| { let mut v = serde_json::json!({ "action": action, "pairing_id": pairs[0] }); v.as_object_mut().unwrap().extend(more.as_object().unwrap().clone()); v };
        // The answer to the question of a new device: what was chosen, or looking only.
        assert_eq!(now(&ask("nx_ui=test", of("approve", serde_json::json!({}))).1, pairs[0]), ("shared look".into(), false));
        for (pair, level, expected) in [(pairs[1], "all", "shared all"), (pairs[2], "nothing", "shared look")] {
            assert_eq!(now(&ask("nx_ui=test", serde_json::json!({ "action": "approve", "pairing_id": pair, "level": level })).1, pair).0, expected);
        }
        // A folder more, its level, the switch for outside, and away again.
        let plans = dir.join("Plans");
        let list = ask("nx_ui=test", of("place-add", serde_json::json!({ "folder": plans, "level": "look" }))).1;
        assert_eq!(now(&list, pairs[0]).0, "shared look, Plans look");
        let place = list["devices"].as_array().unwrap().iter().find(|d| d["pairing_id"] == pairs[0]).unwrap()["rules"]["places"][1].clone();
        assert_eq!((&place["there"], &place["counts"], place["path"].as_str()), (&serde_json::json!(true), &serde_json::json!("look"), Some(strip_verbatim_prefix(&plans).as_str())));
        let id = place["id"].as_str().unwrap().to_string();
        assert_eq!(now(&ask("nx_ui=test", of("place-level", serde_json::json!({ "place": id, "level": "all" }))).1, pairs[0]).0, "shared look, Plans all");
        assert!(now(&ask("nx_ui=test", of("outside", serde_json::json!({ "on": true }))).1, pairs[0]).1);
        // The others stay as they are.
        let list = ask("nx_ui=test", of("outside", serde_json::json!({ "on": false }))).1;
        assert_eq!((now(&list, pairs[0]).1, now(&list, pairs[1])), (false, ("shared all".into(), false)));
        // What can't be: said with words, and nothing changes.
        for (body, words) in [
            (of("place-add", serde_json::json!({ "folder": dir.join("shared/inside"), "level": "all" })), "already has this folder"),
            (of("place-add", serde_json::json!({ "level": "all" })), "already has this folder"),
            (of("place-add", serde_json::json!({ "folder": dir.join("nowhere"), "level": "all" })), "can't be opened"),
            (of("place-add", serde_json::json!({ "folder": dir.join("secret") })), "can't be done"),
            (of("place-level", serde_json::json!({ "place": id, "level": "more" })), "can't be done"),
            (of("outside", serde_json::json!({ "on": "yes" })), "can't be done"),
        ] {
            let (code, v) = ask("nx_ui=test", body.clone());
            assert!(code == 409 && v["error"].as_str().unwrap().contains(words), "{body}: {code} {v}");
        }
        assert_ne!(ask("nx_ui=other", of("place-level", serde_json::json!({ "place": "shared", "level": "all" }))).0, 200);
        assert_eq!(ask("nx_ui=test", serde_json::json!({ "action": "place-remove", "pairing_id": "pair-x-000000000000000000000031", "place": "shared" })).0, 409);
        let list = ask("nx_ui=test", of("place-remove", serde_json::json!({ "place": "shared" }))).1;
        assert_eq!(now(&list, pairs[0]), ("Plans all".into(), false));
        let _ = fs::remove_dir_all(&dir);
    }

    /// Build 85: the page of an iPhone asks for its details, and text goes both ways only with the word. What the iPhone
    /// says beyond the known fields, and the text itself, are nowhere but where they belong.
    #[test]
    fn b85_details_and_text_for_a_trusted_iphone() {
        let (cfg, st, ui, local, phone) = ir_fixture();
        let pair = "pair-a-000000000000000000000021";
        let key = "k".repeat(43);
        let a = crate::phone_tunnel::PhoneInfo { id: "A".into(), name: "Phone".into(), version: "2.0.85".into(), key: Some(key.clone()), system: "ios".into() };
        cfg.phone_tunnels.offer_pairing(pair, &a).unwrap();
        cfg.phone_tunnels.change_trust("approve", pair).unwrap();
        let addr = local.local_addr().unwrap();
        let ask = |method: &str, path: &str, body: serde_json::Value| {
            let (c, s, u) = (cfg.clone(), st.clone(), ui.clone());
            thread::scope(|scope| {
                let task = scope.spawn(|| handle_ui_connection(local.accept().unwrap().0, c, s, Default::default(), u).unwrap());
                let body = if method == "GET" { String::new() } else { body.to_string() };
                let answer = http_call(addr, method, path, &[("Cookie", "nx_ui=test")], body.as_bytes());
                task.join().unwrap();
                (answer.0, serde_json::from_slice::<serde_json::Value>(&answer.1).unwrap_or_default())
            })
        };
        // What the iPhone was asked, one connection each: its whole request, and the answer it gives.
        let (tx, asked) = std::sync::mpsc::channel::<String>();
        let answers = [
            (200, serde_json::json!({ "system": "ios", "model": "iPhone17,1", "os": "27.2", "app": "2.0.85", "free": 40_000_000_000u64, "total": 255_900_000_000u64,
                                      "battery": 76, "charging": true, "shares": ["photos"], "name": "Someone's iPhone" }).to_string()),
            (200, "{}".to_string()), (404, "Not Found".to_string()),
        ];
        let fake = thread::spawn(move || for (code, body) in answers {
            let (s, _) = phone.accept().unwrap();
            let mut reader = BufReader::new(s.try_clone().unwrap());
            let head = read_request_head(&mut reader).unwrap().unwrap();
            let sent = read_small_body(&mut reader, &head).unwrap();
            tx.send(format!("{} {} {:?} {:?} {}", head.method, head.path, head.header("x-nx-pin"), head.header("x-nx-item"), String::from_utf8(sent).unwrap())).unwrap();
            let mut s = s;
            write!(s, "HTTP/1.1 {code} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len()).unwrap();
        });

        note_devices(&ui, &cfg, &st);
        let none = serde_json::Value::Null;
        let d = ask("GET", "/_nx_ui/trust", none.clone()).1["devices"][0].clone();
        assert_eq!((d["title"].as_str(), d["way"].as_str(), d["cable"].as_bool(), d["wifi"].as_bool(), d["active"].as_bool()),
                   (Some("iPhone"), Some("usb"), Some(true), Some(false), Some(true)));
        assert!(d["seen"].as_u64().unwrap() > 1_700_000_000 && d["text"].is_null());

        let (code, list) = ask("POST", "/_nx_ui/trust/details", serde_json::json!({ "pairing_id": pair }));
        let d = &list["devices"][0];
        assert_eq!((code, list["details"].as_str(), d["title"].as_str(), d["shape"].as_str(), d["box_gb"].as_u64()), (200, Some("ok"), Some("iPhone 16 Pro"), Some("island"), Some(256)));
        assert_eq!((d["last"]["battery"].as_u64(), d["name"].as_str()), (Some(76), Some("Phone")), "the name is the one of the pairing");
        assert!(!list.to_string().contains("Someone"));
        assert_eq!(asked.recv().unwrap(), format!("GET /_nx_usb/device Some({key:?}) None "));

        // Text to the iPhone: not without the word, and then once with its number.
        let text = "https://example.com/private-words";
        let send = serde_json::json!({ "pairing_id": pair, "id": "0123456789abcdef", "text": text });
        assert_eq!(ask("POST", "/_nx_ui/clipboard/send", send.clone()).0, 403);
        ask("POST", "/_nx_ui/trust", serde_json::json!({ "action": "allow", "pairing_id": pair, "word": "clipboard" }));
        assert_eq!(ask("POST", "/_nx_ui/clipboard/send", send.clone()).0, 200);
        assert_eq!(asked.recv().unwrap(), format!("POST /_nx_usb/clipboard Some({key:?}) Some(\"0123456789abcdef\") {text}"));
        let old = ask("POST", "/_nx_ui/clipboard/send", send.clone());
        assert!(old.0 == 409 && old.1["error"].as_str().unwrap().starts_with("Update NewExplorer"), "{old:?}");
        assert_eq!(ask("POST", "/_nx_ui/clipboard/send", serde_json::json!({ "pairing_id": pair, "id": "0123456789abcdef", "text": " " })).0, 400);
        fake.join().unwrap();

        // Text from the iPhone: the window shows its beginning, Copy gets it whole. Build 87: it isn't new any more then, and stays in the list,
        // with the one that went the other way. Who has the window in front needs no notice of Windows, and nothing was clicked.
        let grant = cfg.phone_tunnels.share_grant(pair, &key).unwrap();
        assert!(cfg.phone_tunnels.text_from_phone(pair, &grant, "fedcba9876543210", text));
        assert_eq!(ask("GET", "/_nx_ui/trust", none.clone()).1["devices"][0]["text"]["begins"].as_str(), Some(text));
        let item = serde_json::json!({ "pairing_id": pair, "id": "fedcba9876543210" });
        assert_eq!(ask("POST", "/_nx_ui/clipboard/copy", item.clone()).1["text"].as_str(), Some(text));
        let list = |way: &str, path: &str| {
            let (code, j) = ask(way, path, none.clone());
            assert_eq!(code, 200);
            j["texts"].as_array().unwrap().iter().map(|t| (t["id"].as_str().unwrap().to_string(), t["mine"].as_bool().unwrap(), t["new"].as_bool().unwrap())).collect::<Vec<_>>()
        };
        let (theirs, mine) = ("fedcba9876543210".to_string(), "0123456789abcdef".to_string());
        assert_eq!(list("GET", "/_nx_ui/clipboard/list"), [(theirs.clone(), false, true), (mine.clone(), true, false)]);
        let first = ask("GET", "/_nx_ui/clipboard/list", none.clone()).1["texts"][0].clone();
        assert_eq!((first["name"].as_str(), first["pairing_id"].as_str(), first["begins"].as_str(), first["ago"].as_u64()), (Some("Phone"), Some(pair), Some(text), Some(0)));
        assert_eq!(ask("POST", "/_nx_ui/clipboard/taken", item.clone()).0, 200);
        assert!(ask("GET", "/_nx_ui/trust", none.clone()).1["devices"][0]["text"].is_null());
        assert_eq!(ask("POST", "/_nx_ui/clipboard/copy", item.clone()).1["text"].as_str(), Some(text), "it can be copied again");
        assert!(cfg.phone_tunnels.text_from_phone(pair, &grant, "eeeeeeeeeeeeeeee", text));
        // Build 87: two that nobody has seen. After Copy of the newest one the older one doesn't come into the bar, and the sign stays.
        assert!(cfg.phone_tunnels.text_from_phone(pair, &grant, "ffffffffffffffff", "the newest"));
        let device = || ask("GET", "/_nx_ui/trust", none.clone()).1["devices"][0].clone();
        assert_eq!((device()["text"]["begins"].as_str(), device()["new_texts"].as_u64()), (Some("the newest"), Some(2)));
        assert_eq!(ask("POST", "/_nx_ui/clipboard/taken", serde_json::json!({ "pairing_id": pair, "id": "ffffffffffffffff" })).0, 200);
        assert_eq!((device()["text"].is_null(), device()["new_texts"].as_u64()), (true, Some(1)));
        assert_eq!(list("POST", "/_nx_ui/clipboard/seen").iter().filter(|t| t.2).count(), 0, "the window has shown them");
        assert_eq!(list("GET", "/_nx_ui/clipboard/list").len(), 4);
        assert_eq!(list("POST", "/_nx_ui/clipboard/clear"), []);
        assert_eq!(ask("POST", "/_nx_ui/clipboard/copy", item).0, 410);
        assert_eq!(ask("GET", "/_nx_ui/status", none.clone()).1["show_texts"].as_bool(), Some(false));
        // Without the word nothing stays, in neither direction.
        assert!(cfg.phone_tunnels.text_from_phone(pair, &grant, "aaaaaaaaaaaaaaaa", text));
        cfg.phone_tunnels.text_to_phone(pair, "0123456789abcdef", text);
        assert_eq!(list("GET", "/_nx_ui/clipboard/list").len(), 2);
        ask("POST", "/_nx_ui/trust", serde_json::json!({ "action": "deny", "pairing_id": pair, "word": "clipboard" }));
        assert!(cfg.phone_tunnels.text_waiting("A").is_none());
        cfg.phone_tunnels.text_to_phone(pair, "9999999999999999", text);
        assert!(cfg.phone_tunnels.texts().is_empty());
        assert!(!cfg.phone_tunnels.text_from_phone(pair, &grant, "cccccccccccccccc", text), "nor does a new one come in");
        // Nor does it after a Disconnect.
        ask("POST", "/_nx_ui/trust", serde_json::json!({ "action": "allow", "pairing_id": pair, "word": "clipboard" }));
        assert!(cfg.phone_tunnels.text_from_phone(pair, &grant, "bbbbbbbbbbbbbbbb", text));
        cfg.phone_tunnels.change_trust("disconnect", pair).unwrap();
        assert!(cfg.phone_tunnels.text_waiting("A").is_none());
        cfg.phone_tunnels.change_trust("connect", pair).unwrap();
        // The iPhone has ended the trust and turns the key of this PC down: its text goes too, and nothing in the window speaks of it.
        assert!(cfg.phone_tunnels.text_from_phone(pair, &grant, "dddddddddddddddd", text));
        assert_eq!(ask("GET", "/_nx_ui/trust", none.clone()).1["devices"][0]["text"]["begins"].as_str(), Some(text));
        cfg.phone_tunnels.key_turned_down(&key);
        assert!(cfg.phone_tunnels.text_waiting("A").is_none());
        let d = ask("GET", "/_nx_ui/trust", none.clone()).1["devices"][0].clone();
        assert_eq!((d["state"].as_str(), d["text"].is_null()), (Some("revoked"), true));
        // Its page stays, and its details can't be asked for any more.
        assert_eq!(ask("POST", "/_nx_ui/trust/details", serde_json::json!({ "pairing_id": pair })).1["details"].as_str(), Some("not_here"));
        assert!(!crate::nxlog::rows().unwrap_or_default().join("\n").contains("private-words"), "never in the log");
    }

    fn phone_port(cfg: &UsbBridgeConfig) -> std::net::SocketAddr {
        match &cfg.transport {
            UsbTransport::Loopback { iphone_port, .. } => std::net::SocketAddr::from(([127, 0, 0, 1], *iphone_port)),
            _ => unreachable!(),
        }
    }

    /// An iPhone in the same Wi-Fi: it keeps two connections here and joins each one that is asked for to its own server, while `on`.
    fn wifi_links(cfg: &Arc<UsbBridgeConfig>, app: std::net::SocketAddr, phone: &crate::phone_tunnel::PhoneInfo, on: &Arc<AtomicBool>) -> Vec<thread::JoinHandle<()>> {
        (0..2).map(|_| {
            let (cfg, phone, on) = (cfg.clone(), phone.clone(), on.clone());
            thread::spawn(move || while on.load(Ordering::Acquire) {
                let door = TcpListener::bind("127.0.0.1:0").unwrap();
                let mut mine = TcpStream::connect(door.local_addr().unwrap()).unwrap();
                let theirs = door.accept().unwrap().0;
                let parked = { let (c, p) = (cfg.clone(), phone.clone()); thread::spawn(move || crate::phone_tunnel::park(crate::tls::Conn::Plain(theirs), &c.phone_tunnels, &p)) };
                mine.set_read_timeout(Some(Duration::from_millis(50))).unwrap();
                let mut byte = [0u8; 1];
                let asked = loop {
                    match mine.read(&mut byte) {
                        Ok(n) => break n == 1 && byte[0] == b'G',
                        Err(_) if on.load(Ordering::Acquire) => continue,
                        Err(_) => break false,
                    }
                };
                if asked {
                    mine.set_read_timeout(None).unwrap();
                    let up = TcpStream::connect(app).unwrap();
                    mine.write_all(b"K").unwrap();
                    let (mut from, mut to) = (mine.try_clone().unwrap(), up.try_clone().unwrap());
                    let there = thread::spawn(move || { let _ = std::io::copy(&mut from, &mut to); let _ = to.shutdown(std::net::Shutdown::Write); });
                    let (mut from, mut to) = (up, mine.try_clone().unwrap());
                    let _ = std::io::copy(&mut from, &mut to);
                    let _ = mine.shutdown(std::net::Shutdown::Both);
                    let _ = there.join();
                } else {
                    let _ = mine.shutdown(std::net::Shutdown::Both);
                }
                drop(mine);
                let _ = parked.join();
            })
        }).collect()
    }

    /// Build 85: a tap on Wi-Fi with the cable in. It stays until the cable is chosen, or Wi-Fi goes, and the cable is
    /// known all the time. When Wi-Fi isn't there the tap changes nothing.
    #[test]
    fn b85_wifi_stays_chosen_while_the_cable_is_in() {
        let (cfg, st, ui, local, phone) = ir_fixture();
        let a = crate::phone_tunnel::PhoneInfo { id: "A".into(), name: "Phone".into(), version: "2.0.85".into(), key: Some("k".repeat(43)), ..Default::default() };
        let addr = local.local_addr().unwrap();
        // The app on the cable answers each ping.
        thread::spawn(move || while let Ok((mut s, _)) = phone.accept() {
            let _ = read_request_head(&mut BufReader::new(s.try_clone().unwrap()));
            let _ = write_resp(&mut s, 200, "OK", "application/json", br#"{"version":"2.0.85","phone_id":"A","server_epoch":"one"}"#, &[]);
        });
        let app = phone_port(&cfg);
        let stop = Arc::new(AtomicBool::new(false));
        let watcher = { let (c, s, x, u) = (cfg.clone(), st.clone(), stop.clone(), ui.clone()); thread::spawn(move || usb_watcher_loop(c, s, x, u)) };
        let way = |want: &str| {
            let (c, s, u) = (cfg.clone(), st.clone(), ui.clone());
            thread::scope(|scope| {
                scope.spawn(|| handle_ui_connection(local.accept().unwrap().0, c, s, Default::default(), u).unwrap());
                http_call(addr, "POST", "/_nx_ui/way", &[("Cookie", "nx_ui=test")], serde_json::json!({ "way": want }).to_string().as_bytes()).0
            })
        };
        let wait = |link: &str| (0..100).any(|_| { thread::sleep(Duration::from_millis(50)); st.read().unwrap().link == link });
        assert!(wait("usb"));
        assert_eq!(way("wifi"), 409, "not here over Wi-Fi");
        // It was here a moment ago, and Wi-Fi has just gone: nothing answers, so the cable stays.
        cfg.phone_tunnels.seen_for_tests(&a, true);
        assert_eq!(way("wifi"), 409, "nothing answered over Wi-Fi");
        thread::sleep(Duration::from_millis(400));
        assert_eq!(st.read().unwrap().link, "usb");
        let on = Arc::new(AtomicBool::new(true));
        let links = wifi_links(&cfg, app, &a, &on);
        assert_eq!(way("wifi"), 200);
        assert!(wait("wifi"));
        thread::sleep(Duration::from_millis(400));
        let now = st.read().unwrap().clone();
        assert_eq!((now.link, now.cable_too, now.device_id, phone_on_cable(&now).as_deref()), ("wifi", true, Some(1), Some("A")), "it doesn't go back by itself");
        assert_eq!(way("usb"), 200);
        assert!(wait("usb"));
        assert_eq!(way("wifi"), 200);
        assert!(wait("wifi"));
        // Wi-Fi goes: the cable is used again within a few seconds, and stays in use when Wi-Fi comes back.
        on.store(false, Ordering::Release);
        for one in links { one.join().unwrap(); }
        assert!(wait("usb"));
        on.store(true, Ordering::Release);
        let links = wifi_links(&cfg, app, &a, &on);
        thread::sleep(Duration::from_millis(400));
        assert!(cfg.phone_tunnels.has_tunnel("A"));
        assert_eq!(st.read().unwrap().link, "usb");
        on.store(false, Ordering::Release);
        for one in links { one.join().unwrap(); }
        stop.store(true, Ordering::Release);
        watcher.join().unwrap();
    }

    #[test]
    fn ir78_coalesces_wifi_refresh_without_losing_the_last_request() {
        let pending = AtomicBool::new(false);
        let mut last = None;
        let now = Instant::now();
        assert!(!take_wifi_refresh(&pending, &mut last, now));
        for _ in 0..20 { pending.store(true, Ordering::Release); }
        assert!(take_wifi_refresh(&pending, &mut last, now));
        pending.store(true, Ordering::Release);
        assert!(!take_wifi_refresh(&pending, &mut last, now + Duration::from_secs(1)));
        assert!(take_wifi_refresh(&pending, &mut last, now + Duration::from_secs(2)));
        assert!(!take_wifi_refresh(&pending, &mut last, now + Duration::from_secs(5)));
    }

    #[test]
    fn ir78_disconnect_retires_key_only_browse_session() {
        let (cfg, st, ui, _local, _phone) = ir_fixture();
        *ui.pin.write().unwrap() = None;
        let pair = "pair-a-000000000000000000000021";
        let a = crate::phone_tunnel::PhoneInfo {
            id: "A".into(), name: "Phone".into(), version: "2.0.78".into(), key: Some("k".repeat(43)), ..Default::default()
        };
        cfg.phone_tunnels.offer_pairing(pair, &a).unwrap();
        cfg.phone_tunnels.change_trust("approve", pair).unwrap();
        let original = browse_id(&ui, &cfg, &st);
        assert!(!original.is_empty());
        cfg.phone_tunnels.change_trust("disconnect", pair).unwrap();
        assert!(browse_id(&ui, &cfg, &st).is_empty());
        cfg.phone_tunnels.change_trust("connect", pair).unwrap();
        let fresh = browse_id(&ui, &cfg, &st);
        assert!(!fresh.is_empty() && fresh != original, "old listing session revived");
    }

    #[test]
    fn ir78_phone_withdrawal_clears_only_its_own_pin() {
        for owner in ["A", "B"] {
            let (cfg, st, ui, _local, _phone) = ir_fixture();
            let pair = "pair-a-000000000000000000000021";
            let a = crate::phone_tunnel::PhoneInfo {
                id: "A".into(), name: "Phone".into(), version: "2.0.78".into(), key: Some("k".repeat(43)), ..Default::default()
            };
            cfg.phone_tunnels.offer_pairing(pair, &a).unwrap();
            cfg.phone_tunnels.change_trust("approve", pair).unwrap();
            ui.pin.write().unwrap().as_mut().unwrap().phone = Some(owner.into());
            cfg.phone_tunnels.set_usb_unlocked(Some(owner.into()));
            st.write().unwrap().phone.phone_id = Some("B".into());
            assert!(!cfg.phone_tunnels.phone_revoked(pair, &"x".repeat(43)));
            assert!(ui.pin.read().unwrap().is_some());
            assert!(cfg.phone_tunnels.phone_revoked(pair, a.key.as_ref().unwrap()));
            assert_eq!(ui.pin.read().unwrap().is_some(), owner == "B");
            assert_eq!(cfg.phone_tunnels.usb_unlocked_phone().is_some(), owner == "B");
        }
    }

    #[test]
    fn ir78_cookie_failure_has_an_explicit_marker() {
        for local_host in [true, false] {
            let (cfg, st, ui, local, _phone) = ir_fixture();
            let addr = local.local_addr().unwrap();
            let task = thread::spawn(move || handle_ui_connection(local.accept().unwrap().0, cfg, st, Default::default(), ui).unwrap());
            let host = if local_host { addr.to_string() } else { "other.invalid".into() };
            let answer = raw_ui_get(addr, &host, "/_nx_ui/status");
            task.join().unwrap();
            assert!(answer.starts_with("HTTP/1.1 403"));
            assert_eq!(answer.contains("X-NX-UI-Session: expired"), local_host);
        }
    }

    #[test]
    fn ir78_withdrawal_wins_over_late_pin_success() {
        let (cfg, st, ui, local, phone) = ir_fixture();
        let pair = "pair-a-000000000000000000000021";
        let a = crate::phone_tunnel::PhoneInfo {
            id: "A".into(), name: "Phone".into(), version: "2.0.78".into(), key: Some("k".repeat(43)), ..Default::default()
        };
        cfg.phone_tunnels.offer_pairing(pair, &a).unwrap();
        cfg.phone_tunnels.change_trust("approve", pair).unwrap();
        let addr = local.local_addr().unwrap();
        let owner = ui.clone();
        let rules = cfg.clone();
        let task = thread::spawn(move || handle_ui_connection(local.accept().unwrap().0, rules, st, Default::default(), owner).unwrap());
        let browser = thread::spawn(move || http_call(addr, "POST", "/_nx_ui/pin", &[("Cookie", "nx_ui=test")], br#"{"pin":"fixture"}"#));
        phone.set_nonblocking(true).unwrap();
        let end = Instant::now() + Duration::from_secs(5);
        let mut stream = loop {
            match phone.accept() {
                Ok((socket, _)) => break socket,
                Err(e) if e.kind() == io::ErrorKind::WouldBlock && Instant::now() < end => thread::sleep(Duration::from_millis(10)),
                Err(e) => panic!("expected PIN verification request: {:?}", e.kind()),
            }
        };
        stream.set_nonblocking(false).unwrap();
        stream.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let request = read_request_head(&mut BufReader::new(&stream)).unwrap().unwrap();
        assert_eq!(request.path, "/_nx_usb/roots");
        cfg.phone_tunnels.change_trust("disconnect", pair).unwrap();
        write_resp(&mut stream, 200, "OK", "application/json", b"{}", &[]).unwrap();
        assert_eq!(browser.join().unwrap().0, 409);
        task.join().unwrap();
        assert!(ui.pin.read().unwrap().is_none());
        assert!(cfg.phone_tunnels.usb_unlocked_phone().is_none());
    }

    fn http_call(
        addr: SocketAddr,
        method: &str,
        target: &str,
        headers: &[(&str, &str)],
        body: &[u8],
    ) -> (u16, Vec<u8>) {
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let mut req = format!("{method} {target} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n");
        for (k, v) in headers {
            req.push_str(&format!("{k}: {v}\r\n"));
        }
        if !body.is_empty() || matches!(method, "POST" | "PUT") {
            req.push_str(&format!("Content-Length: {}\r\n", body.len()));
        }
        req.push_str("\r\n");
        s.write_all(req.as_bytes()).unwrap();
        if !body.is_empty() {
            s.write_all(body).unwrap();
        }
        s.flush().unwrap();
        let mut raw = Vec::new();
        s.read_to_end(&mut raw).unwrap();
        let sep = raw.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
        let hdr_str = String::from_utf8_lossy(&raw[..sep]);
        let code = hdr_str
            .lines()
            .next()
            .unwrap()
            .split_whitespace()
            .nth(1)
            .unwrap()
            .parse::<u16>()
            .unwrap();
        let body_raw = &raw[sep + 4..];
        if hdr_str.to_ascii_lowercase().contains("transfer-encoding: chunked") {
            let mut decoded = Vec::new();
            let mut cursor = body_raw;
            while let Some(pos) = cursor.windows(2).position(|w| w == b"\r\n") {
                let len_str = String::from_utf8_lossy(&cursor[..pos]);
                let sz = usize::from_str_radix(len_str.trim(), 16).unwrap_or(0);
                cursor = &cursor[pos + 2..];
                if sz == 0 {
                    break;
                }
                decoded.extend_from_slice(&cursor[..sz]);
                cursor = &cursor[sz + 2..];
            }
            (code, decoded)
        } else {
            (code, body_raw.to_vec())
        }
    }

    /// GET with an explicit Host header; returns the raw response head and body as text.
    fn raw_ui_get(addr: SocketAddr, host: &str, target: &str) -> String {
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        let req = format!("GET {target} HTTP/1.1\r\nHost: {host}\r\nConnection: close\r\n\r\n");
        s.write_all(req.as_bytes()).unwrap();
        let mut raw = Vec::new();
        s.read_to_end(&mut raw).unwrap();
        String::from_utf8_lossy(&raw).to_string()
    }

    #[test]
    fn b85_the_status_and_the_qr_code_follow_the_address() {
        let now: Arc<Mutex<Option<std::net::IpAddr>>> = Default::default();
        let config = || {
            let (cfg, ..) = ir_fixture();
            let mut cfg = Arc::into_inner(cfg).unwrap();
            let seen = now.clone();
            cfg.lan = crate::lan::LanAddress::looking("0.0.0.0:8443".parse().unwrap(), true, move || *seen.lock().unwrap());
            cfg.lan_token = "TOKEN".into();
            cfg.lan_fingerprint = "AB:CD".into();
            cfg
        };
        let read = config();
        let bridge = UsbBridge::start("127.0.0.1:0", config()).unwrap();
        let ui = bridge.ui_addr();
        let page = raw_ui_get(ui, &format!("127.0.0.1:{}", ui.port()), "/app/");
        let cookie = page.lines().find_map(|l| l.strip_prefix("Set-Cookie: ")).map(|v| v.split(';').next().unwrap().to_string()).unwrap();
        let session = ("Cookie", cookie.as_str());
        let shown = || {
            let (code, body) = http_call(ui, "GET", "/_nx_ui/status", &[session], b"");
            assert_eq!(code, 200);
            let status: serde_json::Value = serde_json::from_slice(&body).unwrap();
            (status["lan_url"].as_str().unwrap().to_string(), http_call(ui, "GET", "/_nx_ui/pair-qr", &[session], b""))
        };

        // The Companion starts before the Wi-Fi is there: no address and no code, instead of 127.0.0.1.
        let (url, (code, _)) = shown();
        assert_eq!((url.as_str(), code), ("", 404));
        assert_eq!(pairing_link(&read), None);
        // The Wi-Fi comes, and later the PC goes to another one. The Companion runs on all the time.
        let mut codes = Vec::new();
        for ip in ["192.0.2.10", "198.51.100.7", "192.0.2.10"] {
            *now.lock().unwrap() = ip.parse().ok();
            let (url, (code, svg)) = shown();
            assert_eq!((url, code), (format!("https://{ip}:8443"), 200));
            let link = pairing_link(&read).unwrap();
            assert!(link.contains(&format!("url={}&", encode_query_component(&format!("https://{ip}:8443")))), "{link}");
            codes.push(svg);
        }
        assert_ne!(codes[0], codes[1], "the code still holds the old address");
        assert_eq!(codes[0], codes[2]);
    }

    #[test]
    fn usb_bridge_proxy_save_to_pc_zip_and_reverse_tunnel_work_end_to_end() {
        let dir = std::env::temp_dir().join(format!("nx-usb-test-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("pc-file.txt"), b"Hello from Windows PC over USB!").unwrap();

        // 1. Start local Companion WebDAV server.
        let shared_root = Arc::new(RwLock::new(dir.clone()));
        let bridge_root = shared_root.clone();
        let phone_transfers: SharedPhoneTransfers = Default::default();
        let phone_tunnels = crate::phone_tunnel::PhoneTunnels::new();
        let cable = crate::road::CableSecret::new().unwrap();
        let dav_cfg = ServerConfig {
            phone_transfers: phone_transfers.clone(),
            root: shared_root.clone(),
            hostname: "TEST-WIN-PC".to_string(),
            auth: AuthMode::Token("REVTOK".to_string()),
            fast_extensions: true,
            max_streams: 4,
            lan_enabled: Arc::new(AtomicBool::new(true)),
            thumbnails: false,
            self_update: None,
            tls: None,
            phone_tunnels: phone_tunnels.clone(),
            away: Default::default(),
            peer_id: String::new(),
            previews: None,
            shared_password: Arc::new(AtomicBool::new(true)),
            gate: crate::server::Gate::Open,
            cable: Some(cable.clone()),
            road: Default::default(),
            visit: None, reach: Default::default(), shared: None,
        };
        let dav_srv = CompanionServer::bind("127.0.0.1:0", dav_cfg).unwrap();
        let dav_addr = dav_srv.local_addr();
        let dav_stop = dav_srv.shutdown_handle();
        thread::spawn(move || {
            let _ = dav_srv.serve();
        });

        // 2. Start a mock iPhone USB HTTP server on an ephemeral loopback port.
        let mock_iphone_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let mock_iphone_port = mock_iphone_listener.local_addr().unwrap().port();
        let mock_stop = Arc::new(AtomicBool::new(false));
        let mock_stop_c = mock_stop.clone();
        let sample_payload: Vec<u8> = (0..131_072).map(|i| (i % 251) as u8).collect();
        let sample_payload_c = sample_payload.clone();
        let downloads = Arc::new(AtomicUsize::new(0));
        let downloads_c = downloads.clone();
        let changed = Arc::new(AtomicBool::new(false));
        let changed_c = changed.clone();
        let switched = Arc::new(AtomicBool::new(false));
        let switched_c = switched.clone();
        let epoch = Arc::new(AtomicUsize::new(1));
        let release = Arc::new(AtomicUsize::new(1));
        let asleep = Arc::new(AtomicBool::new(false));
        let asleep_c = asleep.clone();
        let epoch_c = epoch.clone();
        let release_c = release.clone();
        thread::spawn(move || {
            let _ = mock_iphone_listener.set_nonblocking(true);
            while !mock_stop_c.load(Ordering::Relaxed) {
                match mock_iphone_listener.accept() {
                    Ok((mut s, _)) => {
                        let _ = s.set_nonblocking(false);
                        let payload = sample_payload_c.clone();
                        let downloads = downloads_c.clone();
                        let changed = changed_c.clone();
                        let switched = switched_c.clone();
                        let asleep = asleep_c.clone();
                        let epoch = epoch_c.clone();
                        let release = release_c.clone();
                        thread::spawn(move || {
                            let mut reader = BufReader::new(s.try_clone().unwrap());
                            let Ok(Some(head)) = read_request_head(&mut reader) else {
                                return;
                            };
                            let _ = read_small_body(&mut reader, &head);
                            if asleep.load(Ordering::Acquire) { return; }
                            if head.path == "/_nx_usb/ping" {
                                let _ = write_resp(
                                    &mut s,
                                    200,
                                    "OK",
                                    "application/json",
                                    if switched.load(Ordering::SeqCst) {
                                        br#"{"app":"NewExplorer","version":"1.0.39","phone_id":"PHONE-B","requires_pin":true}"#
                                    } else {
                                        match epoch.load(Ordering::SeqCst) {
                                            1 => br#"{"app":"NewExplorer","phone_id":"PHONE-77","version":"1.0.39","server_epoch":"e1"}"#,
                                            2 => br#"{"app":"NewExplorer","phone_id":"PHONE-77","version":"1.0.39","server_epoch":"e2"}"#,
                                            _ => br#"{"app":"NewExplorer","phone_id":"PHONE-77","version":"1.0.39","server_epoch":"e3"}"#,
                                        }
                                    },
                                    &[],
                                );
                            } else if head.header("x-nx-pin") != Some("654321")
                                && head.header("authorization") != Some("Basic dXNlcjo2NTQzMjE=")
                            {
                                let _ = write_resp(&mut s, 401, "Unauthorized", "text/plain", b"Bad PIN", &[]);
                            } else if matches!(head.path.as_str(), "/_nx_usb/photos/items" | "/_nx_usb/files/list") {
                                let epoch = head.query.get("server_epoch").map(String::as_str).unwrap_or("");
                                let _ = write_resp(&mut s, 200, "OK", "text/plain", epoch.as_bytes(), &[]);
                            } else if head.path.starts_with("/dav") {
                                // Echo the link prefix the Companion asked for.
                                let base = head.header("x-nx-dav-base").unwrap_or("").to_string();
                                let _ = write_resp(&mut s, 207, "Multi-Status", "application/xml", base.as_bytes(), &[]);
                            } else if head.path == "/_nx_usb/files/check" {
                                let tag = if changed.load(Ordering::SeqCst) { "b" } else { "a" }.repeat(32);
                                if head.query.get("scope").is_some_and(|s| *s != "c".repeat(32)) {
                                    let _ = write_resp(&mut s, 409, "Conflict", "text/plain", b"", &[]);
                                } else {
                                    let body = serde_json::json!({"version":tag, "folder":false, "size":3}).to_string();
                                    let _ = write_resp(&mut s, 200, "OK", "application/json", body.as_bytes(), &[]);
                                }
                            } else if head.path == "/_nx_usb/files/download" && head.query.get("path").is_some_and(|p| p == "/same.txt") {
                                downloads.fetch_add(1, Ordering::SeqCst);
                                let alt = head.query.get("root").is_some_and(|r| r == "other");
                                let body = if changed.load(Ordering::SeqCst) { b"new" } else if alt { b"two" } else { b"one" };
                                let version = if changed.load(Ordering::SeqCst) { "b" } else { "a" }.repeat(32);
                                let _ = write_resp(&mut s, 200, "OK", "text/plain", body, &[("X-NX-Version", &version)]);
                            } else if head.path == "/_nx_usb/files/download" && head.query.get("path").is_some_and(|p| p == "/epoch.bin") {
                                let generation = epoch.fetch_add(1, Ordering::SeqCst) + 1;
                                for _ in 0..500 {
                                    if release.load(Ordering::SeqCst) >= generation { break; }
                                    thread::sleep(Duration::from_millis(10));
                                }
                                let _ = write_resp(&mut s, 200, "OK", "application/octet-stream", &payload, &[]);
                            } else if head.path == "/_nx_usb/files/download" && head.query.get("path").is_some_and(|p| p == "/changed.png" || p == "/missing.png") {
                                let code = if head.query["path"] == "/changed.png" { 409 } else { 404 };
                                let _ = write_resp(&mut s, code, "Error", "text/plain", b"", &[]);
                            } else if head.path == "/_nx_usb/files/download" {
                                let _ = write_resp(
                                    &mut s,
                                    200,
                                    "application/octet-stream",
                                    "application/octet-stream",
                                    &payload,
                                    &[],
                                );
                            } else {
                                let _ = write_resp(&mut s, 200, "OK", "application/json", b"{\"ok\":true}", &[]);
                            }
                        });
                    }
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(10));
                    }
                    Err(_) => break,
                }
            }
        });

        // 3. Start a mock iPhone reverse-tunnel listener on an ephemeral loopback port.
        let mock_rev_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let mock_rev_port = mock_rev_listener.local_addr().unwrap().port();

        // 4. Launch UsbBridge pointing at both loopback ports!
        let lan_switch = Arc::new(AtomicBool::new(true));
        let app_cfg = Arc::new(RwLock::new(AppConfig {
            shared_root: dir.clone(),
            lan_enabled: true,
            allow_shared_webdav: false,
            lan_port: dav_addr.port(),
            ui_port: 0,
            lan_token: "REVTOK".to_string(),
        }));
        let bridge = UsbBridge::start(
            "127.0.0.1:0",
            UsbBridgeConfig {
                phone_transfers,
                transport: UsbTransport::Loopback {
                    host: "127.0.0.1".to_string(),
                    iphone_port: mock_iphone_port,
                    reverse_port: mock_rev_port,
                },
                local_dav_addr: dav_addr,
                reverse_token: "REVTOK".to_string(),
                hostname: "TEST-WIN-PC".to_string(),
                shared_root,
                config_path: None,
                app_config: app_cfg,
                lan: crate::lan::LanAddress::new(dav_addr, false),
                lan_token: "REVTOK".to_string(),
                lan_fingerprint: String::new(),
                lan_enabled: lan_switch.clone(),
                shared_password: Arc::new(AtomicBool::new(true)),
                phone_tunnels: phone_tunnels.clone(),
                away: Default::default(),
                cable: cable.clone(),
            },
        )
        .unwrap();
        let ui_addr = bridge.ui_addr();

        // Wait until watcher detects the mock iPhone as connected.
        for _ in 0..40 {
            if bridge.status_snapshot().state == "connected" {
                break;
            }
            thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(bridge.status_snapshot().state, "connected");

        // Verify reverse tunnel accepts a standby connection, sends greeting, and proxies Companion!
        let (mut rev_conn, _) = mock_rev_listener.accept().unwrap();
        rev_conn.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut greet_reader = BufReader::new(rev_conn.try_clone().unwrap());
        let mut greeting = String::new();
        greet_reader.read_line(&mut greeting).unwrap();
        assert!(greeting.starts_with("NX-REV 2 "));
        // B76-03: password, then no certificate and no cable session in this test.
        assert!(greeting.trim_end().ends_with(" REVTOK - -"));

        // Trigger the reverse tunnel (0x01) and fetch /pc-file.txt over the spliced reverse pipe!
        rev_conn.write_all(&[0x01]).unwrap();
        rev_conn
            .write_all(b"GET /pc-file.txt HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer REVTOK\r\nConnection: close\r\n\r\n")
            .unwrap();
        rev_conn.flush().unwrap();
        let mut rev_resp = Vec::new();
        greet_reader.read_to_end(&mut rev_resp).unwrap();
        let rev_text = String::from_utf8_lossy(&rev_resp);
        assert!(rev_text.contains("200 OK"));
        assert!(rev_text.ends_with("Hello from Windows PC over USB!"));

        // Verify reverse tunnel handles keep-alive rotation cleanly (half-close without RST) across
        // 32 requests and immediately replenishes a fresh standby connection for request #33.
        let (mut rev_conn2, _) = mock_rev_listener.accept().unwrap();
        rev_conn2.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut reader2 = BufReader::new(rev_conn2.try_clone().unwrap());
        let mut g2 = String::new();
        reader2.read_line(&mut g2).unwrap();
        assert!(g2.starts_with("NX-REV 2 "));
        rev_conn2.write_all(&[0x01]).unwrap();
        for i in 1..=crate::server::MAX_KEEPALIVE_REQUESTS {
            rev_conn2
                .write_all(b"GET /pc-file.txt HTTP/1.1\r\nHost: 127.0.0.1\r\nAuthorization: Bearer REVTOK\r\nConnection: keep-alive\r\n\r\n")
                .unwrap();
            rev_conn2.flush().unwrap();
            let mut cl = 0usize;
            let mut saw_close = false;
            loop {
                let mut line = String::new();
                let n = reader2.read_line(&mut line).unwrap();
                assert!(n > 0, "Unexpected EOF over reverse tunnel on request {i}");
                if line == "\r\n" || line == "\n" {
                    break;
                }
                let lower = line.to_ascii_lowercase();
                if let Some(v) = lower.strip_prefix("content-length:") {
                    cl = v.trim().parse().unwrap();
                }
                if lower.starts_with("connection:") && lower.contains("close") {
                    saw_close = true;
                }
            }
            let mut body = vec![0u8; cl];
            reader2.read_exact(&mut body).unwrap();
            assert_eq!(body, b"Hello from Windows PC over USB!");
            if i == crate::server::MAX_KEEPALIVE_REQUESTS {
                assert!(saw_close, "Expected Connection: close on rotated reverse tunnel request {i}");
            }
        }
        let mut eof_probe = [0u8; 1];
        assert_eq!(reader2.read(&mut eof_probe).unwrap(), 0);

        // The dashboard only works for its own pages: no cookie, a foreign host name or another
        // website's origin are refused before anything happens.
        // Build 80: the old page's address leads to the window, and the window sets the cookie.
        let root = raw_ui_get(ui_addr, &format!("127.0.0.1:{}", ui_addr.port()), "/");
        assert!(root.starts_with("HTTP/1.1 302"), "{root}");
        assert!(root.contains("Location: /app/") && root.contains("Cache-Control: no-store"), "{root}");
        assert!(!root.contains("Set-Cookie: "), "only the window sets the cookie");
        let page = raw_ui_get(ui_addr, &format!("127.0.0.1:{}", ui_addr.port()), "/app/");
        assert!(page.starts_with("HTTP/1.1 200"));
        let cookie = page
            .lines()
            .find_map(|l| l.strip_prefix("Set-Cookie: "))
            .map(|v| v.split(';').next().unwrap().to_string())
            .expect("dashboard sets its session cookie");
        assert!(page.contains("HttpOnly") && page.contains("SameSite=Strict"));
        let session = ("Cookie", cookie.as_str());
        let (code, _) = http_call(ui_addr, "GET", "/_nx_ui/status", &[], b"");
        assert_eq!(code, 403, "status (which holds the LAN token) needs the dashboard cookie");
        // The build 55 window: its page sets the same cookie, and This PC, jobs and settings need it.
        let app = raw_ui_get(ui_addr, &format!("127.0.0.1:{}", ui_addr.port()), "/app/");
        assert!(app.starts_with("HTTP/1.1 200") && app.contains("Set-Cookie: ") && app.contains("Content-Security-Policy"));
        for target in ["/_nx_ui/pc/roots", "/_nx_ui/jobs", "/_nx_ui/ui-settings"] {
            let (code, _) = http_call(ui_addr, "GET", target, &[], b"");
            assert_eq!(code, 403, "{target} needs the cookie");
            let (code, _) = http_call(ui_addr, "GET", target, &[session], b"");
            assert_eq!(code, 200, "{target} works with the cookie");
        }
        let (code, _) = http_call(ui_addr, "GET", "/_nx_ui/pc/roots", &[session, ("Origin", "https://evil.example")], b"");
        assert_eq!(code, 403);
        // The WebDAV server stores the canonical root (/private/var on macOS, \\?\C:\ on Windows), so compare
        // with what it holds before the attempt.
        let root_before = bridge_root.read().unwrap().clone();
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/config", &[("Content-Type", "text/plain")], br#"{"shared_root":"/"}"#);
        assert_eq!(code, 403, "another website can't change the shared folder");
        assert_eq!(*bridge_root.read().unwrap(), root_before);
        let (code, _) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session, ("Origin", "https://evil.example")], b"");
        assert_eq!(code, 403);
        let (code, _) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session, ("Sec-Fetch-Site", "cross-site")], b"");
        assert_eq!(code, 403);
        let rebound = raw_ui_get(ui_addr, &format!("evil.example:{}", ui_addr.port()), "/_nx_ui/status");
        assert!(rebound.starts_with("HTTP/1.1 403"), "DNS rebinding (foreign Host) is refused");
        let (code, _) = http_call(ui_addr, "GET", "/_nx_ui/browse-pc", &[], b"");
        assert_eq!(code, 403);

        // The PIN is checked with the iPhone, kept by the Companion and added to proxied requests.
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/pin", &[session], br#"{"pin":"000 000"}"#);
        assert_eq!(code, 401);
        let (code, _) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/files/download?root=app_files&path=/a.bin", &[session], b"");
        assert_eq!(code, 401);
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/pin", &[session], br#"{"pin":"654 321"}"#);
        assert_eq!(code, 200);
        let (code, st_body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert_eq!(serde_json::from_slice::<serde_json::Value>(&st_body).unwrap()["away"], serde_json::json!({ "built": false }), "Build 86: Away can't be opened");
        assert_eq!(http_call(ui_addr, "POST", "/_nx_ui/away", &[session], b"{\"action\":\"open\",\"hours\":12}").0, 409);
        assert_eq!(http_call(ui_addr, "POST", "/_nx_ui/away", &[], b"{\"action\":\"open\",\"hours\":12}").0, 403, "and only this window can ask");
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&st_body).contains("\"pin_set\":true"));
        let (code, data) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/files/download?root=app_files&path=/a.bin", &[session], b"");
        assert_eq!(code, 200);
        assert_eq!(data, sample_payload);
        // Same UI cookie, authenticated phone and folder. A hit still has to pass files/check.
        let status: serde_json::Value = serde_json::from_slice(&st_body).unwrap();
        let binding = status["browse_id"].as_str().unwrap();
        assert!(!binding.is_empty());
        // First missed cable ping keeps routing for live work but the window
        // must show reconnecting. A longer outage exercises waiting_for_app.
        let wait_usb = |ready: bool, routed: bool| {
            let until = Instant::now() + Duration::from_secs(4);
            loop {
                let (_, body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
                let now: serde_json::Value = serde_json::from_slice(&body).unwrap();
                if now["browse_reachable"] == ready && (now["usb_state"] == "connected") == routed {
                    if routed { assert_eq!(now["browse_id"], binding); }
                    break;
                }
                assert!(Instant::now() < until, "USB wake transition missing");
                thread::sleep(Duration::from_millis(20));
            }
        };
        for prolonged in [false, true] {
            asleep.store(true, Ordering::Release);
            wait_usb(false, !prolonged);
            asleep.store(false, Ordering::Release);
            wait_usb(true, true);
            check_wake_listings(ui_addr, session, binding, "e1");
        }
        let preview = |root: &str, revision: &str| {
            let url = format!("/_nx_ui/iphone-document?root={root}&path=/same.txt&scope={}&version={}", "c".repeat(32), revision.repeat(32));
            http_call(ui_addr, "GET", &url, &[session, ("X-NX-Browse", binding)], b"")
        };
        assert_eq!(preview("app_files", "a"), (200, b"one".to_vec()));
        assert_eq!(preview("app_files", "a"), (200, b"one".to_vec()));
        assert_eq!(downloads.load(Ordering::SeqCst), 1, "reopen must not download the payload twice");
        assert_eq!(preview("other", "a"), (200, b"two".to_vec()));
        assert_eq!(preview("app_files", "a"), (200, b"one".to_vec()));
        assert_eq!(downloads.load(Ordering::SeqCst), 2);
        changed.store(true, Ordering::SeqCst);
        assert_eq!(preview("app_files", "a").0, 409);
        assert_eq!(preview("app_files", "b"), (200, b"new".to_vec()));
        assert_eq!(downloads.load(Ordering::SeqCst), 3);
        // The WebDAV mount never borrows the dashboard's PIN.
        let (code, _) = http_call(ui_addr, "PROPFIND", "/iphone/dav/app_files/", &[session], b"");
        assert_eq!(code, 401);
        // WebDAV apps sign in with any user name and the PIN as password, and get links under /iphone/dav/.
        let (code, base) = http_call(
            ui_addr,
            "PROPFIND",
            "/iphone/dav/app_files/",
            &[("Authorization", "Basic dXNlcjo2NTQzMjE="), ("X-NX-DAV-Base", "/evil")],
            b"",
        );
        assert_eq!(code, 207);
        assert_eq!(String::from_utf8_lossy(&base), "/iphone");

        // Verify /_nx_ui/save-from-iphone pulls file directly to PC disk & preserves existing files.
        let pull_json = br#"{"items":[{"kind":"file","root":"app_files","path":"/a.bin","name":"pulled.bin"}]}"#;
        for path in ["/_nx_ui/save-from-iphone", "/_nx_ui/zip-from-iphone"] {
            let (code, _) = http_call(ui_addr, "POST", path, &[session, ("X-NX-Browse", "stale")], pull_json);
            assert_eq!(code, 409);
            assert!(!dir.join("pulled.bin").exists());
        }
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/save-from-iphone", &[session], pull_json);
        assert_eq!(code, 200);
        assert_eq!(fs::read(dir.join("pulled.bin")).unwrap(), sample_payload);
        // Pulling again must auto-rename to pulled (1).bin without clobbering!
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/save-from-iphone", &[session], pull_json);
        assert_eq!(code, 200);
        assert_eq!(fs::read(dir.join("pulled (1).bin")).unwrap(), sample_payload);

        // Verify /_nx_ui/download-zip streams a valid PKZIP containing pulled.bin!
        let (code, zip_bytes) = http_call(ui_addr, "POST", "/_nx_ui/download-zip", &[session], pull_json);
        assert_eq!(code, 200);
        assert!(zip_bytes.starts_with(&0x0403_4b50u32.to_le_bytes()));
        assert!(zip_bytes.windows(10).any(|w| w == b"pulled.bin"));
        assert!(zip_bytes.len() > sample_payload.len());

        // Save the very same document through the explicit production command.
        let save = br#"{"items":[{"kind":"file","root":"app_files","path":"/same.txt","name":"saved.txt"}]}"#;
        assert_eq!(http_call(ui_addr, "POST", "/_nx_ui/save-from-iphone", &[session, ("X-NX-Browse", binding)], save).0, 200);
        let before_switch = downloads.load(Ordering::SeqCst);
        for (away, expected) in [(true, "PHONE-B"), (false, "PHONE-77")] {
            switched.store(away, Ordering::SeqCst);
            for _ in 0..60 {
                if bridge.status_snapshot().phone.phone_id.as_deref() == Some(expected) { break; }
                thread::sleep(Duration::from_millis(50));
            }
            assert_eq!(bridge.status_snapshot().phone.phone_id.as_deref(), Some(expected));
            if away {
                assert_eq!(preview("app_files", "b").0, 409);
                let (_, body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
                let other: serde_json::Value = serde_json::from_slice(&body).unwrap();
                assert_eq!(other["pin_set"], false);
                assert_eq!(other["browse_id"], "");
                assert_eq!(http_call(ui_addr, "GET", "/api/iphone/_nx_usb/roots", &[session], b"").0, 401);
            }
        }
        assert_eq!(preview("app_files", "b"), (200, b"new".to_vec()));
        assert_eq!(downloads.load(Ordering::SeqCst), before_switch + 1);
        let picture = |path: &str| http_call(ui_addr, "GET", &format!("/_nx_ui/iphone-picture?root=app_files&path=/{path}.png"), &[session], b"").0;
        let codes = (picture("changed"), picture("missing"));
        let stale = br#"{"items":[{"kind":"file","root":"app_files","path":"/changed.png","name":"changed.png"}]}"#;
        let conflict = http_call(ui_addr, "POST", "/_nx_ui/save-from-iphone", &[session], stale).0;
        assert!(!dir.join("changed.png").exists());
        // Change just the epoch while a legacy request with no UI binding waits for its payload.
        let wait_epoch = |n| {
            for _ in 0..400 {
                if bridge.status_snapshot().phone.server_epoch == Some(format!("e{n}")) { break; }
                thread::sleep(Duration::from_millis(10));
            }
            release.store(n, Ordering::SeqCst);
            assert_eq!(bridge.status_snapshot().phone.server_epoch, Some(format!("e{n}")));
        };
        let items = serde_json::json!([{"kind":"file","root":"app_files","path":"/epoch.bin","name":"epoch.bin"}]);
        let body = serde_json::json!({"items": items}).to_string();
        let save_cookie = cookie.clone();
        let saving = thread::spawn(move || http_call(ui_addr, "POST", "/_nx_ui/save-from-iphone",
            &[("Cookie", &save_cookie)], body.as_bytes()).0);
        wait_epoch(2);
        let save_code = saving.join().unwrap();
        let stale_preview = preview("app_files", "b").0;
        assert_eq!((codes, conflict, save_code, stale_preview), ((409, 404), 409, 409, 409));
        assert!(!dir.join("epoch.bin").exists());
        let dest = dir.join("epoch.zip");
        let body = serde_json::json!({"items":items, "dest":dest}).to_string();
        let (accepted, _) = http_call(ui_addr, "POST", "/_nx_ui/zip-from-iphone", &[session], body.as_bytes());
        assert!(matches!(accepted, 200 | 202));
        wait_epoch(3);
        let mut failed = false;
        for _ in 0..300 {
            let (_, jobs) = http_call(ui_addr, "GET", "/_nx_ui/jobs", &[session], b"");
            if String::from_utf8_lossy(&jobs).contains("\"failed\"") { failed = true; break; }
            thread::sleep(Duration::from_millis(10));
        }
        assert!(failed && !dest.exists());
        assert!(!fs::read_dir(&dir).unwrap().flatten().any(|e| e.file_name().to_string_lossy().starts_with(".NX-")));
        // Locking forgets the PIN.
        let (code, _) = http_call(ui_addr, "DELETE", "/_nx_ui/pin", &[session], b"");
        assert_eq!(code, 200);
        let (code, _) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/files/download?root=app_files&path=/a.bin", &[session], b"");
        assert_eq!(code, 401);

        assert_eq!(preview("app_files", "b").0, 409);
        assert_eq!(fs::read(dir.join("pulled.bin")).unwrap(), sample_payload);
        assert_eq!(fs::read(dir.join("saved.txt")).unwrap(), b"new");
        // "Share over Wi-Fi" is a real switch, saved and shared with the file server.
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/config", &[session, ("Content-Type", "application/json")], br#"{"lan_enabled":false}"#);
        assert_eq!(code, 200);
        assert!(!lan_switch.load(Ordering::SeqCst));
        let (_, st_body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert!(String::from_utf8_lossy(&st_body).contains("\"lan_enabled\":false"));
        // B76-03: "Allow other WebDAV apps (shared password)" is switched the same way.
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/config", &[session, ("Content-Type", "application/json")], br#"{"allow_shared_webdav":false}"#);
        assert_eq!(code, 200);
        let (_, st_body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert!(String::from_utf8_lossy(&st_body).contains("\"allow_shared_webdav\":false"));

        // Verify /_nx_ui/health and /_nx_ui/status.
        assert!(is_existing_instance_running(ui_addr.port()));
        let (code, st_body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&st_body).contains("\"usb_state\":\"connected\""));
        let _ = bridge.reverse_ready_count();

        bridge.shutdown_handle().store(true, Ordering::SeqCst);
        mock_stop.store(true, Ordering::SeqCst);
        dav_stop.store(true, Ordering::SeqCst);
        let _ = fs::remove_dir_all(&dir);
    }

    /// A stand-in iPhone with no cable: it keeps `count` connections waiting at the Wi-Fi server and
    /// passes each one, when asked, to its own server at `phone_server`.
    fn keep_wifi_links(asleep: Arc<AtomicBool>, server: SocketAddr, phone_server: SocketAddr, token: &'static str, count: usize, stop: Arc<AtomicBool>) {
        for _ in 0..count {
            let asleep = asleep.clone();
            let stop = stop.clone();
            thread::spawn(move || {
                while !stop.load(Ordering::Relaxed) {
                    let Ok(mut s) = TcpStream::connect(server) else {
                        thread::sleep(Duration::from_millis(50));
                        continue;
                    };
                    let req = format!(
                        "POST /_nx/v1/phone-tunnel HTTP/1.1\r\nHost: pc\r\nAuthorization: Bearer {token}\r\nX-NX-Phone-Id: test-phone\r\nX-NX-Phone-Name: Test%20iPhone\r\nX-NX-Phone-Version: 1.0.50\r\nContent-Length: 0\r\n\r\n"
                    );
                    if s.write_all(req.as_bytes()).is_err() {
                        continue;
                    }
                    let mut head = Vec::new();
                    let mut byte = [0u8; 1];
                    while !head.ends_with(b"\r\n\r\n") {
                        if s.read(&mut byte).unwrap_or(0) == 0 {
                            break;
                        }
                        head.push(byte[0]);
                    }
                    if !head.starts_with(b"HTTP/1.1 200") {
                        thread::sleep(Duration::from_millis(100));
                        continue;
                    }
                    if s.read(&mut byte).unwrap_or(0) == 0 || byte[0] != b'G' {
                        continue;
                    }
                    if asleep.load(Ordering::Acquire) {
                        let _ = s.write_all(b"N");
                        continue;
                    }
                    let Ok(upstream) = TcpStream::connect(phone_server) else {
                        let _ = s.write_all(b"N");
                        continue;
                    };
                    let _ = s.write_all(b"K");
                    let mut up_r = upstream.try_clone().unwrap();
                    let mut up_w = upstream;
                    let mut pc_r = s.try_clone().unwrap();
                    let mut pc_w = s;
                    let t = thread::spawn(move || {
                        let _ = io::copy(&mut pc_r, &mut up_w);
                        let _ = up_w.shutdown(std::net::Shutdown::Write);
                    });
                    let _ = io::copy(&mut up_r, &mut pc_w);
                    let _ = pc_w.shutdown(std::net::Shutdown::Both);
                    let _ = t.join();
                }
            });
        }
    }

    #[test]
    fn dashboard_reaches_the_iphone_over_wifi_without_a_cable() {
        const TRUST_KEY: &str = "trustkey-0123456789abcdefghijklmnopqrstuv";
        let dir = std::env::temp_dir().join(format!("nx-wifi-test-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let shared_root = Arc::new(RwLock::new(dir.clone()));
        let phone_tunnels = crate::phone_tunnel::PhoneTunnels::new();
        let lan_switch = Arc::new(AtomicBool::new(true));
        let cable = crate::road::CableSecret::new().unwrap();
        let dav_srv = CompanionServer::bind(
            "127.0.0.1:0",
            ServerConfig {
                phone_transfers: Default::default(),
                root: shared_root.clone(),
                hostname: "TEST-WIN-PC".to_string(),
                auth: AuthMode::Token("WIFITOK".to_string()),
                fast_extensions: true,
                max_streams: 4,
                lan_enabled: lan_switch.clone(),
                thumbnails: false,
                self_update: None,
                tls: None,
                phone_tunnels: phone_tunnels.clone(),
                away: Default::default(),
                peer_id: String::new(),
                previews: None,
                shared_password: Arc::new(AtomicBool::new(true)),
                gate: crate::server::Gate::Open,
                cable: Some(cable.clone()),
                road: Default::default(),
                visit: None, reach: Default::default(), shared: None,
            },
        )
        .unwrap();
        let dav_addr = dav_srv.local_addr();
        let dav_stop = dav_srv.shutdown_handle();
        thread::spawn(move || {
            let _ = dav_srv.serve();
        });

        // The iPhone's own server: checks the PIN and lists one place.
        let restarted = Arc::new(AtomicBool::new(false));
        let new_epoch = restarted.clone();
        let phone_listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let phone_addr = phone_listener.local_addr().unwrap();
        thread::spawn(move || {
            for stream in phone_listener.incoming() {
                let Ok(mut s) = stream else { break };
                let new_epoch = new_epoch.clone();
                thread::spawn(move || {
                    let mut reader = BufReader::new(s.try_clone().unwrap());
                    let Ok(Some(head)) = read_request_head(&mut reader) else { return };
                    let _ = read_small_body(&mut reader, &head);
                    if head.path == "/_nx_usb/caps" {
                        let _ = write_resp(&mut s, 200, "OK", "application/json",
                            if new_epoch.load(Ordering::Acquire) {
                                br#"{"version":"1.0.50","phone_id":"test-phone","server_epoch":"fresh"}"#
                            } else { br#"{"version":"1.0.50","phone_id":"test-phone","server_epoch":"awake"}"# }, &[]);
                    } else if new_epoch.load(Ordering::Acquire) && head.query.get("server_epoch").is_some_and(|e| e == "awake") {
                        let _ = write_resp(&mut s, 409, "Conflict", "text/plain", b"epoch", &[]);
                    } else if head.header("x-nx-pin") != Some("2468") && head.header("x-nx-pin") != Some(TRUST_KEY) {
                        let _ = write_resp(&mut s, 401, "Unauthorized", "text/plain", b"PIN", &[]);
                    } else if matches!(head.path.as_str(), "/_nx_usb/photos/items" | "/_nx_usb/files/list") {
                        let epoch = head.query.get("server_epoch").map(String::as_str).unwrap_or("");
                        let _ = write_resp(&mut s, 200, "OK", "text/plain", epoch.as_bytes(), &[]);
                    } else if head.path == "/_nx_usb/roots" {
                        let by = if head.header("x-nx-pin") == Some(TRUST_KEY) { "key" } else { "pin" };
                        let _ = write_resp(&mut s, 200, "OK", "application/json", format!("{{\"roots\":[{{\"id\":\"app_files\",\"name\":\"App files\"}}],\"by\":\"{by}\"}}").as_bytes(), &[]);
                    } else {
                        let _ = write_resp(&mut s, 404, "Not Found", "text/plain", b"", &[]);
                    }
                });
            }
        });

        // No cable: the "USB" port has nothing listening, so only Wi-Fi can reach the iPhone.
        let closed_port = {
            let l = TcpListener::bind("127.0.0.1:0").unwrap();
            l.local_addr().unwrap().port()
        };
        let bridge = UsbBridge::start(
            "127.0.0.1:0",
            UsbBridgeConfig {
                phone_transfers: Default::default(),
                transport: UsbTransport::Loopback {
                    host: "127.0.0.1".to_string(),
                    iphone_port: closed_port,
                    reverse_port: closed_port,
                },
                local_dav_addr: dav_addr,
                reverse_token: "WIFITOK".to_string(),
                hostname: "TEST-WIN-PC".to_string(),
                shared_root,
                config_path: None,
                app_config: Arc::new(RwLock::new(AppConfig {
                    shared_root: dir.clone(),
                    lan_enabled: true,
                    allow_shared_webdav: false,
                    lan_port: dav_addr.port(),
                    ui_port: 0,
                    lan_token: "WIFITOK".to_string(),
                })),
                lan: crate::lan::LanAddress::new(dav_addr, false),
                lan_token: "WIFITOK".to_string(),
                lan_fingerprint: String::new(),
                lan_enabled: lan_switch,
                shared_password: Arc::new(AtomicBool::new(true)),
                phone_tunnels: phone_tunnels.clone(),
                away: Default::default(),
                cable: cable.clone(),
            },
        )
        .unwrap();
        let ui_addr = bridge.ui_addr();
        let page = raw_ui_get(ui_addr, &format!("127.0.0.1:{}", ui_addr.port()), "/app/");
        let cookie = page
            .lines()
            .find_map(|l| l.strip_prefix("Set-Cookie: "))
            .map(|v| v.split(';').next().unwrap().to_string())
            .unwrap();
        let session = ("Cookie", cookie.as_str());

        // A wrong token can't leave connections here.
        let mut intruder = TcpStream::connect(dav_addr).unwrap();
        intruder.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        intruder
            .write_all(b"POST /_nx/v1/phone-tunnel HTTP/1.1\r\nHost: pc\r\nAuthorization: Bearer nope\r\nX-NX-Phone-Id: x\r\nContent-Length: 0\r\n\r\n")
            .unwrap();
        let mut answer = String::new();
        let _ = BufReader::new(intruder).read_line(&mut answer);
        assert!(answer.starts_with("HTTP/1.1 401"), "{answer}");
        assert_eq!(phone_tunnels.present_count(), 0);

        let stop = Arc::new(AtomicBool::new(false));
        let asleep = Arc::new(AtomicBool::new(false));
        keep_wifi_links(asleep.clone(), dav_addr, phone_addr, "WIFITOK", 3, stop.clone());
        let mut status = String::new();
        for _ in 0..80 {
            let (_, body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
            status = String::from_utf8_lossy(&body).to_string();
            if status.contains("\"link\":\"wifi\"") {
                break;
            }
            thread::sleep(Duration::from_millis(100));
        }
        assert!(status.contains("\"usb_state\":\"connected\""), "{status}");
        assert!(status.contains("\"link\":\"wifi\""), "{status}");
        assert!(status.contains("\"wifi_phones\":1"), "{status}");
        assert!(status.contains("\"iphone_version\":\"1.0.50\""), "{status}");

        // The PIN is checked on the iPhone over Wi-Fi, then the dashboard browses it.
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/pin", &[session], b"{\"pin\":\"1111\"}");
        assert_eq!(code, 401);
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/pin", &[session], b"{\"pin\":\"2468\"}");
        assert_eq!(code, 200);
        for _ in 0..5 {
            let (code, body) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/roots", &[session], b"");
            assert_eq!(code, 200);
            assert!(String::from_utf8_lossy(&body).contains("App files"));
        }

        // Build 76 (NX076-09), Trust this PC: the key the iPhone hands over is only a request. It is
        // used, with no PIN typed, only after Approve in the Companion window.
        let (code, _) = http_call(ui_addr, "DELETE", "/_nx_ui/pin", &[session], b"");
        assert!((200..300).contains(&code), "{code}");
        let (_, body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert!(String::from_utf8_lossy(&body).contains("\"pin_set\":false"));
        let offer = |pairing: &str| {
            let mut s = TcpStream::connect(dav_addr).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            let pairing_line = if pairing.is_empty() { String::new() } else { format!("X-NX-Pairing-Id: {pairing}\r\n") };
            s.write_all(format!("POST /_nx/v1/phone-key HTTP/1.1\r\nHost: pc\r\nAuthorization: Bearer WIFITOK\r\nX-NX-Phone-Id: test-phone\r\nX-NX-Phone-Name: Test%20iPhone\r\nX-NX-Phone-Key: {TRUST_KEY}\r\n{pairing_line}Content-Length: 0\r\nConnection: close\r\n\r\n").as_bytes()).unwrap();
            let mut answer = String::new();
            let _ = BufReader::new(s).read_to_string(&mut answer);
            answer
        };
        // A Build 58-75 iPhone (no pairing id) is told to update; its key is never kept.
        assert!(offer("").starts_with("HTTP/1.1 409"));
        let pairing = "pair-test-0000000000000001";
        let answer = offer(pairing);
        assert!(answer.starts_with("HTTP/1.1 200") && answer.contains("\"state\":\"pending\""), "{answer}");
        let (_, body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert!(String::from_utf8_lossy(&body).contains("\"pin_set\":false"), "a request alone is no grant");
        let (code, _) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/roots", &[session], b"");
        assert_eq!(code, 401);
        let (_, body) = http_call(ui_addr, "GET", "/_nx_ui/trust", &[session], b"");
        let list = String::from_utf8_lossy(&body).to_string();
        assert!(list.contains("\"state\":\"pending\"") && list.contains("\"connected\":true") && !list.contains(TRUST_KEY), "{list}");
        // A request from the network can't approve; only the window can.
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/trust", &[], format!("{{\"action\":\"approve\",\"pairing_id\":\"{pairing}\"}}").as_bytes());
        assert_eq!(code, 403);
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/trust", &[session], format!("{{\"action\":\"approve\",\"pairing_id\":\"{pairing}\"}}").as_bytes());
        assert_eq!(code, 200);
        let (_, body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert!(String::from_utf8_lossy(&body).contains("\"pin_set\":true"));
        let (code, body) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/roots", &[session], b"");
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&body).contains("App files"));
        // Build 87: what this PC may see there belongs to the key, so a PIN that somebody types as well doesn't take its place.
        assert_eq!(http_call(ui_addr, "POST", "/_nx_ui/pin", &[session], b"{\"pin\":\"2468\"}").0, 200);
        let (_, body) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/roots", &[session], b"");
        assert!(String::from_utf8_lossy(&body).contains("\"by\":\"key\""), "{}", String::from_utf8_lossy(&body));
        assert!((200..300).contains(&http_call(ui_addr, "DELETE", "/_nx_ui/pin", &[session], b"").0));

        let status_now = || {
            let (_, body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
            serde_json::from_slice::<serde_json::Value>(&body).unwrap()
        };
        let original = status_now();
        let id = original["browse_id"].as_str().unwrap();
        assert!(!id.is_empty());
        let roots = || http_call(ui_addr, "GET", "/api/iphone/_nx_usb/roots", &[session, ("X-NX-Browse", id)], b"").0;
        for _ in 0..2 {
            asleep.store(true, Ordering::Release);
            assert_eq!(roots(), 502);
            let deadline = Instant::now() + Duration::from_secs(5);
            while status_now()["browse_reachable"] != false && Instant::now() < deadline {
                thread::sleep(Duration::from_millis(50));
            }
            let stale = status_now();
            assert_eq!(stale["browse_reachable"], false);
            assert_eq!(stale["usb_state"], "connected");
            assert_eq!(stale["browse_id"], id);
            asleep.store(false, Ordering::Release);
            let deadline = Instant::now() + Duration::from_secs(8);
            while status_now()["browse_reachable"] != true && Instant::now() < deadline {
                thread::sleep(Duration::from_millis(50));
            }
            assert_eq!(status_now()["browse_reachable"], true);
            assert_eq!(roots(), 200);
            check_wake_listings(ui_addr, session, id, "awake");
        }

        // A new epoch while the pool stays healthy must bypass the 15-second cap cache.
        restarted.store(true, Ordering::Release);
        assert_eq!(roots(), 409);
        let deadline = Instant::now() + Duration::from_secs(4);
        while status_now()["browse_id"] == id && Instant::now() < deadline { thread::sleep(Duration::from_millis(50)); }
        let fresh = status_now();
        let fresh_id = fresh["browse_id"].as_str().unwrap();
        assert!(!fresh_id.is_empty() && fresh_id != id, "healthy tunnel retained obsolete epoch");
        check_wake_listings(ui_addr, session, fresh_id, "fresh");
        let roots = || http_call(ui_addr, "GET", "/api/iphone/_nx_usb/roots", &[session, ("X-NX-Browse", fresh_id)], b"").0;
        assert_eq!(roots(), 200);

        // Revoked in the window: the key is no longer sent, and the iPhone's Wi-Fi links are turned away
        // until it has asked how its pairing stands.
        let (code, _) = http_call(ui_addr, "POST", "/_nx_ui/trust", &[session], format!("{{\"action\":\"revoke\",\"pairing_id\":\"{pairing}\"}}").as_bytes());
        assert_eq!(code, 200);
        let (_, body) = http_call(ui_addr, "GET", "/_nx_ui/status", &[session], b"");
        assert!(String::from_utf8_lossy(&body).contains("\"pin_set\":false"));
        let (code, _) = http_call(ui_addr, "GET", "/api/iphone/_nx_usb/roots", &[session], b"");
        assert_ne!(code, 200);
        assert_eq!(roots(), 409, "revoked browse binding cannot recover");
        let mut s = TcpStream::connect(dav_addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        s.write_all(b"POST /_nx/v1/phone-tunnel HTTP/1.1\r\nHost: pc\r\nAuthorization: Bearer WIFITOK\r\nX-NX-Phone-Id: test-phone\r\nContent-Length: 0\r\n\r\n").unwrap();
        let mut answer = String::new();
        let _ = BufReader::new(s).read_to_string(&mut answer);
        assert!(answer.starts_with("HTTP/1.1 403") && answer.contains("X-NX-Pairing: check"), "{answer}");
        let mut s = TcpStream::connect(dav_addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        s.write_all(format!("GET /_nx/v1/pairing HTTP/1.1\r\nHost: pc\r\nAuthorization: Bearer WIFITOK\r\nX-NX-Pairing-Id: {pairing}\r\nX-NX-Phone-Key: {TRUST_KEY}\r\nConnection: close\r\n\r\n").as_bytes()).unwrap();
        let mut answer = String::new();
        let _ = BufReader::new(s).read_to_string(&mut answer);
        assert!(answer.starts_with("HTTP/1.1 403") && answer.contains("\"state\":\"revoked\""), "{answer}");
        // The same request can't pair again.
        assert!(offer(pairing).starts_with("HTTP/1.1 403"));

        stop.store(true, Ordering::SeqCst);
        dav_stop.store(true, Ordering::SeqCst);
        let _ = fs::remove_dir_all(&dir);
    }

    // Build 75 (NX075-01, B74-3/B74-5): regression tests for the Build 74 review findings.
    #[test]
    fn b75_send_end_keeps_a_late_cancel_honest() {
        assert!(matches!(send_end(Ok(3), 3), SendEnd::Done(3)));
        assert!(matches!(send_end(Err(SEND_CANCELLED.into()), 0), SendEnd::Cancelled));
        assert!(matches!(send_end(Err(SEND_CANCELLED.into()), 2), SendEnd::CancelledAfter(2)));
        // A refused or lost answer stays an error, even after Cancel was pressed.
        assert!(matches!(send_end(Err("The iPhone's answer was cut off.".into()), 0), SendEnd::Failed(_)));
    }

    #[test]
    fn b75_plan_resume_survives_the_largest_numbers() {
        let edge = answer(206, 1, Some((0, u64::MAX, u64::MAX)), Some("v1"));
        assert_eq!(plan_resume(0, None, Some("v1"), &edge), ResumePlan::Discard);
        let tail = answer(206, 1, Some((u64::MAX, u64::MAX, u64::MAX)), Some("v1"));
        assert_eq!(plan_resume(5, Some(u64::MAX), Some("v1"), &tail), ResumePlan::Discard);
    }

    #[test]
    fn b75_media_type_keeps_only_picture_and_video_types() {
        assert_eq!(media_type("image/PNG; charset=binary"), Some("image/png".into()));
        assert_eq!(media_type("image/heic"), Some("image/heic".into()));
        assert_eq!(media_type("video/quicktime"), Some("video/quicktime".into()));
        assert_eq!(media_type("text/html"), None);
        assert_eq!(media_type("image/"), None);
        assert_eq!(media_type("image/png\r\nX-Evil: 1"), None);
        let mut h = HashMap::new();
        h.insert("content-type".to_string(), "image/png".to_string());
        h.insert("content-length".to_string(), "10".to_string());
        assert_eq!(AnswerMeta::from_headers(200, &h).content_type.as_deref(), Some("image/png"));
    }

    #[test]
    fn b75_transport_token_is_a_closed_word() {
        assert_eq!(transport_token(IphoneLink::Wifi), "wifi");
        assert_eq!(transport_token(IphoneLink::Usb(1)), "usb");
    }

        /// Kept from removed tuning.rs: default Build 75 job never waits; budgeted callers respect cap.
    #[test]
    fn b76_budget_default_never_waits_and_budgeted_waits_for_room() {
        let b = ByteBudget::new(10);
        let c1 = b.charge(8);
        let c2 = b.charge(8); // default charge never blocks even above cap
        assert_eq!(b.stats().0, 16);
        assert_eq!(b.stats().2, 0);
        drop(c1);
        drop(c2);
        assert_eq!(b.stats().0, 0);

        let b2 = std::sync::Arc::new(ByteBudget::new(10));
        let hold = b2.acquire(8, &|| false).unwrap().0;
        let b2c = b2.clone();
        let t = std::thread::spawn(move || {
            let (h, waited) = b2c.acquire(6, &|| false).unwrap();
            assert!(waited, "must wait when cap would be exceeded");
            drop(h);
        });
        std::thread::sleep(Duration::from_millis(60));
        drop(hold);
        t.join().unwrap();
        assert_eq!(b2.stats().0, 0);
        assert!(b2.stats().2 >= 1);
    }

    /// Build 80 (R1-05): a stand-in iPhone for the report's part. It answers 200 with `announced` as the length and
    /// `body`, then closes, or keeps the connection open with nothing more when `hang`.
    fn report_phone(announced: usize, body: &'static [u8], hang: bool) -> UsbStream {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        thread::spawn(move || {
            let (mut s, _) = listener.accept().unwrap();
            let mut req = [0u8; 1024];
            let _ = s.read(&mut req);
            let _ = s.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {announced}\r\n\r\n").as_bytes());
            let _ = s.write_all(body);
            if hang { thread::sleep(Duration::from_secs(15)); }
        });
        UsbStream::Tcp(std::net::TcpStream::connect(addr).unwrap())
    }

    /// Build 80 (R1-05): the iPhone's part of a report is whole or left out, with the reason, within the 10 seconds.
    #[test]
    fn b80_the_iphones_report_part_is_whole_or_left_out() {
        const SUMMARY: &[u8] = br#"{"kind":"nx_report_summary","schema": 80}"#;
        assert_eq!(SUMMARY.len(), 41);
        let short = fetch_phone_report(report_phone(200, SUMMARY, false), "pin", Instant::now(), REPORT_WAIT);
        let short = short.err();
        assert_eq!(short, Some(REPORT_CUT_OFF));
        let long = fetch_phone_report(report_phone(20, SUMMARY, false), "pin", Instant::now(), REPORT_WAIT);
        assert_eq!(long.err(), Some(REPORT_CUT_OFF));
        let started = Instant::now();
        let silent = fetch_phone_report(report_phone(200, b"", true), "pin", started, REPORT_WAIT);
        assert_eq!(silent.err(), Some(REPORT_CUT_OFF));
        assert!(started.elapsed() < Duration::from_secs(11), "{:?}", started.elapsed());
        // The whole answer is read, also when the iPhone doesn't close the connection after its last byte.
        assert!(fetch_phone_report(report_phone(41, SUMMARY, true), "pin", Instant::now(), REPORT_WAIT).is_ok());
        assert!(fetch_phone_report(report_phone(41, SUMMARY, false), "pin", Instant::now(), REPORT_WAIT).is_ok());
        // Such a report has the PC's part only and says why.
        let pc = crate::report::PcFacts { version: "2.0.80".into(), system: "Windows build 26200".into(), battery: "no battery".into(), free_bytes: None, connection: "usb".into(), advanced: false, saved_settings: 0 };
        let (md, _) = crate::report::compose(&crate::report::Input { now_ms: 1, offset_min: 0, asker: crate::report::Asker::Pc, pc: &pc, pc_rows: &[], phone: None, phone_missing: short, records_file: None });
        assert!(md.contains("**Evidence:** iPhone no, PC no (iPhone: its answer was cut off)."), "{md}");
    }
}
