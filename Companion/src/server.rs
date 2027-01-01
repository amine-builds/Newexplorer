//! Multi-threaded HTTP/1.1 keep-alive RFC 4918 WebDAV + `/_nx/v1/*` Fast Companion server.

use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Read, Seek, SeekFrom, Write};
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::collections::HashMap;
use std::thread;
use std::time::{Duration, Instant, SystemTime};

use crate::crypto::{base64_decode, constant_time_eq, generate_hex_id, Sha256};
use crate::fs_ops::{
    copy_item, create_dir, is_revision, list_directory, measure_directory, move_item_expecting,
    mtime_epoch, normalize_logical_path, remove_item, publish_file, resolve_jailed_path,
    resource_stamp, search_files, stable_root_id,
    said, sha256_reader_until, stat_entry, FsError, UploadManager, DEFAULT_UPLOAD_CHUNK_SIZE,
};
use crate::protocol::{
    format_http_date, json_escape, parse_byte_range, parse_flat_json_object, percent_decode,
    percent_encode_path, read_request_head, read_small_body, stream_request_body, xml_escape,
    HttpRequestHead, JsonVal,
};
use crate::self_update::{
    install, install_with_elevation, is_newer, needs_elevation, parse_version, schedule_restart,
    validate_upload, Elevation, SelfUpdateTarget, ELEVATION_WAIT,
    UpdateError, MAX_UPDATE_BYTES,
};
use crate::phone_tunnel::{self, SharedPhoneTunnels};
use crate::road::{self, Access, CableSecret, Road, Verdict};
use crate::rules::{Closed, Level, Reach, Rules};
use crate::thumbs::{self, ThumbError};
use crate::tls::{CompanionTls, Conn, TLS_HANDSHAKE};
use crate::trust::Word;

pub const COMPANION_VERSION: &str = env!("CARGO_PKG_VERSION");

/// Rotate persistent HTTP/1.1 connections periodically so no single `usbmuxd` or TCP socket
/// accumulates gigabytes of state without refreshing onto a clean channel.
/// Build 75 (NX075-02): 512 requests and 1 GiB, so a batch of small files reuses one connection.
pub(crate) const MAX_KEEPALIVE_REQUESTS: u64 = 512;
pub(crate) const MAX_KEEPALIVE_BYTES: u64 = 1024 * 1024 * 1024;

#[derive(Debug, Clone)]
pub enum AuthMode {
    Token(String),
    Basic { username: String, password: String },
    Anonymous,
}

/// Small, expiring registry of authenticated phone-initiated transfer snapshots.
#[derive(Default)]
pub struct PhoneTransfers {
    entries: HashMap<String, (Instant, bool, String, u64)>,
}
pub type SharedPhoneTransfers = Arc<Mutex<PhoneTransfers>>;

impl PhoneTransfers {
    fn prune(&mut self) {
        self.entries.retain(|_, (time, active, ..)| time.elapsed() < Duration::from_secs(if *active { 10 } else { 4 }));
    }
    pub fn json(&mut self) -> String {
        self.prune();
        let mut entries: Vec<_> = self.entries.values().collect();
        entries.sort_by_key(|(time, ..)| *time);
        format!("[{}]", entries.iter().map(|(_, _, json, _)| json.as_str()).collect::<Vec<_>>().join(","))
    }
    fn update(&mut self, query: &HashMap<String, String>) -> bool {
        let Some(id) = query.get("id").filter(|s| !s.is_empty() && s.len() <= 128) else { return false; };
        let Some(name) = query.get("name") else { return false; };
        let Some(direction) = query.get("direction").filter(|s| matches!(s.as_str(), "PC to PC" | "iPhone to PC" | "PC to iPhone")) else { return false; };
        let Some(state) = query.get("state").filter(|s| matches!(s.as_str(), "preparing" | "copying" | "paused" | "done" | "cancelled" | "failed")) else { return false; };
        let number = |key: &str| query.get(key).and_then(|s| s.parse::<u64>().ok());
        let (Some(index), Some(count), Some(bytes)) = (number("index"), number("count"), number("bytes")) else { return false; };
        if index == 0 || count < index { return false; }
        let Some(speed) = query.get("speed").and_then(|s| s.parse::<f64>().ok()).filter(|n| n.is_finite() && *n >= 0.0) else { return false; };
        let total = number("total").map(|n| n.to_string()).unwrap_or_else(|| "null".into());
        let safe_name: String = name.chars().take(512).collect();
        let active = matches!(state.as_str(), "preparing" | "copying" | "paused");
        let json = format!("{{\"id\":{},\"name\":{},\"direction\":{},\"state\":{},\"index\":{index},\"count\":{count},\"bytes\":{bytes},\"total\":{total},\"speed\":{speed}}}", json_escape(id), json_escape(&safe_name), json_escape(direction), json_escape(state));
        let before = self.entries.get(id).map(|e| e.3);
        self.prune();
        if self.entries.len() >= 16 && !self.entries.contains_key(id) {
            if let Some(old) = self.entries.iter().min_by_key(|(_, (time, ..))| *time).map(|(k, _)| k.clone()) { self.entries.remove(&old); }
        }
        // Build 85: a file going to the iPhone is read here as one that is only looked at would be. The iPhone's own count tells
        // that a copy runs and goes on. While it waits, checks or stands still the count stays.
        if state == "copying" && bytes > 0 && before != Some(bytes) { crate::awake::bytes_moved(); }
        self.entries.insert(id.clone(), (Instant::now(), active, json, bytes));
        true
    }
}

#[derive(Clone)]
pub struct ServerConfig {
    pub phone_transfers: SharedPhoneTransfers,
    pub root: Arc<RwLock<PathBuf>>,
    pub hostname: String,
    pub auth: AuthMode,
    pub fast_extensions: bool,
    pub max_streams: usize,
    /// "Share over Wi-Fi". When off, only loopback connections (the reverse USB tunnel and this PC)
    /// are served; connections from the network are closed at once.
    pub lan_enabled: Arc<AtomicBool>,
    /// Windows Shell thumbnails at `/_nx/v1/thumb`.
    pub thumbnails: bool,
    /// Where `/_nx/v1/companion/update` installs a newer Companion (Windows, or a test file).
    pub self_update: Option<SelfUpdateTarget>,
    /// HTTPS for Wi-Fi. When set, a connection from the network must start TLS; loopback may use either.
    pub tls: Option<Arc<CompanionTls>>,
    /// Connections the iPhone leaves here so the dashboard can reach it over Wi-Fi.
    pub phone_tunnels: SharedPhoneTunnels,
    /// Build 86: how Away stands, for what this PC tells an iPhone.
    pub away: crate::away::SharedAway,
    /// Build 75 (NX075-03): who this Companion is (`tls::peer_id`). Empty: not offered.
    pub peer_id: String,
    /// Build 75 (NX075-07): screen-size pictures for the iPhone viewer at `/_nx/v1/preview`, kept in a
    /// bounded cache. None where the PC can't make them (then the iPhone downloads the original).
    pub previews: Option<Arc<PreviewCache>>,
    /// Build 76 review (B76-03): "Allow other WebDAV apps (shared password)". Off: the shared password
    /// (`lan_token`) only reaches pairing; each NewExplorer iPhone uses its own grant. On: the shared
    /// password opens the share too, for other WebDAV apps.
    pub shared_password: Arc<AtomicBool>,
    /// Build 76 review (B76-03): what the request being served may reach (set for each request).
    pub gate: Gate,
    /// Build 84: the secret of the Companion's own cable part. None: it doesn't run, and no connection is the cable.
    pub cable: Option<CableSecret>,
    /// Build 84: the way of the request being served (set for each request).
    pub road: Road,
    /// Build 86: who came through the door, set for each connection from outside. None on every other way.
    pub visit: Option<crate::away::door::Visit>,
    /// Build 87: the place of the request being served and what may be done there (set for each request). `root` is its folder then, and
    /// `shared` the shared folder of this PC.
    pub reach: Reach,
    pub shared: Option<Arc<RwLock<PathBuf>>>,
}

/// Build 76 review (B76-03): what one request may reach, and on whose behalf.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub enum Gate {
    /// No password set (`--allow-anonymous`) or a user name and password set on the command line.
    #[default]
    Open,
    /// The shared password while "Allow other WebDAV apps (shared password)" is on.
    Shared,
    /// One iPhone's own grant, given when this PC approved its pairing.
    Grant { pairing_id: String, grant: String },
    /// The cable session of an iPhone that isn't paired, while the Companion window is unlocked with
    /// its PIN. Only over the cable.
    UsbSession(String),
    /// The shared password while the switch is off: pairing and the Companion's description only.
    PairingOnly,
}

impl Gate {
    /// Build 83: who started a server-side job: one iPhone's pairing, its cable session, or anyone with the password.
    pub(crate) fn client_owner(&self) -> String {
        match self {
            Gate::Grant { pairing_id, .. } => format!("pairing {pairing_id}"),
            Gate::UsbSession(_) => "cable".into(),
            Gate::Open | Gate::Shared | Gate::PairingOnly => String::new(),
        }
    }

    /// Build 84: who sends the request, for the one check (`road::may`).
    fn access(&self) -> Access {
        match self {
            Gate::Open => Access::Open,
            Gate::Shared => Access::Shared,
            Gate::Grant { .. } => Access::Grant,
            Gate::UsbSession(_) => Access::CableSession,
            Gate::PairingOnly => Access::PairingOnly,
        }
    }
}

/// Build 76 review (B76-03): sent with a refusal so NewExplorer can say why: "pair" (pair this iPhone
/// first) or "check" (this iPhone's grant no longer opens the share: ask `/_nx/v1/pairing`).
pub const SHARE_HEADER: &str = "X-NX-Share";

/// Build 75 (NX075-07): how a preview is made. Windows uses the Shell (`thumbs::preview_jpeg`); tests use
/// their own. It reads the file and returns a JPEG whose longer edge is at most the size given.
pub type PreviewRenderer = fn(&Path, u32) -> Result<Vec<u8>, ThumbError>;

/// Build 75 (NX075-07): the most bytes of previews kept at once.
pub const PREVIEW_CACHE_BYTES: usize = 64 * 1024 * 1024;

/// Build 75 (NX075-07): previews already made, least recently used dropped first, never more than `limit`
/// bytes in all. A preview belongs to one version of a file (its path, size and time), so a changed file is
/// never answered with the old picture.
pub struct PreviewCache {
    limit: usize,
    render: PreviewRenderer,
    inner: Mutex<PreviewLru>,
}

#[derive(Default)]
struct PreviewLru {
    entries: HashMap<(PathBuf, u64, u128, u32), (u64, Arc<Vec<u8>>)>,
    bytes: usize,
    tick: u64,
}

impl PreviewCache {
    pub fn new(limit: usize, render: PreviewRenderer) -> Self {
        Self { limit, render, inner: Mutex::new(PreviewLru::default()) }
    }

    /// The preview of `full` at `px`, made once per file version. The picture is made outside the lock, so
    /// two different files never wait for each other.
    pub fn get_or_render(&self, full: &Path, meta: &fs::Metadata, px: u32) -> Result<Arc<Vec<u8>>, ThumbError> {
        let modified = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(SystemTime::UNIX_EPOCH).ok())
            .map(|d| d.as_nanos())
            .unwrap_or(0);
        let key = (full.to_path_buf(), meta.len(), modified, px);
        {
            let mut lru = self.inner.lock().unwrap_or_else(|p| p.into_inner());
            lru.tick += 1;
            let tick = lru.tick;
            if let Some(entry) = lru.entries.get_mut(&key) {
                entry.0 = tick;
                return Ok(entry.1.clone());
            }
        }
        let jpeg = Arc::new((self.render)(full, px)?);
        let mut lru = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        if jpeg.len() > self.limit || lru.entries.contains_key(&key) {
            return Ok(jpeg);
        }
        // Older versions of the same file at the same size are no use any more.
        let stale: Vec<_> = lru
            .entries
            .keys()
            .filter(|k| k.0 == key.0 && k.3 == px)
            .cloned()
            .collect();
        for k in stale {
            if let Some((_, old)) = lru.entries.remove(&k) {
                lru.bytes -= old.len();
            }
        }
        while lru.bytes + jpeg.len() > self.limit {
            let Some(oldest) = lru.entries.iter().min_by_key(|(_, (t, _))| *t).map(|(k, _)| k.clone()) else {
                break;
            };
            if let Some((_, old)) = lru.entries.remove(&oldest) {
                lru.bytes -= old.len();
            }
        }
        lru.tick += 1;
        let tick = lru.tick;
        lru.bytes += jpeg.len();
        lru.entries.insert(key, (tick, jpeg.clone()));
        Ok(jpeg)
    }

    /// Bytes kept now, and how many previews.
    #[cfg(test)]
    pub fn usage(&self) -> (usize, usize) {
        let lru = self.inner.lock().unwrap_or_else(|p| p.into_inner());
        (lru.bytes, lru.entries.len())
    }
}

impl ServerConfig {
    /// Build 76 review (B76-03): true while the request's access still holds.
    fn access_live(&self) -> bool {
        // Build 86: what was begun from outside ends with this opening of the door, and with the word. A copy inside the PC too.
        if self.road == Road::Away {
            let Gate::Grant { pairing_id, grant } = &self.gate else { return false };
            return self.visit.as_ref().is_some_and(|v| v.door_is_open() && v.pairing == *pairing_id)
                && self.phone_tunnels.word_live(pairing_id, grant, Word::Away);
        }
        match &self.gate {
            Gate::Open => true,
            Gate::Shared => self.shared_password.load(Ordering::Relaxed),
            Gate::Grant { pairing_id, grant } => self.phone_tunnels.grant_live(pairing_id, grant),
            Gate::UsbSession(grant) => self.phone_tunnels.usb_session_live(grant),
            Gate::PairingOnly => false,
        }
    }

    /// Asked during long downloads, copies and checksums, and right before something is published: why it may not go on. None: it may.
    /// `needs`: what this work needs of its place. Build 87: a rule that gets narrower counts at once.
    pub(crate) fn why_not(&self, needs: Level) -> Option<&'static str> {
        if !self.access_live() { return Some(crate::fs_ops::WITHDRAWN); }
        let Gate::Grant { pairing_id, grant } = &self.gate else { return None };
        let now = self.phone_tunnels.rules_of(pairing_id, grant).map_or(Level::Nothing, |r| r.level(&self.reach.place, &self.shared_root(), self.road));
        (now < needs).then_some(crate::fs_ops::NARROWED)
    }

    /// Build 87: the folder of a request and what may be done there. Only a trusted device has places of its own. Everybody else has the
    /// shared folder, as before.
    fn place_of(&self, gate: &Gate, road: Road, name: Option<&str>) -> (Reach, PathBuf) {
        let shared = self.current_root();
        let named = match gate {
            Gate::Grant { pairing_id, grant } => self.phone_tunnels.rules_of(pairing_id, grant).unwrap_or(Rules { places: Vec::new(), outside: false }).open(name, &shared, road),
            _ if name.is_none_or(|n| n == crate::rules::SHARED) => return (Reach::default(), shared),
            _ => Err(Closed::NotYours),
        };
        // Without a place there is no folder, so nothing can come out of one.
        named.unwrap_or_else(|why| (Reach::closed(why), PathBuf::new()))
    }

    /// Build 84: what the iPhone behind this request may do beside files. Only a paired iPhone's own grant has words.
    fn words(&self, gate: &Gate) -> Vec<Word> {
        match gate {
            Gate::Grant { pairing_id, grant } => self.phone_tunnels.words_of(pairing_id, grant),
            _ => Vec::new(),
        }
    }

    /// The folder of the request that is being served: its place, or the shared folder.
    pub fn current_root(&self) -> PathBuf {
        self.root.read().unwrap().clone()
    }

    /// The shared folder of this PC, whatever the place of the request is.
    fn shared_root(&self) -> PathBuf { self.shared.as_ref().unwrap_or(&self.root).read().unwrap().clone() }

    /// Build 85: what the page of this PC shows. The drive that is marked is the one of the shared folder, whatever place the request names.
    fn this_pc(&self) -> crate::device::Read { crate::device::this_pc(&self.shared_root()) }

    /// The Fast Companion features this server offers, as advertised in OPTIONS and `/caps`.
    pub fn feature_list(&self) -> Vec<&'static str> {
        let mut features = vec![
            "fast-list", "sha256", "range-download", "chunked-upload", "search", "measure",
            // MOVE `X-NX-Dest-Revision` and upload/init `revision` are checked before replacing.
            "dest-revision",
            // Build 74: `GET /_nx/v1/diagnostics` hands the PC's diagnostic records to the iPhone's report.
            "diagnostics",
            // Build 75 (NX075-04): `GET /_nx/v1/upload/{id}/status`, commits checked for missing bytes and
            // answered from a 10-minute receipt when the answer was lost.
            "upload-v2",
            // Build 75 (NX075-05): a transfer started on the cable or Wi-Fi carries on over the other one
            // from where it stopped, while this Companion keeps running (same `X-NX-Root`).
            "resumable-switch",
            // Build 76 (NX076-09): pairing needs Approve on this PC (`/_nx/v1/phone-key` with a pairing id,
            // `/_nx/v1/pairing`, `/_nx/v1/pairing/revoke`). An iPhone asks to trust only a PC that offers it.
            "pairing-v2",
            // Build 80 (NX080-05): `POST /_nx/v1/diagnostics/report` writes a report into the folder chosen here.
            crate::report::FEATURE,
            // Build 86: a report carries the number of its tap, and one that is saved already is confirmed.
            crate::report::KNOWN_AGAIN,
            // Build 83 (section 2): PC-side file copy between two folders in the same share (`/_nx/v1/copy`).
            crate::server_copy::FEATURE,
            // Build 83 (section 3): inline X-NX-SHA256 for < 4 MiB GETs and revision-checked stat?sha256=1.
            "download-sha256",
            // Build 84: `caps` says what this iPhone may do beside files (`allowed`) and which way it came (`road`).
            "permissions",
            // Build 85: `GET /_nx/v1/device` for a paired iPhone, `POST /_nx/v1/clipboard` for one that may (`allowed`).
            crate::device::FEATURE,
            crate::clipboard::FEATURE,
            // Build 87: `caps` says which places this device has and what it may do there, and `X-NX-Place` names one.
            "places",
        ];
        if self.thumbnails {
            features.push("thumbnail");
        }
        // Build 75 (NX075-07): `GET /_nx/v1/preview` makes screen-size pictures for the viewer.
        if self.previews.is_some() {
            features.push("preview");
        }
        if self.self_update.is_some() {
            features.push("self-update");
        }
        features
    }

    pub fn current_root_name(&self) -> String { crate::rules::folder_name(&self.current_root()) }
}

/// Build 86: what the door leads to: the same shared folder, uploads and copies as at home.
#[derive(Clone)]
pub struct Rooms {
    config: Arc<ServerConfig>,
    uploads: Arc<UploadManager>,
    copies: Arc<crate::server_copy::CopyManager>,
}

impl Rooms {
    pub fn phones(&self) -> &SharedPhoneTunnels { &self.config.phone_tunnels }

    #[cfg(test)]
    pub(crate) fn copies(&self) -> &crate::server_copy::CopyManager { &self.copies }

    /// One connection whose certificate has opened the door. Every request on it still needs the grant of the same pairing.
    pub fn serve(&self, connection: rustls::ServerConnection, socket: TcpStream, visit: crate::away::door::Visit) {
        let config = Arc::new(ServerConfig { visit: Some(visit), ..(*self.config).clone() });
        let _ = answer_requests(Conn::greeted(connection, socket), Road::Away, None, config, &self.uploads, &self.copies);
    }
}

pub struct CompanionServer {
    config: Arc<ServerConfig>,
    uploads: Arc<UploadManager>,
    copies: Arc<crate::server_copy::CopyManager>,
    listener: TcpListener,
    addr: SocketAddr,
    shutdown: Arc<AtomicBool>,
    slots: ConnectionSlots,
    #[cfg(test)]
    test_peer: Option<SocketAddr>,
}

impl CompanionServer {
    pub fn bind(bind_addr: &str, config: ServerConfig) -> io::Result<Self> {
        #[cfg(test)]
        let bind_addr = tests::loopback_only(bind_addr)?;
        let current = config.current_root();
        let canonical_root = fs::canonicalize(&current)?;
        if !canonical_root.is_dir() {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "Root path must be a directory",
            ));
        }
        *config.root.write().unwrap() = canonical_root;
        let listener = TcpListener::bind(bind_addr)?;
        let addr = listener.local_addr()?;
        let shutdown = Arc::new(AtomicBool::new(false));
        let copies = Arc::new(crate::server_copy::CopyManager::new(config.root.clone(), shutdown.clone()));
        Ok(Self {
            config: Arc::new(config),
            uploads: Arc::new(UploadManager::new()),
            copies,
            listener,
            addr,
            shutdown,
            slots: ConnectionSlots::new(MAX_CONNECTIONS),
            #[cfg(test)]
            test_peer: None,
        })
    }

    /// Changes the connection limit; tests use a small one.
    #[cfg(test)]
    pub(crate) fn with_connection_limit(mut self, limit: usize) -> Self {
        self.slots = ConnectionSlots::new(limit);
        self
    }

    pub fn local_addr(&self) -> SocketAddr {
        self.addr
    }

    /// Build 86: what stands behind this server, for the door from outside. So both have the same uploads and copies.
    pub fn rooms(&self) -> Rooms {
        Rooms { config: self.config.clone(), uploads: self.uploads.clone(), copies: self.copies.clone() }
    }

    pub fn shutdown_handle(&self) -> Arc<AtomicBool> {
        self.shutdown.clone()
    }

    pub fn serve(self) -> io::Result<()> {
        self.listener.set_nonblocking(false)?;
        for stream_res in self.listener.incoming() {
            if self.shutdown.load(Ordering::Relaxed) {
                break;
            }
            match stream_res {
                Ok(stream) => {
                    if !self.config.lan_enabled.load(Ordering::Relaxed) {
                        let peer = stream.peer_addr();
                        #[cfg(test)]
                        let peer = self.test_peer.map(Ok).unwrap_or(peer);
                        let local = peer.map(|a| a.ip().is_loopback()).unwrap_or(false);
                        if !local {
                            let _ = stream.shutdown(Shutdown::Both);
                            continue;
                        }
                    }
                    // Each connection gets its own thread, so a flood of connections could tie up the PC.
                    // Past the limit, answer "busy, try again" and close.
                    let Some(slot) = self.slots.try_acquire() else {
                        refuse_busy(stream);
                        continue;
                    };
                    let config = self.config.clone();
                    let uploads = self.uploads.clone();
                    let copies = self.copies.clone();
                    #[cfg(test)]
                    let test_peer = self.test_peer;
                    thread::spawn(move || {
                        let _slot = slot;
                        let _ = handle_connection(stream, config, uploads, copies, #[cfg(test)] test_peer);
                    });
                }
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => {
                    thread::sleep(Duration::from_millis(10));
                }
                Err(_) => {
                    if self.shutdown.load(Ordering::Relaxed) {
                        break;
                    }
                }
            }
        }
        self.copies.cancel_all();
        Ok(())
    }
}

/// Most connections open at once. The app uses up to 4 transfer streams plus listings and thumbnails,
/// and Windows Explorer a few more, so this leaves plenty of room.
pub(crate) const MAX_CONNECTIONS: usize = 64;

/// Counts open connections. A slot is freed when its guard is dropped, however the thread ends.
#[derive(Clone)]
pub(crate) struct ConnectionSlots {
    open: Arc<AtomicUsize>,
    limit: usize,
}

pub(crate) struct ConnectionSlot {
    open: Arc<AtomicUsize>,
}

impl ConnectionSlots {
    pub(crate) fn new(limit: usize) -> Self {
        Self { open: Arc::new(AtomicUsize::new(0)), limit: limit.max(1) }
    }

    pub(crate) fn try_acquire(&self) -> Option<ConnectionSlot> {
        let mut current = self.open.load(Ordering::Acquire);
        loop {
            if current >= self.limit {
                return None;
            }
            match self.open.compare_exchange_weak(current, current + 1, Ordering::AcqRel, Ordering::Acquire) {
                Ok(_) => return Some(ConnectionSlot { open: self.open.clone() }),
                Err(actual) => current = actual,
            }
        }
    }

    #[cfg(test)]
    pub(crate) fn open_count(&self) -> usize {
        self.open.load(Ordering::Acquire)
    }
}

impl Drop for ConnectionSlot {
    fn drop(&mut self) {
        self.open.fetch_sub(1, Ordering::AcqRel);
    }
}

fn refuse_busy(mut stream: TcpStream) {
    let _ = stream.set_write_timeout(Some(Duration::from_secs(1)));
    let _ = stream.write_all(
        b"HTTP/1.1 503 Service Unavailable\r\nRetry-After: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
    );
    let _ = stream.shutdown(Shutdown::Both);
}

/// A plain HTTP request from the network, when HTTPS is on: the app reads this answer and switches to https.
fn refuse_plain(mut stream: TcpStream) {
    let body = b"Use https:// to reach NewExplorer Companion over Wi-Fi.";
    let head = format!(
        "HTTP/1.1 426 Upgrade Required\r\nUpgrade: TLS/1.3, HTTP/1.1\r\nX-NewExplorer-Companion: 1\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
    // Read the request first: closing with unread bytes makes Windows reset the connection, and
    // the reset can throw away this answer before the app reads it.
    let _ = stream.set_read_timeout(Some(Duration::from_millis(300)));
    let mut request = [0u8; 8192];
    let mut seen = 0usize;
    while seen < 64 * 1024 {
        match stream.read(&mut request) {
            Ok(0) => break,
            Ok(n) => {
                seen += n;
                if request[..n].windows(4).any(|w| w == b"\r\n\r\n") {
                    break;
                }
            }
            Err(_) => break,
        }
    }
    let _ = stream.write_all(head.as_bytes());
    let _ = stream.write_all(body);
    let _ = stream.flush();
    let _ = stream.shutdown(Shutdown::Write);
    // Give the app a moment to read the answer and close its side first.
    let _ = stream.set_read_timeout(Some(Duration::from_millis(500)));
    let _ = stream.read(&mut request);
}

const MAX_DENIAL_DRAIN_BYTES: usize = 256 * 1024;

// Only an already disconnected write half after a completed flush is benign.
// In particular, propagate reset (including Windows 10054), abort and write errors.
fn finish_write(result: io::Result<()>) -> io::Result<()> {
    match result {
        Err(e) if e.kind() == io::ErrorKind::NotConnected => Ok(()),
        other => other,
    }
}

// The protocol parser may read ahead into this body or the next request.
// Count input below BufReader and subtract its unconsumed bytes. Response
// payload_bytes cannot tell us whether a refusal preceded a request read.
struct HttpInput {
    conn: Conn,
    received: u64,
}

impl HttpInput {
    fn reader(conn: Conn) -> BufReader<Self> {
        BufReader::with_capacity(64 * 1024, Self { conn, received: 0 })
    }

    fn position(reader: &BufReader<Self>) -> u64 {
        reader.get_ref().received - reader.buffer().len() as u64
    }

    fn remaining(reader: &BufReader<Self>, start: u64, length: u64) -> u64 {
        length.saturating_sub(Self::position(reader) - start)
    }
}

impl Read for HttpInput {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.conn.read(buf)?;
        self.received += n as u64;
        Ok(n)
    }
}

fn finish_denial(reader: &mut BufReader<HttpInput>, writer: &mut Conn, length: u64) -> io::Result<()> {
    // Preserve the OS error. A failed CI fixture should identify the exact
    // socket operation without needing to dump headers or request contents.
    fn checked<T>(_phase: &str, result: io::Result<T>) -> io::Result<T> {
        #[cfg(test)]
        if let Err(e) = &result { eprintln!("denial phase={_phase} os={:?}", e.raw_os_error()); }
        result
    }

    checked("flush", writer.flush())?;
    writer.finish();
    // Flush the complete response first, but keep our write half open
    // while setting read timeouts. With peer FIN already received, Darwin
    // can reject setsockopt after SHUT_WR because both halves are closed.
    // Build 87: over TLS too. A body that still comes to a closed socket resets the connection, and Windows then throws away the
    // answer that the iPhone hasn't read yet: it saw a broken line instead of the reason.
    let plain = matches!(writer, Conn::Plain(_));
    let deadline = Instant::now() + Duration::from_millis(150);
    let mut remaining = length.min(MAX_DENIAL_DRAIN_BYTES as u64) as usize;
    let buffered = remaining.min(reader.buffer().len());
    reader.consume(buffered);
    remaining -= buffered;
    let mut buffer = [0u8; 4096];
    while remaining != 0 {
        let Some(wait) = deadline.checked_duration_since(Instant::now()) else { break };
        if wait.is_zero() { break; }
        checked("set_read_timeout", reader.get_ref().conn.with_socket(|s| s.set_read_timeout(Some(wait))))?;
        let len = remaining.min(buffer.len());
        // The buffer is empty. Read directly to avoid prefetch past the cap.
        match reader.get_mut().read(&mut buffer[..len]) {
            Ok(0) => break,
            Ok(n) => remaining -= n,
            Err(e) if matches!(e.kind(), io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock) => break,
            // The answer is out, and an iPhone may close without the last word of TLS.
            Err(_) if !plain => break,
            Err(e) => return checked("read", Err(e)),
        }
    }
    if let Conn::Plain(socket) = writer { checked("shutdown_write", finish_write(socket.shutdown(Shutdown::Write)))?; }
    Ok(())
}

fn handle_connection(
    mut stream: TcpStream,
    config: Arc<ServerConfig>,
    uploads: Arc<UploadManager>,
    copies: Arc<crate::server_copy::CopyManager>,
    #[cfg(test)] test_peer: Option<SocketAddr>,
) -> io::Result<()> {
    let _ = stream.set_nodelay(true);
    let _ = stream.set_read_timeout(Some(Duration::from_secs(90)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(90)));
    let peer = stream.peer_addr();
    #[cfg(test)]
    let peer = test_peer.map(Ok).unwrap_or(peer);
    let peer_ip = peer.map(|a| a.ip()).ok();
    // Build 84: the way is decided once, here. Only the Companion's own cable part knows the line that makes it the cable.
    let road = if peer_ip.is_some_and(|ip| ip.is_loopback()) {
        let mut first = [0u8; 1];
        let first = matches!(stream.peek(&mut first), Ok(1)).then_some(first[0]);
        match road::Opening::of(first) {
            road::Opening::Other => Road::ThisPc,
            road::Opening::CableLine => {
                let wait = |s: &TcpStream, left| s.set_read_timeout(Some(left));
                if !road::read_cable_line(&mut stream, config.cable.as_ref(), road::CABLE_LINE_TIME, wait) {
                    let _ = stream.shutdown(Shutdown::Both);
                    return Ok(());
                }
                let _ = stream.set_read_timeout(Some(Duration::from_secs(90)));
                Road::Cable
            }
        }
    } else {
        Road::Network
    };

    let conn = match &config.tls {
        Some(tls) => {
            let mut first = [0u8; 1];
            let hello = matches!(stream.peek(&mut first), Ok(1)) && first[0] == TLS_HANDSHAKE;
            if hello {
                tls.accept(stream)?
            } else if road.stays_on_this_pc() {
                Conn::Plain(stream)
            } else {
                // Over Wi-Fi the token and files would cross the network unencrypted.
                refuse_plain(stream);
                return Ok(());
            }
        }
        None => Conn::Plain(stream),
    };
    answer_requests(conn, road, peer_ip, config, &uploads, &copies)
}

/// Everything behind the greeting, the same on every way.
fn answer_requests(
    conn: Conn,
    road: Road,
    peer_ip: Option<std::net::IpAddr>,
    config: Arc<ServerConfig>,
    uploads: &UploadManager,
    copies: &Arc<crate::server_copy::CopyManager>,
) -> io::Result<()> {
    let mut writer = conn.try_clone()?;
    let mut reader = HttpInput::reader(conn);
    let mut requests_served: u64 = 0;
    let mut bytes_transferred: u64 = 0;

    loop {
        let head = match read_request_head(&mut reader) {
            Ok(Some(h)) => h,
            Ok(None) => break,
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::TimedOut
                        | io::ErrorKind::WouldBlock
                        | io::ErrorKind::ConnectionReset
                        | io::ErrorKind::BrokenPipe
                        | io::ErrorKind::UnexpectedEof
                ) =>
            {
                break;
            }
            Err(_) => {
                let _ = write_simple_response(
                    &mut writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Malformed HTTP request.",
                    false,
                    &[],
                );
                break;
            }
        };

        requests_served = requests_served.saturating_add(1);
        let req_body_len = head.content_length().unwrap_or(0);
        // A Transfer-Encoding body has no trustworthy fixed length to drain.
        let fixed_len = if head.header("transfer-encoding").is_none() { req_body_len } else { 0 };
        let keep_alive = head.wants_keep_alive()
            && requests_served < MAX_KEEPALIVE_REQUESTS
            && bytes_transferred.saturating_add(req_body_len) < MAX_KEEPALIVE_BYTES;

        let Some(gate) = authorize(&head, &config, road) else {
            // Answer first. Never wait for an unauthenticated upload before denying it.
            let www_auth = match &config.auth {
                AuthMode::Token(_) => "Basic realm=\"NewExplorer Companion\", charset=\"UTF-8\"",
                AuthMode::Basic { .. } => "Basic realm=\"NewExplorer Companion\", charset=\"UTF-8\"",
                AuthMode::Anonymous => "",
            };
            let mut extra = if www_auth.is_empty() {
                vec![]
            } else {
                vec![("WWW-Authenticate", www_auth)]
            };
            // B76-03: a grant this PC no longer accepts (revoked, disconnected or replaced): the iPhone
            // asks `/_nx/v1/pairing` how it stands.
            if presented_secrets(&head).iter().any(|g| crate::trust::clean_grant(g).is_some()) {
                extra.push((SHARE_HEADER, "check"));
            }
            write_simple_response(
                &mut writer,
                401,
                "Unauthorized",
                "text/plain; charset=utf-8",
                b"Authentication required.",
                false,
                &extra,
            )?;
            finish_denial(&mut reader, &mut writer, fixed_len)?;
            return Ok(());
        };

        if let Some(ip) = peer_ip.filter(|_| road == Road::Network) {
            config.phone_tunnels.visited(ip);
        }

        // Build 84: the one check for everything (`road::may`). What it refuses gets its answer below and never reaches
        // the code that serves it.
        let (reach, folder) = config.place_of(&gate, road, head.header("x-nx-place"));
        let verdict = road::may(road, gate.access(), &config.words(&gate), reach.level, &head.method, &head.path);
        let may = verdict == Verdict::Yes;

        if may && head.method == "POST" && head.path == "/_nx/v1/phone-key" {
            // Build 76 (NX076-09): the iPhone asks to pair, with a new pairing id and key. The PC keeps
            // the request as pending and shows the matching code; nothing is trusted until someone
            // approves it in the Companion window. An iPhone that sends no pairing id (Build 58-75)
            // is told to update, and its key is never saved.
            let _ = read_small_body(&mut reader, &head);
            let info = phone_tunnel::phone_info(
                head.header("x-nx-phone-id"),
                head.header("x-nx-phone-name"),
                head.header("x-nx-phone-version"),
            )
            .map(|mut i| {
                i.key = phone_tunnel::clean_key(head.header("x-nx-phone-key"));
                i.system = phone_tunnel::clean_system(head.header("x-nx-phone-system"));
                i
            })
            .filter(|i| i.key.is_some());
            let pairing = crate::trust::clean_pairing_id(head.header("x-nx-pairing-id"));
            let (code, reason, body) = match (info, pairing) {
                (Some(info), Some(pairing)) => pairing_answer(config.phone_tunnels.offer_pairing(&pairing, &info)),
                (Some(_), None) => (409, "Conflict", "Update NewExplorer on the iPhone to pair with this PC.".to_string()),
                _ => (400, "Bad Request", "The phone's id, pairing and key are needed.".to_string()),
            };
            let ctype = if body.starts_with('{') { "application/json" } else { "text/plain; charset=utf-8" };
            write_simple_response(&mut writer, code, reason, ctype, body.as_bytes(), keep_alive, &[])?;
            if !keep_alive {
                break;
            }
            continue;
        }

        if may
            && (head.method == "GET" || head.method == "POST")
            && (head.path == "/_nx/v1/pairing" || head.path == "/_nx/v1/pairing/revoke")
        {
            // Build 76 (NX076-09): the iPhone asks how its pairing stands, or revokes it. Either needs
            // its key for that pairing as proof, so nobody else can read or end it.
            let _ = read_small_body(&mut reader, &head);
            let pairing = crate::trust::clean_pairing_id(head.header("x-nx-pairing-id"));
            let key = phone_tunnel::clean_key(head.header("x-nx-phone-key"));
            let (code, reason, body) = match (pairing, key) {
                (Some(pairing), Some(key)) if head.path == "/_nx/v1/pairing" => {
                    let view = config.phone_tunnels.pairing_status(&pairing, &key);
                    // B76-03: an approved iPhone is given its own grant to the share, with its key as
                    // proof, over HTTPS or the cable only (plain Wi-Fi is refused above).
                    let grant = matches!(view, crate::trust::PeerView::Approved { .. })
                        .then(|| config.phone_tunnels.share_grant(&pairing, &key))
                        .flatten();
                    let (code, reason, mut body) = pairing_answer(Ok(view));
                    if let (Some(grant), Ok(mut json)) = (grant, serde_json::from_str::<serde_json::Value>(&body)) {
                        json["share_grant"] = serde_json::Value::String(grant);
                        body = json.to_string();
                    }
                    (code, reason, body)
                }
                (Some(pairing), Some(key)) if head.method == "POST" => {
                    if config.phone_tunnels.phone_revoked(&pairing, &key) {
                        config.away.forget_question(&pairing);
                        (200, "OK", serde_json::json!({"state": "revoked"}).to_string())
                    } else {
                        // Unknown here: there is nothing left to revoke on this PC.
                        pairing_answer(Ok(config.phone_tunnels.pairing_status(&pairing, &key)))
                    }
                }
                _ => (400, "Bad Request", "{\"state\":\"invalid\"}".to_string()),
            };
            write_simple_response(&mut writer, code, reason, "application/json", body.as_bytes(), keep_alive, &[])?;
            if !keep_alive {
                break;
            }
            continue;
        }

        if may && head.method == "POST" && head.path == "/_nx/v1/phone-tunnel" {
            // The iPhone leaves this connection here for the dashboard ("Let my PC browse over
            // Wi-Fi"). Only over HTTPS, so its traffic can't be read on the network.
            let is_tls = matches!(reader.get_ref().conn, Conn::Tls(_));
            let _ = read_small_body(&mut reader, &head);
            let info = phone_tunnel::phone_info(
                head.header("x-nx-phone-id"),
                head.header("x-nx-phone-name"),
                head.header("x-nx-phone-version"),
            )
            .map(|mut i| {
                i.key = phone_tunnel::clean_key(head.header("x-nx-phone-key"));
                i
            });
            // Build 76 (NX076-09): an iPhone disconnected in the Companion window, or revoked here and
            // not yet told, is turned away; it then asks `/_nx/v1/pairing` with its key.
            if let Some(why) = info.as_ref().and_then(|i| config.phone_tunnels.turned_away(&i.id)) {
                let _ = write_simple_response(
                    &mut writer,
                    403,
                    "Forbidden",
                    "text/plain; charset=utf-8",
                    b"This PC turned the Wi-Fi link away.",
                    false,
                    &[("X-NX-Pairing", why)],
                );
                break;
            }
            let Some(info) = info.filter(|_| (is_tls || road.stays_on_this_pc()) && reader.buffer().is_empty()) else {
                let _ = write_simple_response(
                    &mut writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"A phone link needs HTTPS and the phone's details.",
                    false,
                    &[],
                );
                break;
            };
            writer.write_all(b"HTTP/1.1 200 OK\r\nX-NewExplorer-Tunnel: 1\r\nContent-Length: 0\r\n\r\n")?;
            writer.flush()?;
            drop(writer);
            phone_tunnel::park(reader.into_inner().conn, &config.phone_tunnels, &info);
            return Ok(());
        }

        // B76-03: with the shared password and the switch off, only the Companion's description is
        // served; the share needs this iPhone's own grant (pair it first) or the switch on.
        let answered_below = head.method == "OPTIONS" || (head.method == "GET" && head.path == "/_nx/v1/pairing/revoke");
        if verdict == Verdict::No && gate == Gate::PairingOnly && !answered_below {
            write_simple_response(
                &mut writer,
                403,
                "Forbidden",
                "text/plain; charset=utf-8",
                b"Pair this iPhone with the PC first (Trust this PC in NewExplorer). Other WebDAV apps need \"Allow other WebDAV apps (shared password)\" on in NewExplorer Companion.",
                false,
                &[(SHARE_HEADER, "pair")],
            )?;
            finish_denial(&mut reader, &mut writer, fixed_len)?;
            return Ok(());
        }
        let request_config = ServerConfig { gate, road, reach, root: Arc::new(RwLock::new(folder)), shared: Some(config.root.clone()), ..(*config).clone() };

        let started = std::time::Instant::now();
        let body_start = HttpInput::position(&reader);
        let (cont, payload_bytes) = match dispatch_request(
            &head,
            &mut reader,
            &mut writer,
            &request_config,
            uploads,
            copies,
            keep_alive,
            verdict,
        ) {
            Ok(done) => done,
            Err(e) => {
                // Build 58: a transfer piece that stops partway is logged, so a stall the iPhone
                // shows as "Waiting for data…" can be matched with what the PC saw.
                if head.method == "PUT" || head.header("range").is_some() || head.path.contains("/chunk") {
                    crate::nxlog::event("piece_error", head.header("x-nx-operation").unwrap_or(""),
                        serde_json::json!({"ms":started.elapsed().as_millis() as u64, "range":head.header("range").is_some(),"os":e.raw_os_error(),"kind":format!("{:?}",e.kind())}));
                }
                return Err(e);
            }
        };
        // Early rejections can occur before dispatch reads anything (e.g.
        // benchmark restrictions) or after a partial upload. Never drain a
        // completed body again or parse a rejected body as the next request.
        let remaining = HttpInput::remaining(&reader, body_start, fixed_len);
        if remaining != 0 {
            return finish_denial(&mut reader, &mut writer, remaining);
        }
        bytes_transferred = bytes_transferred.saturating_add(payload_bytes);
        if !cont || !keep_alive {
            break;
        }
    }
    // Explicit FIN before the cloned plain sockets are dropped on Windows.
    if let Conn::Plain(socket) = &mut writer {
        socket.flush()?;
        finish_write(socket.shutdown(Shutdown::Write))?;
    }
    writer.finish();
    Ok(())
}

/// Build 76 (NX076-09): what the iPhone is told about its pairing, as JSON. The code is shown only while
/// the request waits for an answer; a key is never sent back.
fn pairing_answer(view: Result<crate::trust::PeerView, crate::trust::TrustError>) -> (u16, &'static str, String) {
    use crate::trust::{PeerView, TrustError};
    match view {
        Ok(PeerView::Pending { code }) => (200, "OK", serde_json::json!({"state": "pending", "code": code}).to_string()),
        Ok(PeerView::Approved { paused }) => (200, "OK", serde_json::json!({"state": "approved", "paused": paused}).to_string()),
        Ok(PeerView::Revoked) | Err(TrustError::Refused) => (403, "Forbidden", serde_json::json!({"state": "revoked"}).to_string()),
        Ok(PeerView::Unknown) => (404, "Not Found", serde_json::json!({"state": "unknown"}).to_string()),
        Err(TrustError::Full) => (507, "Insufficient Storage", "Too many devices are listed on the PC.".to_string()),
        Err(_) => (500, "Internal Server Error", "The PC couldn't save this pairing.".to_string()),
    }
}

/// Build 76 review (B76-03): the secrets a request presents: a bearer token, a Basic password or
/// `X-NewExplorer-Token`.
fn presented_secrets(head: &HttpRequestHead) -> Vec<String> {
    let mut out = Vec::new();
    if let Some(auth) = head.header("authorization") {
        if let Some(bearer) = strip_prefix_ignore_ascii_case(auth.trim(), "bearer ") {
            out.push(bearer.trim().to_string());
        }
        if let Some(b64) = strip_prefix_ignore_ascii_case(auth.trim(), "basic ") {
            if let Some(pair) = base64_decode(b64.trim()).and_then(|d| String::from_utf8(d).ok()) {
                if let Some((_user, pass)) = pair.split_once(':') {
                    out.push(pass.to_string());
                }
            }
        }
    }
    if let Some(hdr) = head.header("x-newexplorer-token") {
        out.push(hdr.trim().to_string());
    }
    out
}

/// Build 76 review (B76-03): what this request may reach, or None (401). An iPhone's own grant opens
/// the share while its pairing is approved and connected; the cable session's grant only over the
/// cable; the shared password only pairing, unless "Allow other WebDAV apps (shared password)" is on.
fn authorize(head: &HttpRequestHead, config: &ServerConfig, road: Road) -> Option<Gate> {
    // Build 86: from outside only the grant of the same pairing whose certificate opened the door, whatever else this PC allows at home.
    if road == Road::Away {
        let visit = config.visit.as_ref()?;
        return presented_secrets(head).into_iter()
            .find(|g| config.phone_tunnels.grant_owner(g).is_some_and(|o| o.pairing_id == visit.pairing))
            .map(|grant| Gate::Grant { pairing_id: visit.pairing.clone(), grant });
    }
    match &config.auth {
        AuthMode::Anonymous => Some(Gate::Open),
        AuthMode::Basic { .. } => is_authorized(head, &config.auth).then_some(Gate::Open),
        AuthMode::Token(expected) => {
            let given = presented_secrets(head);
            for g in &given {
                if let Some(owner) = config.phone_tunnels.grant_owner(g) {
                    return Some(Gate::Grant { pairing_id: owner.pairing_id, grant: g.clone() });
                }
            }
            if road == Road::Cable {
                if let Some(g) = given.iter().find(|g| config.phone_tunnels.usb_session_live(g)) {
                    return Some(Gate::UsbSession(g.clone()));
                }
            }
            given.iter().any(|g| token_matches(g, expected)).then(|| {
                if config.shared_password.load(Ordering::Relaxed) { Gate::Shared } else { Gate::PairingOnly }
            })
        }
    }
}

fn is_authorized(head: &HttpRequestHead, mode: &AuthMode) -> bool {
    match mode {
        AuthMode::Anonymous => true,
        AuthMode::Token(expected) => {
            if let Some(auth) = head.header("authorization") {
                if let Some(bearer) = strip_prefix_ignore_ascii_case(auth.trim(), "bearer ") {
                    if token_matches(bearer, expected) {
                        return true;
                    }
                }
                if let Some(b64) = strip_prefix_ignore_ascii_case(auth.trim(), "basic ") {
                    if let Some(decoded) = base64_decode(b64.trim()) {
                        if let Ok(pair) = String::from_utf8(decoded) {
                            if let Some((_user, pass)) = pair.split_once(':') {
                                if token_matches(pass, expected) {
                                    return true;
                                }
                            }
                        }
                    }
                }
            }
            if let Some(hdr) = head.header("x-newexplorer-token") {
                if token_matches(hdr, expected) {
                    return true;
                }
            }
            false
        }
        AuthMode::Basic { username, password } => {
            let Some(auth) = head.header("authorization") else {
                return false;
            };
            let Some(b64) = strip_prefix_ignore_ascii_case(auth.trim(), "basic ") else {
                return false;
            };
            let Some(decoded) = base64_decode(b64.trim()) else {
                return false;
            };
            let Ok(pair) = String::from_utf8(decoded) else {
                return false;
            };
            let Some((u, p)) = pair.split_once(':') else {
                return false;
            };
            constant_time_eq(u.as_bytes(), username.as_bytes())
                && constant_time_eq(p.as_bytes(), password.as_bytes())
        }
    }
}

/// The pairing token is shown as `K7JK-8BAZ-577T`. Typed in lowercase, without the dashes or with
/// spaces, it still matches, because a phone keyboard makes the exact form tedious.
pub(crate) fn token_matches(given: &str, expected: &str) -> bool {
    fn plain(s: &str) -> Vec<u8> {
        s.bytes()
            .filter(|b| !matches!(b, b'-' | b' ' | b'\t'))
            .map(|b| b.to_ascii_uppercase())
            .collect()
    }
    let expected_plain = plain(expected);
    !expected_plain.is_empty() && constant_time_eq(&plain(given), &expected_plain)
}

fn strip_prefix_ignore_ascii_case<'a>(s: &'a str, prefix: &str) -> Option<&'a str> {
    if s.len() >= prefix.len() && s[..prefix.len()].eq_ignore_ascii_case(prefix) {
        Some(&s[prefix.len()..])
    } else {
        None
    }
}

// A new shared path or engine process requires a fresh session (`resource_stamp` in fs_ops).

/// Sent with 409/412 so the app can tell a refusal from other errors without reading the text.
const REFUSAL_HEADER: &str = "X-NX-Refusal";

thread_local! {
    /// Build 79 (NX079-03): the operation id of the request this thread is answering, so a refusal is logged
    /// with the copy it belongs to.
    static OPERATION: std::cell::RefCell<String> = const { std::cell::RefCell::new(String::new()) };
}

/// Build 84: the answer for a request that the one check has refused (`road::may`). It decides nothing itself.
fn refuse_request(
    head: &HttpRequestHead,
    reader: &mut BufReader<HttpInput>,
    writer: &mut Conn,
    config: &ServerConfig,
    keep_alive: bool,
) -> io::Result<(bool, u64)> {
    let text = "text/plain; charset=utf-8";
    if config.road == Road::Away { return refuse_outside(writer, false); }
    let Some(sub) = head.path.strip_prefix(road::API) else {
        write_simple_response(writer, 405, "Method Not Allowed", text, b"Method not allowed.", false, &[])?;
        return Ok((false, 0));
    };
    match (head.method.as_str(), sub) {
        // Build 80 (NX080-05): a trusted iPhone, the cable session and an open server may send a report.
        ("POST", "diagnostics/report") => {
            let _ = read_small_body(reader, head);
            write_simple_response(writer, 403, "Forbidden", "application/json", b"{\"error\":\"not_trusted\"}", keep_alive, &[])?;
            Ok((keep_alive, 0))
        }
        (_, "diagnostics/report") => {
            let _ = read_small_body(reader, head);
            write_simple_response(writer, 405, "Method Not Allowed", "application/json", b"{\"error\":\"post\"}", keep_alive, &[])?;
            Ok((keep_alive, 0))
        }
        // Before the body, and closed, so an unread body is never taken as the next request.
        ("POST", "companion/update") => {
            let (code, reason, words) = if config.self_update.is_none() {
                (404, "Not Found", NO_UPDATE_HERE)
            } else {
                (403, "Forbidden", "Connect the USB cable to update NewExplorer Companion.")
            };
            write_simple_response(writer, code, reason, text, words.as_bytes(), false, &[])?;
            Ok((false, 0))
        }
        // Build 85: the word is missing, or the iPhone isn't paired. Before the body, so nothing of the text is read.
        ("POST", "clipboard") => {
            write_simple_response(writer, 403, "Forbidden", "application/json", b"{\"error\":\"not_allowed\"}", false, &[])?;
            Ok((false, 0))
        }
        ("GET", "device") | (_, "away-key" | "away-key/done") => {
            let _ = read_small_body(reader, head);
            write_simple_response(writer, 403, "Forbidden", "application/json", b"{\"error\":\"not_trusted\"}", keep_alive, &[])?;
            Ok((keep_alive, 0))
        }
        ("GET", "pairing/revoke") => {
            let _ = read_small_body(reader, head);
            write_simple_response(writer, 400, "Bad Request", "application/json", b"{\"state\":\"invalid\"}", keep_alive, &[])?;
            Ok((keep_alive, 0))
        }
        (_, "copy") => {
            let _ = read_small_body(reader, head);
            write_simple_response(writer, 405, "Method Not Allowed", text, b"Use POST to start a copy.", keep_alive, &[])?;
            Ok((keep_alive, 0))
        }
        (_, sub) if sub.starts_with("copy/") => {
            let _ = read_small_body(reader, head);
            if sub["copy/".len()..].contains('/') {
                write_simple_response(writer, 404, "Not Found", text, b"No such copy here.", keep_alive, &[])?;
            } else {
                write_simple_response(writer, 405, "Method Not Allowed", text, b"Use GET or DELETE.", keep_alive, &[])?;
            }
            Ok((keep_alive, 0))
        }
        _ => unknown_endpoint(head, writer, keep_alive),
    }
}

/// Build 86: from outside NewExplorer looks and copies. Build 87: and so in every place without "everything". What changes or takes away
/// something that is there already is refused here, on the PC, whatever the app shows. DELETE and MOVE serve only a copy's own unfinished
/// file: it gets its real name, or it goes when the copy didn't work. A copy with a name that is taken is refused where it is served
/// (`replaces`).
fn only_adds(head: &HttpRequestHead, config: &ServerConfig) -> bool {
    let unfinished = |path: &str| {
        let (norm, full) = resolve_jailed_path(&config.current_root(), path).ok()?;
        let (folder, name) = norm.rsplit_once('/')?;
        // What isn't there any more is no reason to refuse: the answer is then "not found", as at home.
        (name.starts_with(UNFINISHED) && fs::symlink_metadata(full).map_or(true, |m| m.is_file())).then(|| folder.to_string())
    };
    match head.method.as_str() {
        "DELETE" => unfinished(&head.path).is_some(),
        "MOVE" => {
            let to = extract_destination_path(head.header("destination").unwrap_or(""));
            unfinished(&head.path).is_some_and(|folder| to.rsplit_once('/').is_some_and(|(other, _)| other == folder))
                && !replaces(config, &to, head.header("overwrite").is_none_or(|v| !v.trim().eq_ignore_ascii_case("F")), head.header("x-nx-dest-revision"))
        }
        "PUT" => !replaces(config, &head.path, true, None),
        // Only another WebDAV program asks for this one. The app's own copies inside this PC have a request of their own.
        "COPY" => head.header("destination").is_none_or(|to| {
            !replaces(config, &extract_destination_path(to), head.header("overwrite").is_none_or(|v| !v.trim().eq_ignore_ascii_case("F")), None)
        }),
        _ => true,
    }
}

/// This request would put something in the place of what is there.
fn replaces(config: &ServerConfig, path: &str, overwrite: bool, revision: Option<&str>) -> bool {
    revision.is_some() || overwrite && resolve_jailed_path(&config.current_root(), path).is_ok_and(|(_, p)| fs::symlink_metadata(p).is_ok())
}

/// The name of a file that the app hasn't finished yet begins with this.
const UNFINISHED: &str = ".NX-put-";
const ONLY_COPIES: &str = "From outside, NewExplorer only looks and copies. At home it can do this too.";

/// `keep_alive` only when the body was read, or there is none.
fn refuse_outside(writer: &mut Conn, keep_alive: bool) -> io::Result<(bool, u64)> {
    write_simple_response(writer, 403, "Forbidden", "text/plain; charset=utf-8", ONLY_COPIES.as_bytes(), keep_alive, &[(REFUSAL_HEADER, "away")])?;
    Ok((keep_alive, 0))
}

/// Build 87: the place of the request doesn't let it through. `keep_alive` as above.
fn refuse_place(writer: &mut Conn, head: &HttpRequestHead, config: &ServerConfig, keep_alive: bool) -> io::Result<(bool, u64)> {
    let (code, reason, word, words) = match config.reach {
        Reach { closed: Some(Closed::NotYours), .. } => (403, "Forbidden", "place-closed", "This PC doesn't open this folder for this device any more."),
        Reach { closed: Some(Closed::NotThere), .. } => (404, "Not Found", "place-gone", "This folder isn't on the PC now. Its drive may not be connected, or it was moved or deleted."),
        Reach { home, level, .. } if level < home => return refuse_outside(writer, keep_alive),
        Reach { level: Level::Add, .. } => (403, "Forbidden", "level", "In this folder of the PC, this device may look, copy and add. What is there already stays as it is."),
        _ => (403, "Forbidden", "level", "In this folder of the PC, this device may only look and copy."),
    };
    crate::nxlog::event("filesystem_error", head.header("x-nx-operation").unwrap_or(""), serde_json::json!({ "status": code, "reason": word }));
    write_simple_response(writer, code, reason, "text/plain; charset=utf-8", words.as_bytes(), keep_alive, &[(REFUSAL_HEADER, word)])?;
    Ok((keep_alive, 0))
}

const NO_UPDATE_HERE: &str = "This Companion can't be updated from the phone.";

fn unknown_endpoint(head: &HttpRequestHead, writer: &mut Conn, keep_alive: bool) -> io::Result<(bool, u64)> {
    // No handler consumed this body. A bodyless miss can still be reused.
    let keep_alive = keep_alive && head.content_length().unwrap_or(0) == 0
        && head.header("transfer-encoding").is_none();
    write_simple_response(
        writer,
        404,
        "Not Found",
        "text/plain; charset=utf-8",
        b"Unknown companion endpoint.",
        keep_alive,
        &[],
    )?;
    Ok((keep_alive, 0))
}

/// Returns `Ok((can_keep_alive, payload_bytes))` for keep-alive rotation accounting. `verdict` is the answer of the one check.
#[allow(clippy::too_many_arguments)]
fn dispatch_request(
    head: &HttpRequestHead,
    reader: &mut BufReader<HttpInput>,
    writer: &mut Conn,
    config: &ServerConfig,
    uploads: &UploadManager,
    copies: &Arc<crate::server_copy::CopyManager>,
    keep_alive: bool,
    verdict: Verdict,
) -> io::Result<(bool, u64)> {
    OPERATION.with(|o| *o.borrow_mut() = head.header("x-nx-operation").unwrap_or("").to_string());
    let may = verdict == Verdict::Yes;
    // Before the guard of the folder, so that a place that is closed or gone is said as that, and not as another folder.
    if verdict == Verdict::NotInThisPlace && (config.fast_extensions || !head.path.starts_with(road::API)) { return refuse_place(writer, head, config, false); }
    let snapshot;
    let config = if head.header("x-nx-bench").is_some() {
        // Build 83 (section 6, rule 7): bench-v1 was removed; never let a stale X-NX-Bench header touch the shared folder.
        write_simple_response(writer, 404, "Not Found", "text/plain", b"Tests are not offered on this PC.", false, &[(REFUSAL_HEADER, "bench-closed")])?;
        return Ok((false, 0));
    } else if let Some(pinned) = head.header("x-nx-root") {
        let root = config.current_root();
        if pinned != resource_stamp(&root,None) {
            crate::nxlog::event("root_changed",head.header("x-nx-operation").unwrap_or(""),serde_json::json!({}));
            write_simple_response(writer,409,"Conflict","text/plain",b"Shared folder changed. Reconnect to the PC.",false,&[(REFUSAL_HEADER,"root-changed")])?;
            return Ok((false,0));
        }
        snapshot = ServerConfig { root: Arc::new(RwLock::new(root)), ..config.clone() };
        &snapshot
    } else { config };
    // Fast Companion extensions under `/_nx/v1/`
    if head.path.starts_with("/_nx/v1/") {
        if !config.fast_extensions {
            write_simple_response(
                writer,
                404,
                "Not Found",
                "text/plain; charset=utf-8",
                b"Fast companion extensions are disabled.",
                false,
                &[],
            )?;
            return Ok((false, 0));
        }
        if !may {
            return refuse_request(head, reader, writer, config, keep_alive);
        }
        return handle_fast_api(head, reader, writer, config, uploads, copies, keep_alive);
    }

    if !may {
        return refuse_request(head, reader, writer, config, keep_alive);
    }
    if config.reach.only_adds() && !only_adds(head, config) { return refuse_place(writer, head, config, false); }
    match head.method.as_str() {
        "OPTIONS" => {
            let _ = read_small_body(reader, head);
            let root_stamp = resource_stamp(&config.current_root(),None);
            let root_id = stable_root_id(&config.current_root());
            let capabilities = config.feature_list().join(",");
            let mut extra: Vec<(&str, &str)> = vec![
                ("DAV", "1, 2"),
                (
                    "Allow",
                    "OPTIONS, GET, HEAD, PUT, DELETE, MKCOL, MOVE, COPY, PROPFIND",
                ),
                ("Accept-Ranges", "bytes"),
                ("MS-Author-Via", "DAV"),
            ];
            if config.fast_extensions {
                extra.push(("X-NewExplorer-Companion", "1"));
                extra.push(("X-NX-Root", root_stamp.as_str()));
                extra.push(("X-NewExplorer-Version", COMPANION_VERSION));
                extra.push(("X-NewExplorer-Build", crate::self_update::build_name()));
                extra.push(("X-NewExplorer-Capabilities", capabilities.as_str()));
                // Build 75 (NX075-03): stable ids beside the per-process X-NX-Root stamp.
                if !config.peer_id.is_empty() {
                    extra.push(("X-NX-Peer-Id", config.peer_id.as_str()));
                }
                extra.push(("X-NX-Root-Id", root_id.as_str()));
            }
            write_simple_response(writer, 200, "OK", "text/plain", b"", keep_alive, &extra)?;
            Ok((keep_alive, 0))
        }
        "PROPFIND" => {
            let _ = read_small_body(reader, head);
            handle_propfind(head, writer, config, keep_alive)?;
            Ok((keep_alive, 0))
        }
        "GET" | "HEAD" => {
            let _ = read_small_body(reader, head);
            handle_get_or_head(head, writer, config, keep_alive)
        }
        "PUT" => handle_webdav_put(head, reader, writer, config, keep_alive),
        "MKCOL" => {
            let _ = read_small_body(reader, head);
            match create_dir(&config.current_root(), &head.path) {
                Ok(()) => write_simple_response(
                    writer,
                    201,
                    "Created",
                    "text/plain",
                    b"",
                    keep_alive,
                    &[],
                )?,
                Err(e) => write_fs_error(writer, e, keep_alive)?,
            }
            Ok((keep_alive, 0))
        }
        "DELETE" => {
            let _ = read_small_body(reader, head);
            if let Some(expected) = head.header("x-nx-revision") {
                let current = resolve_jailed_path(&config.current_root(),&head.path).ok()
                    .and_then(|(_,p)|fs::symlink_metadata(&p).ok().map(|m|resource_stamp(&p,Some(&m))));
                if current.as_deref() != Some(expected) {
                    write_simple_response(writer,412,"Precondition Failed","text/plain",b"Source changed. Original kept.",false,&[])?;
                    return Ok((false,0));
                }
            }
            match remove_item(&config.current_root(), &head.path) {
                Ok(()) => write_simple_response(
                    writer,
                    204,
                    "No Content",
                    "text/plain",
                    b"",
                    keep_alive,
                    &[],
                )?,
                Err(e) => write_fs_error(writer, e, keep_alive)?,
            }
            Ok((keep_alive, 0))
        }
        "MOVE" | "COPY" => {
            let _ = read_small_body(reader, head);
            let Some(dest_hdr) = head.header("destination") else {
                write_simple_response(
                    writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Missing Destination header.",
                    keep_alive,
                    &[],
                )?;
                return Ok((keep_alive, 0));
            };
            let dest_path = extract_destination_path(dest_hdr);
            let overwrite = !config.reach.only_adds() && head
                .header("overwrite")
                .map(|v| !v.trim().eq_ignore_ascii_case("F"))
                .unwrap_or(true);
            // A present but malformed revision is an error, never treated as absent.
            let dest_revision = head.header("x-nx-dest-revision").map(str::trim);
            if dest_revision.is_some_and(|v| head.method != "MOVE" || !is_revision(v)) {
                write_simple_response(
                    writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Invalid X-NX-Dest-Revision.",
                    keep_alive,
                    &[],
                )?;
                return Ok((keep_alive, 0));
            }
            // Build 83 (third review): a move can name the version of the file it was asked for, as DELETE does.
            if let Some(expected) = head.header("x-nx-revision").filter(|_| head.method == "MOVE") {
                let current = resolve_jailed_path(&config.current_root(), &head.path).ok()
                    .and_then(|(_, p)| fs::symlink_metadata(&p).ok().map(|m| resource_stamp(&p, Some(&m))));
                if !current.is_some_and(|now| now.eq_ignore_ascii_case(expected.trim())) {
                    write_simple_response(
                        writer,
                        412,
                        "Precondition Failed",
                        "text/plain; charset=utf-8",
                        b"The file changed on the PC before it was moved. Nothing was moved.",
                        keep_alive,
                        &[(REFUSAL_HEADER, "source-changed")],
                    )?;
                    return Ok((keep_alive, 0));
                }
            }
            let res = if head.method == "MOVE" {
                move_item_expecting(&config.current_root(), &head.path, &dest_path, overwrite, dest_revision)
            } else {
                copy_item(&config.current_root(), &head.path, &dest_path, overwrite, &|replaces| config.why_not(if replaces { Level::All } else { Level::Add }))
            };
            match res {
                Ok(existed) => {
                    let (code, reason) = if existed {
                        (204, "No Content")
                    } else {
                        (201, "Created")
                    };
                    write_simple_response(writer, code, reason, "text/plain", b"", keep_alive, &[])?;
                }
                Err(e) => write_fs_error(writer, e, keep_alive)?,
            }
            Ok((keep_alive, 0))
        }
        _ => refuse_request(head, reader, writer, config, keep_alive),
    }
}

#[allow(clippy::too_many_arguments)]
fn handle_fast_api(
    head: &HttpRequestHead,
    reader: &mut BufReader<HttpInput>,
    writer: &mut Conn,
    config: &ServerConfig,
    uploads: &UploadManager,
    copies: &Arc<crate::server_copy::CopyManager>,
    keep_alive: bool,
) -> io::Result<(bool, u64)> {
    let sub = &head.path["/_nx/v1/".len()..];

    if head.method == "POST" && sub == "transfer/status" {
        let _ = read_small_body(reader, head);
        let ok = config.phone_transfers.lock().unwrap().update(&head.query);
        write_simple_response(writer, if ok { 200 } else { 400 }, if ok { "OK" } else { "Bad Request" },
            "application/json", if ok { b"{}" } else { b"{\"error\":\"invalid transfer status\"}" }, keep_alive, &[])?;
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "caps" {
        let _ = read_small_body(reader, head);
        let features = config
            .feature_list()
            .iter()
            .map(|f| json_escape(f))
            .collect::<Vec<_>>()
            .join(",");
        let rules = match &config.gate {
            Gate::Grant { pairing_id, grant } => config.phone_tunnels.rules_of(pairing_id, grant),
            _ => None,
        };
        let shared = config.shared_root();
        let places = rules.map_or(serde_json::Value::Null, |r| r.named(&shared).into_iter().map(|(id, name, _)| {
            let (level, home) = (r.level(&id, &shared, config.road), r.at_home(&id, &shared));
            serde_json::json!({ "id": id, "name": name, "level": level.word(), "home": home.word() })
        }).collect());
        let body = format!(
            "{{\"protocol\":1,\"version\":{},\"hostname\":{},\"root_name\":{},\"peer_id\":{},\"root_id\":{},\"max_streams\":{},\"chunk_size\":{},\"features\":[{}],\"allowed\":[{}],\"road\":\"{}\",\"place\":{},\"level\":\"{}\",\"home\":\"{}\",\"places\":{places}}}",
            json_escape(COMPANION_VERSION),
            json_escape(&config.hostname),
            json_escape(&config.current_root_name()),
            if config.peer_id.is_empty() { "null".to_string() } else { json_escape(&config.peer_id) },
            json_escape(&stable_root_id(&config.current_root())),
            config.max_streams,
            DEFAULT_UPLOAD_CHUNK_SIZE,
            features,
            config.words(&config.gate).iter().map(|w| json_escape(w.word())).collect::<Vec<_>>().join(","),
            config.road.word(),
            json_escape(&config.reach.place),
            config.reach.level.word(),
            config.reach.home.word()
        );
        write_simple_response(
            writer,
            200,
            "OK",
            "application/json; charset=utf-8",
            body.as_bytes(),
            keep_alive,
            &[],
        )?;
        return Ok((keep_alive, 0));
    }

    // Build 85: what this PC is, for the page of this PC on a paired iPhone. Nothing of it is written anywhere.
    if head.method == "GET" && sub == "device" {
        let _ = read_small_body(reader, head);
        let local = writer.with_socket(|s| s.local_addr().ok());
        // Build 86: about Away only to a paired iPhone, and the address only to one that is allowed in from outside.
        let away = match &config.gate {
            Gate::Grant { pairing_id, .. } => config.away.for_phone(config.words(&config.gate).contains(&Word::Away), config.phone_tunnels.has_away_key(pairing_id)),
            _ => None,
        };
        let body = crate::device::answer(&config.this_pc(), &config.hostname,
            crate::device::link(config.road, local), crate::self_update::build_name(), away);
        write_simple_response(writer, 200, "OK", "application/json; charset=utf-8", body.to_string().as_bytes(), keep_alive, &[("Cache-Control", "no-store")])?;
        return Ok((keep_alive, 0));
    }

    // Build 86: how a paired iPhone gets its key for the way in from outside, only at home (`away/keys.rs`).
    if sub == "away-key" || sub == "away-key/done" {
        let _ = read_small_body(reader, head);
        let Gate::Grant { pairing_id, .. } = &config.gate else { return refuse_request(head, reader, writer, config, keep_alive) };
        let (away, phones) = (&config.away, &config.phone_tunnels);
        let number = crate::clipboard::clean_id(head.header("x-nx-item"));
        let key = head.header("x-nx-away-key").and_then(crate::away::keys::clean_public_key);
        let answer = match (head.method.as_str(), number, key) {
            _ if !away.built() => Err(crate::away::AwayError::NotBuilt),
            ("DELETE", None, _) => phones.change_word("deny", pairing_id, Word::Away.word()).map_err(|_| crate::away::AwayError::NotSaved)
                .map(|()| { away.forget_question(pairing_id); serde_json::json!({ "state": "off" }) }),
            ("DELETE", Some(n), _) => { away.key_cancelled(phones, pairing_id, &n); Ok(serde_json::json!({ "state": "cancelled" })) }
            ("GET", Some(n), _) => Ok(away.key_state(phones, pairing_id, &n)),
            ("POST", Some(n), _) if sub == "away-key/done" => away.key_done(phones, pairing_id, &n),
            ("POST", Some(n), Some(key)) => away.key_asked(phones, pairing_id, &n, &key),
            _ => Err(crate::away::AwayError::NoQuestion),
        };
        let (code, body) = match answer {
            Ok(body) => (200, body),
            Err(e) => (match e {
                crate::away::AwayError::NotBuilt => 404,
                crate::away::AwayError::OtherKey => 409,
                crate::away::AwayError::NoQuestion => 400,
                _ => 500,
            }, serde_json::json!({ "error": "away_key" })),
        };
        write_simple_response(writer, code, http_reason(code), "application/json; charset=utf-8", body.to_string().as_bytes(), keep_alive, &[("Cache-Control", "no-store")])?;
        return Ok((keep_alive, 0));
    }

    // Build 85: text from this iPhone. The word was checked before a byte of it was read.
    if head.method == "POST" && sub == "clipboard" {
        let body = read_small_body(reader, head);
        let refused = |writer: &mut Conn, code, reason, word: &str, keep| {
            write_simple_response(writer, code, reason, "application/json", serde_json::json!({ "error": word }).to_string().as_bytes(), keep, &[])
        };
        let Ok(body) = body else {
            refused(writer, 413, "Payload Too Large", crate::clipboard::Refused::TooLong.word(), false)?;
            return Ok((false, 0));
        };
        let Gate::Grant { pairing_id, grant } = &config.gate else { return refuse_request(head, reader, writer, config, keep_alive) };
        match (crate::clipboard::clean_id(head.header("x-nx-item")), crate::clipboard::check(&body)) {
            (Some(id), Ok(text)) => {
                if !config.phone_tunnels.text_from_phone(pairing_id, grant, &id, text) {
                    refused(writer, 403, "Forbidden", "not_allowed", keep_alive)?;
                    return Ok((keep_alive, 0));
                }
                write_simple_response(writer, 200, "OK", "application/json", b"{\"ok\":true}", keep_alive, &[])?;
            }
            (None, _) => refused(writer, 400, "Bad Request", "no_number", keep_alive)?,
            (_, Err(e)) => refused(writer, if e == crate::clipboard::Refused::TooLong { 413 } else { 400 }, "Bad Request", e.word(), keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    // Build 80 (NX080-05): Send report from the iPhone. A trusted iPhone, the cable session and an open server may;
    // the shared password may not. The answer has numbers only and never the folder's path.
    if head.method == "POST" && sub == "diagnostics/report" {
        let Ok(body) = read_small_body(reader, head) else {
            write_simple_response(writer, 413, "Payload Too Large", "application/json", b"{\"error\":\"too_large\"}", false, &[])?;
            return Ok((false, 0));
        };
        let number = crate::clipboard::clean_id(head.header("x-nx-item"));
        let (code, answer) = crate::report::from_phone(&body, number.as_deref(), config.road);
        let reason = match code { 200 => "OK", 400 => "Bad Request", 409 => "Conflict", 429 => "Too Many Requests", 507 => "Insufficient Storage", _ => "Error" };
        write_simple_response(writer, code, reason, "application/json; charset=utf-8", answer.to_string().as_bytes(), keep_alive, &[])?;
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "diagnostics" {
        let _ = read_small_body(reader, head);
        // Same records as the PC's own export: fixed stages and numbers only, no paths or names.
        match crate::nxlog::export_text() {
            Ok(text) => write_simple_response(writer, 200, "OK", "application/x-ndjson; charset=utf-8",
                text.as_bytes(), keep_alive, &[])?,
            Err(_) => write_simple_response(writer, 503, "Service Unavailable", "application/json",
                b"{\"error\":\"diagnostics unavailable\"}", keep_alive, &[])?,
        }
        crate::nxlog::event("diagnostics_sent", "", serde_json::json!({}));
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "list" {
        let _ = read_small_body(reader, head);
        let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
        match list_directory(&config.current_root(), target) {
            Ok(entries) => {
                use std::fmt::Write as _;
                // Build 87: and what may be done here, so that the app shows it right after it was changed on the PC.
                let mut json = format!("{{\"level\":\"{}\",\"home\":\"{}\",\"entries\":[", config.reach.level.word(), config.reach.home.word());
                for (i, e) in entries.iter().enumerate() {
                    if i > 0 {
                        json.push(',');
                    }
                    let mtime = mtime_epoch(e.modified)
                        .map(|t| format!("{t:.3}"))
                        .unwrap_or_else(|| "null".to_string());
                    let _ = write!(
                        json,
                        "{{\"name\":{},\"is_dir\":{},\"size\":{},\"mtime\":{}}}",
                        json_escape(&e.name),
                        if e.is_dir { "true" } else { "false" },
                        e.size,
                        mtime
                    );
                }
                json.push_str("]}");
                write_simple_response(
                    writer,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    json.as_bytes(),
                    keep_alive,
                    &[],
                )?;
            }
            Err(e) => write_fs_error(writer, e, keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "stat" {
        let _ = read_small_body(reader, head);
        let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
        let want_sha = head
            .query
            .get("sha256")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        let root_dir = config.current_root();
        match stat_entry(&root_dir, target) {
            Ok(entry) => {
                let mut rev_out: Option<String> = None;
                let sha_field = if want_sha && !entry.is_dir {
                    let (_, full_path) = match resolve_jailed_path(&root_dir, target) {
                        Ok(pair) => pair,
                        Err(e) => {
                            write_fs_error(writer, e, keep_alive)?;
                            return Ok((keep_alive, 0));
                        }
                    };
                    let sym_before = match fs::symlink_metadata(&full_path) {
                        Ok(m) => m,
                        Err(e) => {
                            write_fs_error(writer, FsError::from(e), keep_alive)?;
                            return Ok((keep_alive, 0));
                        }
                    };
                    if sym_before.file_type().is_symlink() {
                        write_fs_error(writer, FsError::Forbidden(said("Symbolic links are unsupported.")), keep_alive)?;
                        return Ok((keep_alive, 0));
                    }
                    let mut f = match File::open(&full_path) {
                        Ok(f) => f,
                        Err(e) => {
                            write_fs_error(writer, FsError::from(e), keep_alive)?;
                            return Ok((keep_alive, 0));
                        }
                    };
                    let meta_before = match f.metadata() {
                        Ok(m) => m,
                        Err(e) => {
                            write_fs_error(writer, FsError::from(e), keep_alive)?;
                            return Ok((keep_alive, 0));
                        }
                    };
                    let rev_before = resource_stamp(&full_path, Some(&meta_before));
                    let rev_sym = resource_stamp(&full_path, Some(&sym_before));
                    if rev_before != rev_sym
                        || head.header("x-nx-revision").is_some_and(|want| !want.trim().eq_ignore_ascii_case(&rev_before))
                    {
                        write_simple_response(
                            writer,
                            412,
                            "Precondition Failed",
                            "text/plain; charset=utf-8",
                            b"The source changed during download.",
                            false,
                            &[],
                        )?;
                        return Ok((false, 0));
                    }
                    match sha256_reader_until(&mut f, || {
                        copies.is_shutting_down() || config.why_not(Level::Look).is_some() || peer_disconnected(writer)
                    }) {
                        Ok((hex, hashed_len)) => {
                            let fd_after = match f.metadata() {
                                Ok(m) => m,
                                Err(e) => {
                                    write_fs_error(writer, FsError::from(e), keep_alive)?;
                                    return Ok((keep_alive, 0));
                                }
                            };
                            let sym_after = match fs::symlink_metadata(&full_path) {
                                Ok(m) => m,
                                Err(e) => {
                                    write_fs_error(writer, FsError::from(e), keep_alive)?;
                                    return Ok((keep_alive, 0));
                                }
                            };
                            if hashed_len != fd_after.len()
                                || resource_stamp(&full_path, Some(&fd_after)) != rev_before
                                || resource_stamp(&full_path, Some(&sym_after)) != rev_before
                            {
                                write_simple_response(
                                    writer,
                                    412,
                                    "Precondition Failed",
                                    "text/plain; charset=utf-8",
                                    b"The source changed during download.",
                                    false,
                                    &[],
                                )?;
                                return Ok((false, 0));
                            }
                            rev_out = Some(rev_before);
                            json_escape(&hex)
                        }
                        Err(e) if e.kind() == io::ErrorKind::Interrupted => {
                            return Ok((false, 0));
                        }
                        Err(e) => {
                            write_fs_error(writer, FsError::from(e), keep_alive)?;
                            return Ok((keep_alive, 0));
                        }
                    }
                } else {
                    "null".to_string()
                };
                let mtime = mtime_epoch(entry.modified)
                    .map(|t| format!("{t:.3}"))
                    .unwrap_or_else(|| "null".to_string());
                let rev_field = rev_out.as_deref().map(json_escape).unwrap_or_else(|| "null".to_string());
                let json = format!(
                    "{{\"name\":{},\"path\":{},\"is_dir\":{},\"size\":{},\"mtime\":{},\"sha256\":{},\"revision\":{}}}",
                    json_escape(&entry.name),
                    json_escape(&entry.rel_path),
                    if entry.is_dir { "true" } else { "false" },
                    entry.size,
                    mtime,
                    sha_field,
                    rev_field
                );
                let mut extra: Vec<(&str, &str)> = Vec::new();
                if let Some(ref rev) = rev_out {
                    extra.push(("X-NX-Revision", rev.as_str()));
                }
                write_simple_response(
                    writer,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    json.as_bytes(),
                    keep_alive,
                    &extra,
                )?;
            }
            Err(e) => write_fs_error(writer, e, keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "measure" {
        let _ = read_small_body(reader, head);
        let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
        match measure_directory(&config.current_root(), target) {
            Ok(m) => {
                let json = format!(
                    "{{\"bytes\":{},\"files\":{},\"folders\":{},\"complete\":{}}}",
                    m.bytes, m.files, m.folders, m.complete
                );
                write_simple_response(
                    writer,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    json.as_bytes(),
                    keep_alive,
                    &[],
                )?;
            }
            Err(e) => write_fs_error(writer, e, keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "search" {
        let _ = read_small_body(reader, head);
        let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
        let q = head.query.get("q").map(|s| s.as_str()).unwrap_or("");
        let hidden = head
            .query
            .get("hidden")
            .map(|v| v == "1" || v.eq_ignore_ascii_case("true"))
            .unwrap_or(false);
        let limit = head
            .query
            .get("limit")
            .and_then(|v| v.parse::<usize>().ok())
            .unwrap_or(500);
        match search_files(&config.current_root(), target, q, hidden, limit) {
            Ok(hits) => {
                use std::fmt::Write as _;
                let mut json = String::from("{\"results\":[");
                for (i, h) in hits.iter().enumerate() {
                    if i > 0 {
                        json.push(',');
                    }
                    let mtime = mtime_epoch(h.modified)
                        .map(|t| format!("{t:.3}"))
                        .unwrap_or_else(|| "null".to_string());
                    let _ = write!(
                        json,
                        "{{\"name\":{},\"parent\":{},\"is_dir\":{},\"size\":{},\"mtime\":{}}}",
                        json_escape(&h.name),
                        json_escape(&h.parent_rel),
                        if h.is_dir { "true" } else { "false" },
                        h.size,
                        mtime
                    );
                }
                json.push_str("]}");
                write_simple_response(
                    writer,
                    200,
                    "OK",
                    "application/json; charset=utf-8",
                    json.as_bytes(),
                    keep_alive,
                    &[],
                )?;
            }
            Err(e) => write_fs_error(writer, e, keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    if head.method == "GET" && sub == "thumb" {
        let _ = read_small_body(reader, head);
        return handle_thumbnail(head, writer, config, keep_alive);
    }

    if head.method == "GET" && sub == "preview" {
        let _ = read_small_body(reader, head);
        return handle_preview(head, writer, config, keep_alive);
    }

    if head.method == "POST" && sub == "companion/update" {
        return handle_companion_update(head, reader, writer, config);
    }

    // Build 83 (section 2): PC-side file copy between two folders in the same share.
    if head.method == "POST" && sub == "copy" {
        let body = read_small_body(reader, head)?;
        let Ok(v) = serde_json::from_slice::<serde_json::Value>(&body) else {
            write_simple_response(writer, 400, "Bad Request", "text/plain; charset=utf-8",
                                  b"Invalid JSON body.", keep_alive, &[])?;
            return Ok((keep_alive, 0));
        };
        let (Some(id), Some(from), Some(to)) = (v["id"].as_str(), v["from"].as_str(), v["to"].as_str()) else {
            write_simple_response(writer, 400, "Bad Request", "text/plain; charset=utf-8",
                                  b"Missing id, from, or to.", keep_alive, &[])?;
            return Ok((keep_alive, 0));
        };
        let overwrite = match v.get("overwrite") {
            None | Some(serde_json::Value::Null) => false,
            Some(serde_json::Value::Bool(b)) => *b,
            Some(_) => {
                write_simple_response(writer, 400, "Bad Request", "text/plain; charset=utf-8",
                                      b"Invalid overwrite flag.", keep_alive, &[])?;
                return Ok((keep_alive, 0));
            }
        };
        let revision = match v.get("revision") {
            None | Some(serde_json::Value::Null) => None,
            Some(serde_json::Value::String(s)) => Some(s.as_str()),
            Some(_) => {
                write_simple_response(writer, 400, "Bad Request", "text/plain; charset=utf-8",
                                      b"Invalid revision.", keep_alive, &[])?;
                return Ok((keep_alive, 0));
            }
        };
        if config.reach.only_adds() && replaces(config, to, overwrite, revision) { return refuse_place(writer, head, config, keep_alive); }
        let overwrite = overwrite && !config.reach.only_adds();
        let needs = if overwrite { Level::All } else { Level::Add };
        let owner = config.gate.client_owner();
        let live_cfg = config.clone();
        let op = head.header("x-nx-operation").unwrap_or("");
        match copies.start_copy_in(
            config.reach.place.is_empty() || config.reach.place == crate::rules::SHARED,
            id,
            &owner,
            &config.current_root(),
            from,
            to,
            overwrite,
            revision,
            op,
            Arc::new(move || live_cfg.why_not(needs)),
        ) {
            Ok(snap) => {
                if snap.state == "failed" {
                    let code = snap.status.unwrap_or(500);
                    let reason = http_reason(code);
                    let mut extra: Vec<(&str, &str)> = Vec::new();
                    if let Some(r) = snap.refusal {
                        extra.push((REFUSAL_HEADER, r));
                    }
                    let msg = snap.error.as_deref().unwrap_or("Copy failed.");
                    write_simple_response(writer, code, reason, "text/plain; charset=utf-8",
                                          msg.as_bytes(), keep_alive, &extra)?;
                } else {
                    let (code, reason) = if snap.state == "done" || snap.state == "cancelled" {
                        (200, "OK")
                    } else {
                        (202, "Accepted")
                    };
                    let json = snap.to_json().to_string();
                    write_simple_response(writer, code, reason, "application/json; charset=utf-8",
                                          json.as_bytes(), keep_alive, &[])?;
                }
            }
            Err(err) => {
                crate::nxlog::failed_at("pc_copy_failed", op, err.at, serde_json::json!({"status":err.status,"os":err.os,"reason":err.reason()}));
                let mut extra: Vec<(&str, &str)> = Vec::new();
                if let Some(r) = err.refusal {
                    extra.push((REFUSAL_HEADER, r));
                }
                write_simple_response(writer, err.status, http_reason(err.status), "text/plain; charset=utf-8",
                                      err.message.as_bytes(), keep_alive, &extra)?;
            }
        }
        return Ok((keep_alive, 0));
    }

    if let Some(id) = sub.strip_prefix("copy/") {
        let _ = read_small_body(reader, head);
        let owner = config.gate.client_owner();
        match head.method.as_str() {
            "GET" => match copies.get_status(id, &owner) {
                Some(snap) => {
                    let json = snap.to_json().to_string();
                    write_simple_response(writer, 200, "OK", "application/json; charset=utf-8",
                                          json.as_bytes(), keep_alive, &[])?;
                }
                None => write_simple_response(writer, 404, "Not Found", "text/plain; charset=utf-8",
                                              b"No such copy here.", keep_alive, &[])?,
            },
            // `known=1`: this PC can have had the copy before.
            "DELETE" => match copies.cancel_copy(id, &owner, head.query.contains_key("known")) {
                Some(snap) => {
                    let json = snap.to_json().to_string();
                    write_simple_response(writer, 200, "OK", "application/json; charset=utf-8",
                                          json.as_bytes(), keep_alive, &[])?;
                }
                None => write_simple_response(writer, 404, "Not Found", "text/plain; charset=utf-8",
                                              b"No such copy here.", keep_alive, &[])?,
            },
            _ => return refuse_request(head, reader, writer, config, keep_alive),
        }
        return Ok((keep_alive, 0));
    }

    if head.method == "POST" && sub == "upload/init" {
        let body = read_small_body(reader, head)?;
        let text = String::from_utf8_lossy(&body);
        let Some(obj) = parse_flat_json_object(&text) else {
            write_simple_response(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"Invalid JSON body.",
                keep_alive,
                &[],
            )?;
            return Ok((keep_alive, 0));
        };
        let Some(JsonVal::Str(path)) = obj.get("path") else {
            write_simple_response(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"Missing path.",
                keep_alive,
                &[],
            )?;
            return Ok((keep_alive, 0));
        };
        let size = match obj.get("size") {
            Some(JsonVal::Int(n)) if *n >= 0 => *n as u64,
            _ => {
                write_simple_response(
                    writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Missing or invalid size.",
                    keep_alive,
                    &[],
                )?;
                return Ok((keep_alive, 0));
            }
        };
        let overwrite = matches!(obj.get("overwrite"), Some(JsonVal::Bool(true)));
        // A present but malformed revision is an error, never treated as absent.
        let revision = match obj.get("revision") {
            None => None,
            Some(JsonVal::Str(v)) if is_revision(v.trim()) => Some(v.trim()),
            Some(_) => {
                write_simple_response(
                    writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Invalid revision.",
                    keep_alive,
                    &[],
                )?;
                return Ok((keep_alive, 0));
            }
        };
        if config.reach.only_adds() && replaces(config, path, overwrite, revision) { return refuse_place(writer, head, config, keep_alive); }
        let overwrite = overwrite && !config.reach.only_adds();
        crate::nxlog::event("upload_init",head.header("x-nx-operation").unwrap_or(""),serde_json::json!({"expected":size,"overwrite":overwrite,"pinned":revision.is_some()}));
        match uploads.init_upload_expecting(&config.current_root(), path, size, overwrite, revision) {
            Ok(id) => {
                let op = head.header("x-nx-operation").unwrap_or("");
                uploads.set_operation(&id, op);
                let local_addr = writer.with_socket(|s| s.local_addr().ok());
                let (net_kind, link_mbps) = crate::nxlog::pc_network_info(config.road, local_addr);
                uploads.set_network(&id, net_kind, link_mbps, config.road, local_addr);
                crate::nxlog::event("pc_network", op, serde_json::json!({"kind": net_kind, "link_mbps": link_mbps}));
                let json = format!(
                    "{{\"id\":{},\"chunk_size\":{},\"max_streams\":{}}}",
                    json_escape(&id),
                    DEFAULT_UPLOAD_CHUNK_SIZE,
                    config.max_streams
                );
                write_simple_response(
                    writer,
                    201,
                    "Created",
                    "application/json; charset=utf-8",
                    json.as_bytes(),
                    keep_alive,
                    &[],
                )?;
            }
            Err(e) => write_fs_error(writer, e, keep_alive)?,
        }
        return Ok((keep_alive, 0));
    }

    if let Some(rest) = sub.strip_prefix("upload/") {
        // Build 87: an upload belongs to the place in which it began, so no other place can end it with its own level.
        if !config.reach.place.is_empty() && !uploads.is_in(rest.split('/').next().unwrap_or(""), &config.current_root()) {
            write_simple_response(writer, 404, "Not Found", "text/plain; charset=utf-8", b"No such upload here.", false, &[])?;
            return Ok((false, 0));
        }
        // Build 75 (NX075-04): what this Companion has of an upload, so a sender that lost its route or
        // the commit's answer sends only what is missing, or learns that the file is already published.
        if head.method == "GET" && rest.ends_with("/status") {
            let _ = read_small_body(reader, head);
            let id = &rest[..rest.len() - "/status".len()];
            match uploads.upload_status(id) {
                Some(status) => {
                    let body = status.to_json().to_string();
                    write_simple_response(writer, 200, "OK", "application/json; charset=utf-8", body.as_bytes(), keep_alive, &[])?;
                }
                None => write_simple_response(writer, 404, "Not Found", "text/plain; charset=utf-8",
                                              b"No such upload here.", keep_alive, &[])?,
            }
            return Ok((keep_alive, 0));
        }
        if head.method == "POST" && rest.ends_with("/commit") {
            let id = &rest[..rest.len() - "/commit".len()];
            let body = read_small_body(reader, head)?;
            let text = String::from_utf8_lossy(&body);
            let want_sha = parse_flat_json_object(&text).and_then(|m| match m.get("sha256") {
                Some(JsonVal::Str(s)) => Some(s.clone()),
                _ => None,
            });
            // Build 86: "Replace" was chosen at home and the copy goes on from outside. It stays open, so it can end at home.
            // Build 87: the same when the rule of the place got narrower meanwhile.
            let needs = if uploads.replaces(id) { Level::All } else { Level::Add };
            if config.reach.level < needs { return refuse_place(writer, head, config, keep_alive); }
            let op = head.header("x-nx-operation").unwrap_or("");
            let timer=std::time::Instant::now();
            crate::nxlog::event("commit_hash",op,serde_json::json!({}));
            // B76-03: published only while the sender's access still holds.
            let result=uploads.commit_upload_if(id, want_sha.as_deref(), &|| config.why_not(needs));
            crate::nxlog::event(if result.is_ok() {"committed"} else {"commit_failed"},op,
                serde_json::json!({"ms":timer.elapsed().as_millis() as u64,"bytes":result.as_ref().ok().map(|r|r.0)}));
            match result {
                Ok((size, sha256)) => {
                    let json = format!(
                        "{{\"ok\":true,\"size\":{},\"sha256\":{}}}",
                        size,
                        json_escape(&sha256)
                    );
                    write_simple_response(
                        writer,
                        200,
                        "OK",
                        "application/json; charset=utf-8",
                        json.as_bytes(),
                        keep_alive,
                        &[],
                    )?;
                }
                Err(e) => write_fs_error(writer, e, keep_alive)?,
            }
            return Ok((keep_alive, 0));
        }

        if head.method == "PUT" && !rest.contains('/') {
            let id = rest;
            let Some(offset) = head.query.get("offset").and_then(|v| v.parse::<u64>().ok()) else {
                write_simple_response(
                    writer,
                    400,
                    "Bad Request",
                    "text/plain; charset=utf-8",
                    b"Missing or invalid offset query parameter.",
                    false,
                    &[],
                )?;
                return Ok((false, 0));
            };
            let Some(chunk_len) = head.content_length() else {
                write_simple_response(
                    writer,
                    411,
                    "Length Required",
                    "text/plain; charset=utf-8",
                    b"Content-Length is required for chunk upload.",
                    false,
                    &[],
                )?;
                return Ok((false, 0));
            };
            if head.expects_continue() {
                writer.write_all(b"HTTP/1.1 100 Continue\r\n\r\n")?;
                writer.flush()?;
            }
            uploads.note_connection(id, config.road, writer.with_socket(|s| s.local_addr().ok()));
            let write_res = uploads.write_chunk(id, offset, chunk_len, |write_slice| {
                stream_request_body(reader, head, Some(chunk_len), |bytes| write_slice(bytes))
            });
            match write_res {
                Ok(written) => {
                    let json = format!("{{\"written\":{written}}}");
                    write_simple_response(
                        writer,
                        200,
                        "OK",
                        "application/json; charset=utf-8",
                        json.as_bytes(),
                        keep_alive,
                        &[],
                    )?;
                    return Ok((keep_alive, written));
                }
                Err(e) => {
                    write_fs_error(writer, e, false)?;
                    return Ok((false, 0));
                }
            }
        }

        if head.method == "DELETE" && !rest.contains('/') {
            let _ = read_small_body(reader, head);
            let cancelled = uploads.abort_upload(rest);
            crate::nxlog::event(if cancelled {"abort_acknowledged"} else {"abort_unknown"},head.header("x-nx-operation").unwrap_or(""),serde_json::json!({}));
            if !cancelled {
                write_simple_response(writer,409,"Conflict","text/plain",b"Upload no longer active. Check the destination.",keep_alive,&[])?;
                return Ok((keep_alive,0));
            }
            write_simple_response(
                writer,
                204,
                "No Content",
                "text/plain",
                b"",
                keep_alive,
                &[],
            )?;
            return Ok((keep_alive, 0));
        }
    }

    unknown_endpoint(head, writer, keep_alive)
}

/// `GET /_nx/v1/thumb?path=…&px=…`: the thumbnail Windows shows for a file, as JPEG.
/// 404 means there is none (the app then keeps its type icon and doesn't ask again).
fn handle_thumbnail(
    head: &HttpRequestHead,
    writer: &mut Conn,
    config: &ServerConfig,
    keep_alive: bool,
) -> io::Result<(bool, u64)> {
    let not_found = |writer: &mut Conn, msg: &str| {
        write_simple_response(
            writer,
            404,
            "Not Found",
            "text/plain; charset=utf-8",
            msg.as_bytes(),
            keep_alive,
            &[],
        )
    };
    if !config.thumbnails {
        not_found(writer, "Thumbnails aren't available on this computer.")?;
        return Ok((keep_alive, 0));
    }
    let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
    let px = thumbs::clamp_px(head.query.get("px").and_then(|v| v.parse::<u32>().ok()));
    let full = match resolve_jailed_path(&config.current_root(), target) {
        Ok((_, full)) => full,
        Err(e) => {
            write_fs_error(writer, e, keep_alive)?;
            return Ok((keep_alive, 0));
        }
    };
    match fs::symlink_metadata(&full) {
        Ok(meta) if meta.is_file() => {}
        Ok(_) => {
            not_found(writer, "Only files have thumbnails.")?;
            return Ok((keep_alive, 0));
        }
        Err(e) => {
            write_fs_error(writer, FsError::from(e), keep_alive)?;
            return Ok((keep_alive, 0));
        }
    }
    match thumbs::thumbnail_jpeg(&full, px) {
        Ok(jpeg) => {
            write_simple_response(
                writer,
                200,
                "OK",
                "image/jpeg",
                &jpeg,
                keep_alive,
                &[("Cache-Control", "private, max-age=3600")],
            )?;
            Ok((keep_alive, jpeg.len() as u64))
        }
        Err(ThumbError::Failed(msg)) => {
            write_simple_response(
                writer,
                500,
                "Internal Server Error",
                "text/plain; charset=utf-8",
                msg.as_bytes(),
                keep_alive,
                &[],
            )?;
            Ok((keep_alive, 0))
        }
        Err(other) => {
            not_found(writer, &other.to_string())?;
            Ok((keep_alive, 0))
        }
    }
}

/// Build 75 (NX075-07): `GET /_nx/v1/preview?path=…&max=2048`: a picture for the iPhone viewer whose longer
/// edge is at most `max` (256 to 2048), as JPEG, so a 48 MP photo shows without sending all of it. The file is
/// only read. 404 means none can be made, and the iPhone then downloads the original as before.
fn handle_preview(
    head: &HttpRequestHead,
    writer: &mut Conn,
    config: &ServerConfig,
    keep_alive: bool,
) -> io::Result<(bool, u64)> {
    let not_found = |writer: &mut Conn, msg: &str| {
        write_simple_response(writer, 404, "Not Found", "text/plain; charset=utf-8", msg.as_bytes(), keep_alive, &[])
    };
    let target = head.query.get("path").map(|s| s.as_str()).unwrap_or("/");
    let px = thumbs::clamp_preview_px(head.query.get("max").and_then(|v| v.parse::<u32>().ok()));
    // The path is checked first, so a path outside the shared folder is refused the same way everywhere.
    let full = match resolve_jailed_path(&config.current_root(), target) {
        Ok((_, full)) => full,
        Err(e) => {
            write_fs_error(writer, e, keep_alive)?;
            return Ok((keep_alive, 0));
        }
    };
    let meta = match fs::symlink_metadata(&full) {
        Ok(meta) if meta.is_file() => meta,
        Ok(_) => {
            not_found(writer, "Only files have previews.")?;
            return Ok((keep_alive, 0));
        }
        Err(e) => {
            write_fs_error(writer, FsError::from(e), keep_alive)?;
            return Ok((keep_alive, 0));
        }
    };
    let Some(cache) = config.previews.as_ref() else {
        not_found(writer, "Previews aren't available on this computer.")?;
        return Ok((keep_alive, 0));
    };
    match cache.get_or_render(&full, &meta, px) {
        Ok(jpeg) => {
            write_simple_response(
                writer,
                200,
                "OK",
                "image/jpeg",
                &jpeg,
                keep_alive,
                &[("Cache-Control", "private, max-age=3600"), ("X-NX-Preview-Max", &px.to_string())],
            )?;
            Ok((keep_alive, jpeg.len() as u64))
        }
        Err(ThumbError::Failed(msg)) => {
            write_simple_response(writer, 500, "Internal Server Error", "text/plain; charset=utf-8", msg.as_bytes(), keep_alive, &[])?;
            Ok((keep_alive, 0))
        }
        Err(other) => {
            not_found(writer, &other.to_string())?;
            Ok((keep_alive, 0))
        }
    }
}

/// `POST /_nx/v1/companion/update`: replace this Companion with a newer build sent by NewExplorer
/// over the USB cable. Headers: `X-Companion-Version`, `X-Content-SHA256`, `Content-Length`.
/// Every refusal closes the connection, so an unread body is never taken as the next request.
fn handle_companion_update(
    head: &HttpRequestHead,
    reader: &mut BufReader<HttpInput>,
    writer: &mut Conn,
    config: &ServerConfig,
) -> io::Result<(bool, u64)> {
    let refuse = |writer: &mut Conn, code: u16, reason: &str, msg: &str| {
        write_simple_response(
            writer,
            code,
            reason,
            "text/plain; charset=utf-8",
            msg.as_bytes(),
            false,
            &[],
        )
        .map(|_| (false, 0u64))
    };
    // Reject before reading, including Expect: 100-continue. The connection
    // loop bounds cleanup of any bytes already on their way.
    let Some(target) = config.self_update.clone() else {
        return refuse(writer, 404, "Not Found", NO_UPDATE_HERE);
    };
    let version = head.header("x-companion-version").unwrap_or("").trim().to_string();
    if parse_version(&version).is_none() {
        return refuse(writer, 400, "Bad Request", "Missing or invalid X-Companion-Version.");
    }
    let build = head.header("x-companion-build").unwrap_or("");
    let same_version = version == COMPANION_VERSION;
    if !is_newer(&version, COMPANION_VERSION) && !target.different_build(&version, build) {
        let msg = format!("This Companion is {}. Choose a higher version or a different build of this version.", target.running_build());
        return refuse(writer, 409, "Conflict", &msg);
    }
    let expected = head
        .header("x-content-sha256")
        .map(|v| v.trim().to_ascii_lowercase())
        .filter(|v| v.len() == 64 && v.bytes().all(|b| b.is_ascii_hexdigit()));
    let Some(expected) = expected else {
        return refuse(writer, 400, "Bad Request", "Missing or invalid X-Content-SHA256.");
    };
    let Some(length) = head.content_length() else {
        return refuse(writer, 411, "Length Required", "Content-Length is required.");
    };
    if length == 0 || length > MAX_UPDATE_BYTES {
        return refuse(writer, 413, "Payload Too Large", "The update has an impossible size.");
    }
    if head.expects_continue() {
        writer.write_all(b"HTTP/1.1 100 Continue\r\n\r\n")?;
        writer.flush()?;
    }
    let mut hasher = Sha256::new();
    let mut bytes = Vec::with_capacity(length as usize);
    let received = stream_request_body(reader, head, Some(MAX_UPDATE_BYTES), |chunk| {
        hasher.update(chunk);
        bytes.extend_from_slice(chunk);
        Ok(())
    });
    match received {
        Ok(n) if n == length => {}
        _ => return refuse(writer, 400, "Bad Request", "The update upload was interrupted."),
    }
    let actual = hasher.finalize_hex();
    if let Err(UpdateError::Rejected(code, msg)) = validate_upload(&bytes, &version, &expected, &actual) {
        return refuse(writer, code, "Rejected", &msg);
    }
    if same_version && crate::self_update::embedded_build(&bytes) != Some(build) {
        return refuse(writer, 409, "Conflict", "The Companion build differs from the selected build.");
    }
    if target.relaunch && needs_elevation(&target) {
        // Build 57: installed in Program Files. Windows asks for administrator rights on the PC.
        crate::nxlog::log("Update waiting for administrator approval");
        let outcome = install_with_elevation(&target, &bytes, &version, &actual, ELEVATION_WAIT);
        crate::nxlog::log("Update approval prompt closed");
        match outcome {
            Elevation::Installed => {}
            Elevation::Declined => {
                return refuse(
                    writer,
                    409,
                    "Conflict",
                    "The PC Companion wasn't updated because No was clicked on the administrator prompt on the PC. Nothing was changed. Try again and click Yes on the PC.",
                )
            }
            Elevation::NoAnswer => {
                return refuse(
                    writer,
                    409,
                    "Conflict",
                    "The PC Companion wasn't updated because nobody clicked Yes on the administrator prompt on the PC within 2 minutes. Nothing was changed. Try again and click Yes on the PC.",
                )
            }
            Elevation::Failed(msg) => return refuse(writer, 500, "Internal Server Error", &msg),
        }
    } else {
        let staged = match target.staging_path() {
            Ok(p) => p,
            Err(e) => return refuse(writer, 500, "Internal Server Error", &format!("Couldn't stage the update: {e}")),
        };
        if let Err(e) = fs::write(&staged, &bytes) {
            let _ = fs::remove_file(&staged);
            return refuse(writer, 500, "Internal Server Error", &format!("Couldn't save the update: {e}"));
        }
        if let Err(e) = install(&target, &staged) {
            let _ = fs::remove_file(&staged);
            return refuse(
                writer,
                500,
                "Internal Server Error",
                &format!("Couldn't replace the Companion: {e}"),
            );
        }
    }
    let body = format!(
        "{{\"ok\":true,\"version\":{},\"sha256\":{},\"restarting\":{}}}",
        json_escape(&version),
        json_escape(&actual),
        if target.relaunch { "true" } else { "false" }
    );
    write_simple_response(
        writer,
        202,
        "Accepted",
        "application/json; charset=utf-8",
        body.as_bytes(),
        false,
        &[],
    )?;
    schedule_restart(target);
    Ok((false, length))
}

fn handle_propfind(
    head: &HttpRequestHead,
    writer: &mut Conn,
    config: &ServerConfig,
    keep_alive: bool,
) -> io::Result<()> {
    let depth = head.header("depth").unwrap_or("1").trim();
    let target = match stat_entry(&config.current_root(), &head.path) {
        Ok(e) => e,
        Err(e) => return write_fs_error(writer, e, keep_alive),
    };

    let mut rows = vec![target.clone()];
    if depth != "0" && target.is_dir {
        match list_directory(&config.current_root(), &target.rel_path) {
            Ok(children) => rows.extend(children),
            Err(e) => return write_fs_error(writer, e, keep_alive),
        }
    }

    use std::fmt::Write as _;
    let mut xml = String::from(
        "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<D:multistatus xmlns:D=\"DAV:\">\n",
    );
    let root_name = config.current_root_name();
    for row in rows {
        let mut href = percent_encode_path(&row.rel_path);
        if row.is_dir && !href.ends_with('/') {
            href.push('/');
        }
        let disp = if row.name.is_empty() {
            root_name.as_str()
        } else {
            row.name.as_str()
        };
        let modified = format_http_date(row.modified.unwrap_or(SystemTime::UNIX_EPOCH));
        let _ = write!(
            xml,
            "  <D:response>\n    <D:href>{}</D:href>\n    <D:propstat>\n      <D:prop>\n        <D:displayname>{}</D:displayname>\n        <D:getlastmodified>{}</D:getlastmodified>\n",
            xml_escape(&href),
            xml_escape(disp),
            xml_escape(&modified)
        );
        if row.is_dir {
            xml.push_str("        <D:resourcetype><D:collection/></D:resourcetype>\n");
        } else {
            let _ = write!(
                xml,
                "        <D:resourcetype/>\n        <D:getcontentlength>{}</D:getcontentlength>\n",
                row.size
            );
        }
        xml.push_str("      </D:prop>\n      <D:status>HTTP/1.1 200 OK</D:status>\n    </D:propstat>\n  </D:response>\n");
    }
    xml.push_str("</D:multistatus>\n");

    write_simple_response(
        writer,
        207,
        "Multi-Status",
        "application/xml; charset=utf-8",
        xml.as_bytes(),
        keep_alive,
        &[],
    )
}

fn handle_get_or_head(
    head: &HttpRequestHead,
    writer: &mut Conn,
    config: &ServerConfig,
    keep_alive: bool,
) -> io::Result<(bool, u64)> {
    let (_, path) = match resolve_jailed_path(&config.current_root(), &head.path) {
        Ok(pair) => pair,
        Err(e) => {
            write_fs_error(writer, e, keep_alive)?;
            return Ok((keep_alive, 0));
        }
    };
    let meta = match fs::symlink_metadata(&path) {
        Ok(m) => m,
        Err(e) => {
            write_fs_error(writer, FsError::from(e), keep_alive)?;
            return Ok((keep_alive, 0));
        }
    };
    if meta.file_type().is_symlink() {
        write_fs_error(
            writer,
            FsError::Forbidden(said("Symbolic links are unsupported.")),
            keep_alive,
        )?;
        return Ok((keep_alive, 0));
    }
    if meta.is_dir() {
        write_simple_response(
            writer,
            405,
            "Method Not Allowed",
            "text/plain; charset=utf-8",
            b"Use PROPFIND or /_nx/v1/list for directories.",
            keep_alive,
            &[],
        )?;
        return Ok((keep_alive, 0));
    }

    let file_size = meta.len();
    let modified = format_http_date(meta.modified().unwrap_or(SystemTime::UNIX_EPOCH));
    let range = match parse_byte_range(head.header("range"), file_size) {
        Ok(r) => r,
        Err(()) => {
            let content_range = format!("bytes */{file_size}");
            write_simple_response(
                writer,
                416,
                "Range Not Satisfiable",
                "text/plain; charset=utf-8",
                b"Requested range not satisfiable.",
                keep_alive,
                &[("Content-Range", content_range.as_str())],
            )?;
            return Ok((keep_alive, 0));
        }
    };

    let (status_line, start, length, content_range_hdr) = match range {
        Some((s, e)) => (
            "HTTP/1.1 206 Partial Content",
            s,
            e - s + 1,
            Some(format!("bytes {s}-{e}/{file_size}")),
        ),
        None => ("HTTP/1.1 200 OK", 0, file_size, None),
    };

    let mut file = match File::open(&path) {
        Ok(f) => f,
        Err(e) => {
            write_fs_error(writer, FsError::from(e), keep_alive)?;
            return Ok((keep_alive, 0));
        }
    };
    let revision = resource_stamp(&path,Some(&file.metadata()?));
    if head.header("x-nx-revision").is_some_and(|v| v != revision) || revision != resource_stamp(&path,Some(&meta)) {
        write_simple_response(writer,412,"Precondition Failed","text/plain",b"File changed during transfer.",false,&[])?;
        return Ok((false,0));
    }
    if range.is_some() && start == 0 && head.method == "GET" {
        let op = head.header("x-nx-operation").unwrap_or("");
        if !op.is_empty() {
            let (net_kind, link_mbps) = crate::nxlog::pc_network_info(config.road, writer.with_socket(|s| s.local_addr().ok()));
            crate::nxlog::event("pc_network", op, serde_json::json!({"kind": net_kind, "link_mbps": link_mbps}));
        }
    }
    if start > 0 {
        file.seek(SeekFrom::Start(start))?;
    }

    // Build 83 (section 3, rule 2): for copies of files under 4 MiB, send the SHA-256 of the exact bytes
    // in the same GET response so small files do not double round trips.
    let inline_small = head.method == "GET"
        && range.is_none()
        && length < 4 * 1024 * 1024
        && head.header("x-nx-want-sha256").is_some_and(|v| v.trim() == "1");
    let inline_payload: Option<(Vec<u8>, String)> = if inline_small {
        let mut body = Vec::with_capacity(length as usize);
        (&mut file).take(length.saturating_add(1)).read_to_end(&mut body)?;
        let changed = body.len() as u64 != length
            || resource_stamp(&path, Some(&file.metadata()?)) != revision
            || !fs::symlink_metadata(&path).is_ok_and(|m| resource_stamp(&path, Some(&m)) == revision);
        if changed {
            write_simple_response(writer, 412, "Precondition Failed", "text/plain; charset=utf-8", b"The source changed during download.", false, &[])?;
            return Ok((false, 0));
        }
        let mut hasher = crate::crypto::Sha256::new();
        hasher.update(&body);
        Some((body, hasher.finalize_hex()))
    } else {
        None
    };

    let eff_keep_alive = keep_alive && (head.method == "HEAD" || length < MAX_KEEPALIVE_BYTES);
    let conn_hdr = if eff_keep_alive { "keep-alive" } else { "close" };
    let mut header_buf = format!(
        "{status_line}\r\nDate: {}\r\nLast-Modified: {modified}\r\nContent-Type: application/octet-stream\r\nAccept-Ranges: bytes\r\nContent-Length: {length}\r\nConnection: {conn_hdr}\r\n",
        format_http_date(SystemTime::now())
    );
    header_buf.push_str(&format!("X-NX-Revision: {revision}\r\n"));
    if let Some((_, ref digest)) = inline_payload {
        header_buf.push_str(&format!("X-NX-SHA256: {digest}\r\n"));
    }
    if let Some(cr) = content_range_hdr {
        header_buf.push_str(&format!("Content-Range: {cr}\r\n"));
    }
    header_buf.push_str("\r\n");
    writer.write_all(header_buf.as_bytes())?;

    if let Some((body, _)) = inline_payload {
        if !body.is_empty() {
            writer.write_all(&body)?;
        }
        writer.flush()?;
        return Ok((eff_keep_alive, length));
    }

    if head.method == "HEAD" || length == 0 {
        writer.flush()?;
        return Ok((eff_keep_alive, 0));
    }

    let mut buf = vec![0u8; 256 * 1024];
    let mut remaining = length;
    let mut pieces: u32 = 0;
    while remaining > 0 {
        // Build 76 review (B76-03): a revocation or Disconnect ends a download in progress (every 4 MiB).
        pieces = pieces.wrapping_add(1);
        if let Some(why) = (pieces % 16 == 0).then(|| config.why_not(Level::Look)).flatten() {
            let stage = if why == crate::fs_ops::NARROWED { "rule_changed" } else { "access_withdrawn" };
            crate::nxlog::event(stage, head.header("x-nx-operation").unwrap_or(""), serde_json::json!({"sent": length - remaining, "reason": stage}));
            return Ok((false, length.saturating_sub(remaining)));
        }
        let to_read = (remaining as usize).min(buf.len());
        let n = file.read(&mut buf[..to_read])?;
        if n == 0 {
            return Ok((false, length.saturating_sub(remaining)));
        }
        writer.write_all(&buf[..n])?;
        remaining -= n as u64;
    }
    writer.flush()?;
    Ok((eff_keep_alive, length))
}

fn handle_webdav_put(
    head: &HttpRequestHead,
    reader: &mut BufReader<HttpInput>,
    writer: &mut Conn,
    config: &ServerConfig,
    keep_alive: bool,
) -> io::Result<(bool, u64)> {
    let (norm, target_path) = match resolve_jailed_path(&config.current_root(), &head.path) {
        Ok(pair) => pair,
        Err(e) => {
            write_fs_error(writer, e, false)?;
            return Ok((false, 0));
        }
    };
    if norm == "/" || target_path.is_dir() {
        write_simple_response(
            writer,
            409,
            "Conflict",
            "text/plain; charset=utf-8",
            b"Cannot PUT over a directory.",
            false,
            &[],
        )?;
        return Ok((false, 0));
    }
    let Some(parent) = target_path.parent() else {
        write_simple_response(
            writer,
            409,
            "Conflict",
            "text/plain; charset=utf-8",
            b"Missing parent directory.",
            false,
            &[],
        )?;
        return Ok((false, 0));
    };
    if !parent.exists() {
        write_simple_response(
            writer,
            409,
            "Conflict",
            "text/plain; charset=utf-8",
            b"Parent directory does not exist.",
            false,
            &[],
        )?;
        return Ok((false, 0));
    }

    // Build 86: from outside a name that is taken meanwhile stays as it is. Build 87: and wherever nothing may be replaced.
    let overwrite = !config.reach.only_adds() && head
        .header("overwrite")
        .map(|v| !v.trim().eq_ignore_ascii_case("F"))
        .unwrap_or(true);
    let existed = target_path.exists();
    // Build 85: what is to be replaced, looked at again right before it is.
    let original = if existed { std::fs::symlink_metadata(&target_path).ok() } else { None };
    if existed && !overwrite {
        write_simple_response(
            writer,
            412,
            "Precondition Failed",
            "text/plain; charset=utf-8",
            b"Target already exists.",
            false,
            &[],
        )?;
        return Ok((false, 0));
    }

    if head.expects_continue() {
        writer.write_all(b"HTTP/1.1 100 Continue\r\n\r\n")?;
        writer.flush()?;
    }

    let id = generate_hex_id()?;
    let staged = parent.join(format!(".NX-put-{id}"));
    let mut hasher = Sha256::new();
    let stream_res = (|| -> io::Result<(u64, crate::file_id::Finished)> {
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&staged)?;
        let written = stream_request_body(reader, head, None, |chunk| {
            hasher.update(chunk);
            file.write_all(chunk)?;
            crate::awake::bytes_moved();
            Ok(())
        })?;
        Ok((written, crate::file_id::Finished::close(&staged, file)?))
    })();

    let (written, seen) = match stream_res {
        Ok(both) => both,
        Err(e) => {
            let _ = fs::remove_file(&staged);
            let _ = write_simple_response(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                format!("Upload interrupted: {e}").as_bytes(),
                false,
                &[],
            );
            return Ok((false, 0));
        }
    };

    let actual_sha = hasher.finalize_hex();
    if let Some(expected_sha) = head.header("x-content-sha256") {
        if !actual_sha.eq_ignore_ascii_case(expected_sha.trim()) {
            let _ = fs::remove_file(&staged);
            write_simple_response(
                writer,
                400,
                "Bad Request",
                "text/plain; charset=utf-8",
                b"SHA-256 verification failed.",
                keep_alive,
                &[],
            )?;
            return Ok((keep_alive, written));
        }
    }

    // Build 76 review (B76-03): a revocation or Disconnect during the upload leaves nothing published.
    if let Some(why) = config.why_not(if existed { Level::All } else { Level::Add }) {
        let _ = fs::remove_file(&staged);
        write_fs_error(writer, FsError::Forbidden(said(why)), false)?;
        return Ok((false, written));
    }
    // Build 85: as in an upload in pieces and in a copy inside this PC. Neither the new file nor the old one was changed meanwhile.
    let checked = if !crate::fs_ops::is_what_was_read(&staged, &Some(seen), &actual_sha, None) {
        Err(FsError::from(io::Error::other(crate::fs_ops::UPLOAD_TOUCHED)))
    } else if original.is_some_and(|old| !std::fs::symlink_metadata(&target_path).is_ok_and(|now| crate::pc_files::unchanged(&old, &now))) {
        Err(FsError::DestinationChanged(said("The destination changed during upload.")))
    } else { Ok(()) };
    if let Err(e) = checked.and_then(|()| publish_file(&staged, &target_path, overwrite && existed)) {
        let _ = fs::remove_file(&staged);
        write_fs_error(writer, e, keep_alive)?;
        return Ok((keep_alive, written));
    }

    let (code, reason) = if existed {
        (204, "No Content")
    } else {
        (201, "Created")
    };
    let len_str = written.to_string();
    write_simple_response(
        writer,
        code,
        reason,
        "text/plain",
        b"",
        keep_alive,
        &[("X-Bytes-Written", len_str.as_str())],
    )?;
    Ok((keep_alive, written))
}

fn extract_destination_path(dest: &str) -> String {
    let trimmed = dest.trim();
    let raw_path = if let Some(rest) = trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("https://"))
    {
        match rest.find('/') {
            Some(idx) => &rest[idx..],
            None => "/",
        }
    } else {
        trimmed
    };
    let without_query = raw_path.split('?').next().unwrap_or(raw_path);
    let decoded = percent_decode(without_query).unwrap_or_else(|| without_query.to_string());
    normalize_logical_path(&decoded).unwrap_or(decoded)
}

/// Build 83 (section 3, rule 7): detects if the client closed the connection while the PC is computing SHA-256.
fn peer_disconnected(conn: &Conn) -> bool {
    conn.with_socket(|sock| {
        let _ = sock.set_nonblocking(true);
        let mut b = [0u8; 1];
        let gone = match sock.peek(&mut b) {
            Ok(0) => true,
            Ok(_) => matches!(conn, Conn::Tls(_)),
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => false,
            Err(_) => true,
        };
        let _ = sock.set_nonblocking(false);
        gone
    })
}

fn http_reason(code: u16) -> &'static str {
    match code {
        200 => "OK",
        202 => "Accepted",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        405 => "Method Not Allowed",
        409 => "Conflict",
        412 => "Precondition Failed",
        503 => "Service Unavailable",
        507 => "Insufficient Storage",
        _ => "Internal Server Error",
    }
}

fn write_fs_error(writer: &mut Conn, err: FsError, keep_alive: bool) -> io::Result<()> {
    let (code, reason) = match &err {
        FsError::Forbidden(_) => (403, "Forbidden"),
        FsError::NotFound(_) => (404, "Not Found"),
        FsError::Conflict(_) => (409, "Conflict"),
        FsError::BadRequest(_) => (400, "Bad Request"),
        FsError::PreconditionFailed(_) => (412, "Precondition Failed"),
        FsError::DestinationChanged(_) | FsError::InUse(_) => (409, "Conflict"),
        FsError::BodyEnded(_) | FsError::TimedOut(_) | FsError::DiskIo(_) | FsError::Io(_) => (500, "Internal Server Error"),
    };
    let refusal: &[(&str, &str)] = match &err {
        FsError::PreconditionFailed(_) | FsError::DestinationChanged(_) => &[(REFUSAL_HEADER, "destination-changed")],
        // Without it the iPhone would take the 409 for a name that is taken.
        FsError::InUse(_) => &[(REFUSAL_HEADER, "in-use")],
        _ => &[],
    };
    // Build 79 (NX079-03): with the copy it belongs to and why, in fixed words. Build 85: and where in the code.
    let op = OPERATION.with(|o| o.borrow().clone());
    crate::nxlog::failed_at("filesystem_error", &op, err.place(), serde_json::json!({"status":code,"os":err.os(),"reason":err.reason()}));
    let msg = err.to_string();
    write_simple_response(
        writer,
        code,
        reason,
        "text/plain; charset=utf-8",
        msg.as_bytes(),
        keep_alive,
        refusal,
    )
}

fn write_simple_response(
    writer: &mut Conn,
    code: u16,
    reason: &str,
    content_type: &str,
    body: &[u8],
    keep_alive: bool,
    extra_headers: &[(&str, &str)],
) -> io::Result<()> {
    let conn = if keep_alive { "keep-alive" } else { "close" };
    let mut head = format!(
        "HTTP/1.1 {code} {reason}\r\nDate: {}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: {conn}\r\n",
        format_http_date(SystemTime::now()),
        body.len()
    );
    for (k, v) in extra_headers {
        head.push_str(&format!("{k}: {v}\r\n"));
    }
    head.push_str("\r\n");
    writer.write_all(head.as_bytes())?;
    if !body.is_empty() {
        writer.write_all(body)?;
    }
    writer.flush()
}

#[cfg(test)]
mod tests {

    #[test]
    fn the_token_can_be_typed_in_lowercase_without_dashes() {
        assert!(token_matches("K7JK-8BAZ-577T", "K7JK-8BAZ-577T"));
        assert!(token_matches("k7jk8baz577t", "K7JK-8BAZ-577T"));
        assert!(token_matches(" k7jk 8baz 577t ", "K7JK-8BAZ-577T"));
        assert!(!token_matches("k7jk8baz577", "K7JK-8BAZ-577T"));
        assert!(!token_matches("", "K7JK-8BAZ-577T"));
        assert!(!token_matches("", "---"));
    }

    #[test]
    fn b85_a_copy_of_the_iphone_keeps_the_pc_awake_only_while_its_bytes_go_on() {
        let mut phones = PhoneTransfers::default();
        let mut says = |id: &str, state: &str, bytes: u64| {
            let bytes = bytes.to_string();
            let query = [("id", id), ("name", "film.mov"), ("direction", "PC to iPhone"), ("state", state), ("index", "1"),
                ("count", "2"), ("bytes", bytes.as_str()), ("total", "900"), ("speed", "10")]
                .iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
            crate::awake::calls_during(|| assert!(phones.update(&query)))
        };
        assert_eq!([says("a", "preparing", 0), says("a", "copying", 0)], [0, 0], "nothing has moved yet");
        assert_eq!([says("a", "copying", 100), says("a", "copying", 200)], [1, 1]);
        assert_eq!([says("a", "copying", 200), says("a", "copying", 200)], [0, 0], "it stands still, reconnects or checks the file");
        assert_eq!([says("a", "paused", 200), says("a", "copying", 200)], [0, 0], "nothing moved during the pause");
        assert_eq!([says("a", "copying", 300), says("b", "copying", 300)], [1, 1], "each copy has its own count");
        assert_eq!([says("a", "done", 900), says("b", "failed", 400), says("a", "cancelled", 950)], [0, 0, 0], "never after the end");
    }

    use super::*;
    use crate::crypto::base64_encode;

    // Validate a numeric address before bind, including for tests outside this module.
    pub(super) fn loopback_only(bind: &str) -> io::Result<SocketAddr> {
        bind.parse::<SocketAddr>().ok().filter(|a| a.ip().is_loopback())
            .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "tests require a loopback listener"))
    }

    #[test]
    fn test_listener_guard_accepts_only_numeric_loopback() {
        for bind in ["0.0.0.0:0", "[::]:0", "192.0.2.1:0", "[2001:db8::1]:0", "localhost:0"] {
            assert!(loopback_only(bind).is_err(), "{bind}");
        }
        for bind in ["127.0.0.1:0", "[::1]:0"] {
            assert_eq!(loopback_only(bind).unwrap().to_string(), bind);
        }
    }

    struct TestListener {
        config: Arc<ServerConfig>,
        stop: Arc<AtomicBool>,
        addr: SocketAddr,
        task: Option<thread::JoinHandle<io::Result<()>>>,
    }

    impl TestListener {
        fn start(server: CompanionServer) -> Self {
            let addr = server.local_addr();
            let config = server.config.clone();
            let stop = server.shutdown_handle();
            let task = Some(thread::spawn(move || server.serve()));
            Self { config, stop, addr, task }
        }

        /// The first line of this server's own cable part.
        fn cable_line(&self) -> [u8; road::CABLE_LINE_LEN] {
            self.config.cable.as_ref().expect("a server with a cable part").line()
        }

        // A second real loopback socket shares the root, trust state and TLS identity.
        // Only the peer address seen by the LAN and request checks is synthetic.
        fn wifi_peer(&self) -> Self {
            let mut server = CompanionServer::bind("127.0.0.1:0", (*self.config).clone()).unwrap();
            server.test_peer = Some(SocketAddr::from(([192, 0, 2, 1], 12345)));
            Self::start(server)
        }
    }

    impl Drop for TestListener {
        fn drop(&mut self) {
            self.stop.store(true, Ordering::SeqCst);
            // serve blocks in accept. Wake it even after a failed assertion.
            if TcpStream::connect_timeout(&self.addr, Duration::from_secs(1)).is_ok() {
                let result = self.task.take().unwrap().join();
                if !thread::panicking() { result.unwrap().unwrap(); }
            }
        }
    }

    fn start_test_server(
        auth: AuthMode,
        fast_extensions: bool,
    ) -> (PathBuf, SocketAddr, TestListener) {
        start_server_with_tls(auth, fast_extensions, true, None, None)
    }

    #[test]
    fn connection_slots_cap_and_free_on_drop() {
        let slots = ConnectionSlots::new(2);
        let a = slots.try_acquire().expect("first slot");
        let b = slots.try_acquire().expect("second slot");
        assert!(slots.try_acquire().is_none(), "third connection must be refused");
        assert_eq!(slots.open_count(), 2);
        drop(a);
        assert_eq!(slots.open_count(), 1);
        let c = slots.try_acquire().expect("a freed slot is reused");
        drop(b);
        drop(c);
        assert_eq!(slots.open_count(), 0);
    }

    #[test]
    fn server_answers_busy_past_the_connection_limit() {
        let dir = std::env::temp_dir().join(format!("nx-cap-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let cfg = ServerConfig {
            phone_transfers: Default::default(),
            root: Arc::new(RwLock::new(dir.clone())),
            hostname: "test-pc".to_string(),
            auth: AuthMode::Anonymous,
            fast_extensions: false,
            max_streams: 4,
            lan_enabled: Arc::new(AtomicBool::new(true)),
            thumbnails: false,
            self_update: None,
            tls: None,
            phone_tunnels: Default::default(),
            away: Default::default(),
            peer_id: String::new(),
            previews: None,
            shared_password: Arc::new(AtomicBool::new(true)),
            gate: Gate::Open,
            cable: None,
            road: Road::default(),
            visit: None,
            reach: Default::default(),
            shared: None,
        };
        let server = CompanionServer::bind("127.0.0.1:0", cfg).unwrap().with_connection_limit(1);
        let addr = server.local_addr();
        let flag = server.shutdown_handle();
        thread::spawn(move || {
            let _ = server.serve();
        });

        // The first connection holds the only slot while it sits idle.
        let first = TcpStream::connect(addr).unwrap();
        thread::sleep(Duration::from_millis(200));

        let mut second = TcpStream::connect(addr).unwrap();
        second.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut reply = String::new();
        let _ = second.read_to_string(&mut reply);
        assert!(reply.starts_with("HTTP/1.1 503"), "got {reply:?}");
        assert!(reply.contains("Retry-After: 1"));

        // Closing the first frees its slot for the next connection.
        drop(first);
        let mut answered = false;
        for _ in 0..50 {
            thread::sleep(Duration::from_millis(100));
            let Ok(mut probe) = TcpStream::connect(addr) else { continue };
            let _ = probe.set_read_timeout(Some(Duration::from_secs(5)));
            if probe.write_all(b"OPTIONS / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n").is_err() {
                continue;
            }
            let mut text = String::new();
            let _ = probe.read_to_string(&mut text);
            if text.starts_with("HTTP/1.1 200") {
                answered = true;
                break;
            }
        }
        assert!(answered, "a freed slot should serve the next request");

        flag.store(true, Ordering::Relaxed);
        let _ = TcpStream::connect(addr);
        let _ = fs::remove_dir_all(&dir);
    }

    fn b75_ask(addr: SocketAddr, request: &str) -> String {
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        s.write_all(request.as_bytes()).unwrap();
        let mut text = String::new();
        let _ = s.read_to_string(&mut text);
        text
    }

    fn b75_header(reply: &str, name: &str) -> Option<String> {
        reply.split("\r\n\r\n").next().unwrap_or("").lines()
            .find_map(|l| l.split_once(':').filter(|(k, _)| k.trim().eq_ignore_ascii_case(name)).map(|(_, v)| v.trim().to_string()))
    }

    fn b75_serve(root: &std::path::Path, peer_id: &str) -> (SocketAddr, Arc<AtomicBool>, Arc<RwLock<PathBuf>>) {
        let shared = Arc::new(RwLock::new(root.to_path_buf()));
        let cfg = ServerConfig {
            phone_transfers: Default::default(),
            root: shared.clone(),
            hostname: "SAME-NAME-PC".to_string(),
            auth: AuthMode::Anonymous,
            fast_extensions: true,
            max_streams: 4,
            lan_enabled: Arc::new(AtomicBool::new(true)),
            thumbnails: false,
            self_update: None,
            tls: None,
            phone_tunnels: Default::default(),
            away: Default::default(),
            peer_id: peer_id.to_string(),
            previews: None,
            shared_password: Arc::new(AtomicBool::new(true)),
            gate: Gate::Open,
            cable: None,
            road: Road::default(),
            visit: None,
            reach: Default::default(),
            shared: None,
        };
        let server = CompanionServer::bind("127.0.0.1:0", cfg).unwrap();
        let addr = server.local_addr();
        let flag = server.shutdown_handle();
        thread::spawn(move || { let _ = server.serve(); });
        (addr, flag, shared)
    }

    static B75_PREVIEW_CALLS: AtomicUsize = AtomicUsize::new(0);
    static B75_PREVIEW_PX: AtomicUsize = AtomicUsize::new(0);

    /// Stands in for the Shell: records the size asked for and answers with it and the file's bytes.
    fn b75_fake_preview(path: &Path, px: u32) -> Result<Vec<u8>, ThumbError> {
        B75_PREVIEW_CALLS.fetch_add(1, Ordering::SeqCst);
        B75_PREVIEW_PX.store(px as usize, Ordering::SeqCst);
        let content = fs::read(path).map_err(|e| ThumbError::Failed(e.to_string()))?;
        let mut out = format!("JPEG:{px}:").into_bytes();
        out.extend_from_slice(&content);
        Ok(out)
    }

    /// Build 75 (NX075-07): `/_nx/v1/preview` is offered only with a cache, never asks for more than 2048 px,
    /// keeps paths inside the shared folder, answers a second request from the cache and a changed file anew.
    #[test]
    fn b75_preview_endpoint_caps_size_jails_paths_and_follows_changes() {
        let root = std::env::temp_dir().join(format!("nx-b75-preview-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(root.join("sub")).unwrap();
        fs::write(root.join("photo.jpg"), b"one").unwrap();
        let cfg = ServerConfig {
            phone_transfers: Default::default(),
            root: Arc::new(RwLock::new(root.clone())),
            hostname: "test-pc".to_string(),
            auth: AuthMode::Anonymous,
            fast_extensions: true,
            max_streams: 4,
            lan_enabled: Arc::new(AtomicBool::new(true)),
            thumbnails: false,
            self_update: None,
            tls: None,
            phone_tunnels: Default::default(),
            away: Default::default(),
            peer_id: String::new(),
            previews: Some(Arc::new(PreviewCache::new(PREVIEW_CACHE_BYTES, b75_fake_preview))),
            shared_password: Arc::new(AtomicBool::new(true)),
            gate: Gate::Open,
            cable: None,
            road: Road::default(),
            visit: None,
            reach: Default::default(),
            shared: None,
        };
        let server = CompanionServer::bind("127.0.0.1:0", cfg).unwrap();
        let addr = server.local_addr();
        let listener = TestListener::start(server);

        let (_, headers, _) = raw_request(addr, "OPTIONS", "/", &[], b"");
        assert!(headers.contains("preview"), "OPTIONS offers preview");
        let (_, _, caps) = raw_request(addr, "GET", "/_nx/v1/caps", &[], b"");
        assert!(String::from_utf8_lossy(&caps).contains("\"preview\""));

        let (code, headers, body) = raw_request(addr, "GET", "/_nx/v1/preview?path=/photo.jpg&max=9000", &[], b"");
        assert_eq!(code, 200);
        assert!(headers.to_ascii_lowercase().contains("content-type: image/jpeg"));
        assert!(headers.contains("X-NX-Preview-Max: 2048"));
        assert_eq!(body, b"JPEG:2048:one");
        assert_eq!(B75_PREVIEW_PX.load(Ordering::SeqCst), 2048, "never more than 2048 px");
        let calls = B75_PREVIEW_CALLS.load(Ordering::SeqCst);

        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/preview?path=/photo.jpg", &[], b"");
        assert_eq!((code, body.as_slice()), (200, &b"JPEG:2048:one"[..]));
        assert_eq!(B75_PREVIEW_CALLS.load(Ordering::SeqCst), calls, "the same version comes from the cache");

        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/preview?path=/photo.jpg&max=10", &[], b"");
        assert_eq!((code, body.as_slice()), (200, &b"JPEG:256:one"[..]), "a tiny size is raised to 256");

        let before = B75_PREVIEW_CALLS.load(Ordering::SeqCst);
        for bad in ["/../outside.jpg", "/sub/../../outside.jpg", "/%2e%2e/outside.jpg"] {
            let (code, _, _) = raw_request(addr, "GET", &format!("/_nx/v1/preview?path={bad}"), &[], b"");
            assert!(code == 403 || code == 400 || code == 404, "{bad} stays jailed (got {code})");
        }
        let (code, _, _) = raw_request(addr, "GET", "/_nx/v1/preview?path=/sub", &[], b"");
        assert_eq!(code, 404, "folders have no preview");
        let (code, _, _) = raw_request(addr, "GET", "/_nx/v1/preview?path=/missing.jpg", &[], b"");
        assert_eq!(code, 404);
        assert_eq!(B75_PREVIEW_CALLS.load(Ordering::SeqCst), before, "nothing outside or missing is read");

        fs::write(root.join("photo.jpg"), b"two!").unwrap();
        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/preview?path=/photo.jpg", &[], b"");
        assert_eq!((code, body.as_slice()), (200, &b"JPEG:2048:two!"[..]), "a changed file is never answered from the cache");
        assert_eq!(fs::read(root.join("photo.jpg")).unwrap(), b"two!", "the file itself is untouched");

        drop(listener);
        let _ = fs::remove_dir_all(&root);
    }

    /// Build 75 (NX075-07): a Companion that can't make previews doesn't offer them and answers 404, so the
    /// iPhone downloads the original.
    #[test]
    fn b75_preview_absent_without_a_cache() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Anonymous, true);
        fs::write(dir.join("p.jpg"), b"x").unwrap();
        let (_, headers, _) = raw_request(addr, "OPTIONS", "/", &[], b"");
        assert!(!headers.contains("preview"));
        let (code, _, _) = raw_request(addr, "GET", "/_nx/v1/preview?path=/p.jpg", &[], b"");
        assert_eq!(code, 404);
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    static B75_BOUND_CALLS: AtomicUsize = AtomicUsize::new(0);
    fn b75_fixed_preview(_: &Path, _: u32) -> Result<Vec<u8>, ThumbError> {
        B75_BOUND_CALLS.fetch_add(1, Ordering::SeqCst);
        Ok(vec![7u8; 100_000])
    }

    /// Build 75 (NX075-07): the cache never holds more than its limit, drops the least recently used first,
    /// and doesn't keep a preview larger than the whole limit.
    #[test]
    fn b75_preview_cache_stays_within_its_limit() {
        let root = std::env::temp_dir().join(format!("nx-b75-lru-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&root).unwrap();
        let cache = PreviewCache::new(250_000, b75_fixed_preview);
        let files: Vec<PathBuf> = (0..5).map(|i| {
            let p = root.join(format!("{i}.jpg"));
            fs::write(&p, [i as u8]).unwrap();
            p
        }).collect();
        for f in &files {
            let meta = fs::metadata(f).unwrap();
            assert_eq!(cache.get_or_render(f, &meta, 2048).unwrap().len(), 100_000);
            let (bytes, count) = cache.usage();
            assert!(bytes <= 250_000 && count <= 2, "{bytes} bytes in {count} previews");
        }
        let calls = B75_BOUND_CALLS.load(Ordering::SeqCst);
        let last = &files[4];
        cache.get_or_render(last, &fs::metadata(last).unwrap(), 2048).unwrap();
        assert_eq!(B75_BOUND_CALLS.load(Ordering::SeqCst), calls, "the newest is still kept");
        let first = &files[0];
        cache.get_or_render(first, &fs::metadata(first).unwrap(), 2048).unwrap();
        assert_eq!(B75_BOUND_CALLS.load(Ordering::SeqCst), calls + 1, "the oldest was dropped");

        let tiny = PreviewCache::new(50_000, b75_fixed_preview);
        tiny.get_or_render(first, &fs::metadata(first).unwrap(), 2048).unwrap();
        assert_eq!(tiny.usage(), (0, 0), "a preview larger than the limit isn't kept");
        let _ = fs::remove_dir_all(&root);
    }

    /// Build 75 (NX075-03): the PC's id is its certificate's SHA-256 and survives a restart; the folder's id
    /// survives a restart and changes with the folder; both are in OPTIONS and /caps beside X-NX-Root.
    #[test]
    fn b75_peer_and_root_ids_are_stable_and_offered() {
        let base = std::env::temp_dir().join(format!("nx-b75-peer-{}", generate_hex_id().unwrap()));
        let conf = base.join("conf");
        let folder_a = base.join("A");
        let folder_b = base.join("B");
        fs::create_dir_all(&folder_a).unwrap();
        fs::create_dir_all(&folder_b).unwrap();

        let tls = CompanionTls::load_or_create(&conf).unwrap();
        let peer = crate::tls::peer_id(Some(&tls), &conf);
        assert_eq!(peer.len(), 64);
        assert!(peer.bytes().all(|b| b.is_ascii_digit() || (b'A'..=b'F').contains(&b)), "{peer}");
        assert_eq!(peer, tls.fingerprint().replace(':', ""), "the iPhone's pin without colons");
        let again = CompanionTls::load_or_create(&conf).unwrap();
        assert_eq!(crate::tls::peer_id(Some(&again), &conf), peer, "same certificate after a restart");

        // No HTTPS: a kept random id, the same after a restart, never the certificate's.
        let plain = crate::tls::peer_id(None, &base.join("plain"));
        assert_eq!(plain.len(), 64);
        assert_eq!(crate::tls::peer_id(None, &base.join("plain")), plain);
        assert_ne!(plain, peer);

        let (addr, flag, shared) = b75_serve(&folder_a, &peer);
        let options = b75_ask(addr, "OPTIONS / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        assert_eq!(b75_header(&options, "X-NX-Peer-Id").as_deref(), Some(peer.as_str()), "{options}");
        let root_a = b75_header(&options, "X-NX-Root-Id").expect("root id");
        assert_eq!(root_a.len(), 64);
        assert!(b75_header(&options, "X-NX-Root").is_some(), "the old stamp stays");
        let caps = b75_ask(addr, "GET /_nx/v1/caps HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        let body: serde_json::Value = serde_json::from_str(caps.split("\r\n\r\n").nth(1).unwrap()).unwrap();
        assert_eq!(body["peer_id"], peer.as_str());
        assert_eq!(body["root_id"], root_a.as_str());

        // The user picks another folder: another id.
        *shared.write().unwrap() = folder_b.clone();
        let options_b = b75_ask(addr, "OPTIONS / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        let root_b = b75_header(&options_b, "X-NX-Root-Id").unwrap();
        assert_ne!(root_b, root_a);
        flag.store(true, Ordering::Relaxed);
        let _ = TcpStream::connect(addr);

        // A restarted Companion on the first folder: the same ids as before.
        let (addr2, flag2, _) = b75_serve(&folder_a, &peer);
        let restarted = b75_ask(addr2, "OPTIONS / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        assert_eq!(b75_header(&restarted, "X-NX-Root-Id").as_deref(), Some(root_a.as_str()));
        assert_eq!(b75_header(&restarted, "X-NX-Peer-Id").as_deref(), Some(peer.as_str()));
        assert_eq!(stable_root_id(&folder_a.join(".").join("..").join("A")), root_a, "one folder, one id");
        flag2.store(true, Ordering::Relaxed);
        let _ = TcpStream::connect(addr2);

        // An older-style Companion with no id leaves the header out (the iPhone treats it as old).
        let (addr3, flag3, _) = b75_serve(&folder_a, "");
        let none = b75_ask(addr3, "OPTIONS / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n");
        assert!(b75_header(&none, "X-NX-Peer-Id").is_none());
        flag3.store(true, Ordering::Relaxed);
        let _ = TcpStream::connect(addr3);
        let _ = fs::remove_dir_all(&base);
    }

    fn start_server_with_tls(
        auth: AuthMode,
        fast_extensions: bool,
        lan_enabled: bool,
        self_update: Option<SelfUpdateTarget>,
        tls: Option<Arc<CompanionTls>>,
    ) -> (PathBuf, SocketAddr, TestListener) {
        let dir = std::env::temp_dir().join(format!("nx-srv-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let cfg = ServerConfig {
            phone_transfers: Default::default(),
            root: Arc::new(RwLock::new(dir.clone())),
            hostname: "test-pc".to_string(),
            auth,
            fast_extensions,
            max_streams: 4,
            lan_enabled: Arc::new(AtomicBool::new(lan_enabled)),
            thumbnails: thumbs::supported(),
            self_update,
            tls,
            phone_tunnels: Default::default(),
            away: Default::default(),
            peer_id: String::new(),
            previews: None,
            shared_password: Arc::new(AtomicBool::new(true)),
            gate: Gate::Open,
            cable: Some(CableSecret::new().unwrap()),
            road: Road::default(),
            visit: None,
            reach: Default::default(),
            shared: None,
        };
        let server = CompanionServer::bind("127.0.0.1:0", cfg).unwrap();
        let addr = server.local_addr();
        let listener = TestListener::start(server);
        (dir, addr, listener)
    }

    /// Accepts only the server certificate with this SHA-256, as the iPhone app does after you trust it.
    #[derive(Debug)]
    struct PinnedCert {
        fingerprint: String,
        provider: Arc<rustls::crypto::CryptoProvider>,
    }

    impl rustls::client::danger::ServerCertVerifier for PinnedCert {
        fn verify_server_cert(
            &self,
            end_entity: &rustls::pki_types::CertificateDer<'_>,
            _intermediates: &[rustls::pki_types::CertificateDer<'_>],
            _server_name: &rustls::pki_types::ServerName<'_>,
            _ocsp: &[u8],
            _now: rustls::pki_types::UnixTime,
        ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
            if crate::tls::fingerprint(end_entity.as_ref()) == self.fingerprint {
                Ok(rustls::client::danger::ServerCertVerified::assertion())
            } else {
                Err(rustls::Error::General("certificate fingerprint changed".into()))
            }
        }

        fn verify_tls12_signature(
            &self,
            message: &[u8],
            cert: &rustls::pki_types::CertificateDer<'_>,
            dss: &rustls::DigitallySignedStruct,
        ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls12_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
        }

        fn verify_tls13_signature(
            &self,
            message: &[u8],
            cert: &rustls::pki_types::CertificateDer<'_>,
            dss: &rustls::DigitallySignedStruct,
        ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls13_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
        }

        fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
            self.provider.signature_verification_algorithms.supported_schemes()
        }
    }

    /// One request over TLS, trusting only the certificate with `fingerprint`. Err when the handshake fails.
    fn tls_request(addr: SocketAddr, fingerprint: &str, request: &[u8]) -> io::Result<String> {
        tls_request_over(None, addr, fingerprint, request)
    }

    fn tls_line(addr: SocketAddr, fingerprint: &str) -> io::Result<rustls::StreamOwned<rustls::ClientConnection, TcpStream>> {
        tls_line_over(None, addr, fingerprint)
    }

    fn tls_line_over(line: Option<&[u8]>, addr: SocketAddr, fingerprint: &str) -> io::Result<rustls::StreamOwned<rustls::ClientConnection, TcpStream>> {
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let config = rustls::ClientConfig::builder_with_provider(provider.clone())
            .with_safe_default_protocol_versions()
            .unwrap()
            .dangerous()
            .with_custom_certificate_verifier(Arc::new(PinnedCert { fingerprint: fingerprint.to_string(), provider }))
            .with_no_client_auth();
        let name = rustls::pki_types::ServerName::try_from("newexplorer-companion").unwrap();
        let conn = rustls::ClientConnection::new(Arc::new(config), name).unwrap();
        let mut sock = TcpStream::connect(addr)?;
        sock.set_read_timeout(Some(Duration::from_secs(10)))?;
        if let Some(line) = line {
            sock.write_all(line)?;
        }
        Ok(rustls::StreamOwned::new(conn, sock))
    }

    fn tls_request_over(line: Option<&[u8]>, addr: SocketAddr, fingerprint: &str, request: &[u8]) -> io::Result<String> {
        let mut tls = tls_line_over(line, addr, fingerprint)?;
        tls.write_all(request)?;
        tls.flush()?;
        let mut resp = Vec::new();
        match tls.read_to_end(&mut resp) {
            Ok(_) => {}
            // Some peers close without a closing alert; what arrived still counts.
            Err(e) if e.kind() == io::ErrorKind::UnexpectedEof && !resp.is_empty() => {}
            Err(e) => return Err(e),
        }
        Ok(String::from_utf8_lossy(&resp).to_string())
    }

    #[test]
    fn the_iphone_can_leave_an_https_connection_for_the_dashboard() {
        let tls_dir = std::env::temp_dir().join(format!("nx-tls-{}", generate_hex_id().unwrap()));
        let tls = Arc::new(CompanionTls::load_or_create(&tls_dir).unwrap());
        let fingerprint = tls.fingerprint().to_string();
        let tunnels: SharedPhoneTunnels = Default::default();
        let dir = std::env::temp_dir().join(format!("nx-srv-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let server = CompanionServer::bind(
            "127.0.0.1:0",
            ServerConfig {
                phone_transfers: Default::default(),
                root: Arc::new(RwLock::new(dir.clone())),
                hostname: "test-pc".to_string(),
                auth: AuthMode::Token("TUN".to_string()),
                fast_extensions: true,
                max_streams: 4,
                lan_enabled: Arc::new(AtomicBool::new(true)),
                thumbnails: false,
                self_update: None,
                tls: Some(tls),
                phone_tunnels: tunnels.clone(),
                away: Default::default(),
                peer_id: String::new(),
                previews: None,
                shared_password: Arc::new(AtomicBool::new(true)),
                gate: Gate::Open,
                cable: None,
                road: Road::default(),
            visit: None,
            reach: Default::default(),
            shared: None,
            },
        )
        .unwrap();
        let addr = server.local_addr();
        let stop = server.shutdown_handle();
        thread::spawn(move || {
            let _ = server.serve();
        });

        // The iPhone's own server answers one request with a large body.
        let body: Vec<u8> = (0..2_500_000u32).map(|i| (i % 253) as u8).collect();
        let expected = body.clone();
        let phone_server = TcpListener::bind("127.0.0.1:0").unwrap();
        let phone_addr = phone_server.local_addr().unwrap();
        thread::spawn(move || {
            let (mut s, _) = phone_server.accept().unwrap();
            let mut reader = BufReader::new(s.try_clone().unwrap());
            let head = read_request_head(&mut reader).unwrap().unwrap();
            let upload = read_small_body(&mut reader, &head).unwrap();
            assert_eq!(upload, b"from the pc");
            write!(s, "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n", body.len()).unwrap();
            s.write_all(&body).unwrap();
        });

        // The iPhone: HTTPS to the PC, pinned to its certificate, then waits for "G".
        let phone = thread::spawn(move || {
            #[allow(deprecated)]
            let provider = Arc::new(rustls::crypto::ring::default_provider());
            let config = rustls::ClientConfig::builder_with_provider(provider.clone())
                .with_safe_default_protocol_versions()
                .unwrap()
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(PinnedCert { fingerprint, provider }))
                .with_no_client_auth();
            let name = rustls::pki_types::ServerName::try_from("newexplorer-companion").unwrap();
            let conn = rustls::ClientConnection::new(Arc::new(config), name).unwrap();
            let sock = TcpStream::connect(addr).unwrap();
            sock.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
            let mut tls = rustls::StreamOwned::new(conn, sock);
            tls.write_all(b"POST /_nx/v1/phone-tunnel HTTP/1.1\r\nHost: pc\r\nAuthorization: Bearer TUN\r\nX-NX-Phone-Id: abc\r\nX-NX-Phone-Name: Amine%27s%20iPhone\r\nX-NX-Phone-Version: 1.0.50\r\nContent-Length: 0\r\n\r\n").unwrap();
            tls.flush().unwrap();
            let mut head = Vec::new();
            let mut byte = [0u8; 1];
            while !head.ends_with(b"\r\n\r\n") {
                tls.read_exact(&mut byte).unwrap();
                head.push(byte[0]);
            }
            assert!(head.starts_with(b"HTTP/1.1 200"));
            tls.read_exact(&mut byte).unwrap();
            assert_eq!(byte[0], b'G');
            let mut upstream = TcpStream::connect(phone_addr).unwrap();
            tls.write_all(b"K").unwrap();
            tls.flush().unwrap();
            // Pass the PC's request on, then the answer back.
            let mut request = Vec::new();
            while !request.ends_with(b"from the pc") {
                tls.read_exact(&mut byte).unwrap();
                request.push(byte[0]);
            }
            upstream.write_all(&request).unwrap();
            let mut answer = Vec::new();
            upstream.read_to_end(&mut answer).unwrap();
            tls.write_all(&answer).unwrap();
            tls.flush().unwrap();
            tls.conn.send_close_notify();
            let _ = tls.flush();
        });

        let deadline = Instant::now() + Duration::from_secs(10);
        while tunnels.present_count() == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(tunnels.present_phone().unwrap().name, "Amine's iPhone");
        let mut s = tunnels.open().expect("the waiting connection opens");
        s.write_all(b"POST /x HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: 11\r\nConnection: close\r\n\r\nfrom the pc").unwrap();
        s.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        let mut resp = Vec::new();
        s.read_to_end(&mut resp).unwrap();
        let split = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
        assert!(resp.starts_with(b"HTTP/1.1 200"));
        assert_eq!(resp.len() - split, expected.len());
        assert!(resp[split..] == expected[..]);
        phone.join().unwrap();

        // Plain HTTP from loopback without the phone's details is refused.
        let (code, _, _) = raw_request(addr, "POST", "/_nx/v1/phone-tunnel", &[("Authorization", "Bearer TUN")], b"");
        assert_eq!(code, 400);
        stop.store(true, Ordering::SeqCst);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    #[test]
    fn certificate_is_made_once_and_keeps_its_fingerprint() {
        let dir = std::env::temp_dir().join(format!("nx-tls-{}", generate_hex_id().unwrap()));
        let first = CompanionTls::load_or_create(&dir).unwrap();
        let again = CompanionTls::load_or_create(&dir).unwrap();
        assert_eq!(first.fingerprint(), again.fingerprint(), "the kept certificate is read back");
        assert_eq!(first.fingerprint().len(), 32 * 3 - 1, "32 hex pairs joined by colons");
        assert!(first.fingerprint().chars().all(|c| c == ':' || c.is_ascii_digit() || ('A'..='F').contains(&c)));
        let cert = fs::read(dir.join("companion-tls-cert.der")).unwrap();
        assert_eq!(crate::tls::fingerprint(&cert), first.fingerprint());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(dir.join("companion-tls-key.der")).unwrap().permissions().mode();
            assert_eq!(mode & 0o077, 0, "only this user can read the private key");
        }
        // A damaged file is replaced by a new certificate.
        fs::write(dir.join("companion-tls-key.der"), b"broken").unwrap();
        let fresh = CompanionTls::load_or_create(&dir).unwrap();
        assert_ne!(fresh.fingerprint(), first.fingerprint());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn wifi_needs_https_and_loopback_keeps_plain_http() {
        let tls_dir = std::env::temp_dir().join(format!("nx-tls-{}", generate_hex_id().unwrap()));
        let tls = Arc::new(CompanionTls::load_or_create(&tls_dir).unwrap());
        let fingerprint = tls.fingerprint().to_string();
        let (dir, local, shutdown) =
            start_server_with_tls(AuthMode::Token("TLS".to_string()), true, true, None, Some(tls));
        let request = b"OPTIONS / HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer TLS\r\nConnection: close\r\n\r\n";
        // The USB tunnel arrives on loopback in plain HTTP.
        let (code, headers, _) = raw_request(local, "OPTIONS", "/", &[("Authorization", "Bearer TLS")], b"");
        assert_eq!(code, 200);
        assert!(headers.contains("X-NewExplorer-Companion: 1"));
        // HTTPS answers the same, with the kept certificate.
        let answer = tls_request(local, &fingerprint, request).unwrap();
        assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");
        assert!(answer.contains("X-NewExplorer-Companion: 1"));
        // A different certificate is not accepted by a client that trusted this one.
        assert!(tls_request(local, "00:11", request).is_err());
        // From the network, plain HTTP is told to use https and gets nothing else. The app sends no token there since Build 81, so the
        // answer has to be the same without one.
        {
            let wifi = shutdown.wifi_peer();
            let without_token = b"OPTIONS / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n";
            for plain in [&request[..], &without_token[..]] {
                let mut s = TcpStream::connect(wifi.addr).unwrap();
                s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
                s.write_all(plain).unwrap();
                let mut resp = Vec::new();
                let _ = s.read_to_end(&mut resp);
                let resp = String::from_utf8_lossy(&resp);
                assert!(resp.starts_with("HTTP/1.1 426"), "{resp}");
                assert!(resp.contains("X-NewExplorer-Companion: 1"));
                assert!(!resp.contains("DAV:"), "no WebDAV answer over plain Wi-Fi");
            }
            let answer = tls_request(wifi.addr, &fingerprint, request).unwrap();
            assert!(answer.starts_with("HTTP/1.1 200"), "{answer}");
        }
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    #[test]
    fn lan_switch_off_serves_loopback_and_closes_network_connections() {
        let (dir, local, shutdown) = start_server_with_tls(
            AuthMode::Token("LAN".to_string()),
            true,
            false,
            None,
            None,
        );
        let (code, _, _) = raw_request(local, "OPTIONS", "/", &[("Authorization", "Bearer LAN")], b"");
        assert_eq!(code, 200, "loopback (USB tunnel) keeps working with Wi-Fi sharing off");
        {
            let wifi = shutdown.wifi_peer();
            let mut s = TcpStream::connect(wifi.addr).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            let _ = s.write_all(b"OPTIONS / HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer LAN\r\n\r\n");
            let mut resp = Vec::new();
            let result = s.read_to_end(&mut resp);
            if let Err(error) = result {
                assert!(matches!(error.kind(), io::ErrorKind::ConnectionReset | io::ErrorKind::ConnectionAborted),
                        "expected close or reset, got {error:?}");
            }
            assert!(resp.is_empty(), "a network peer must get no response when Wi-Fi sharing is off");
        }
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn caps_and_options_advertise_thumbnail_and_self_update_only_when_available() {
        let token = ("Authorization", "Bearer CAPS");
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("CAPS".to_string()), true);
        let (_, headers, _) = raw_request(addr, "OPTIONS", "/", &[token], b"");
        let (_, _, caps) = raw_request(addr, "GET", "/_nx/v1/caps", &[token], b"");
        let caps = String::from_utf8_lossy(&caps).to_string();
        assert_eq!(headers.contains("thumbnail"), cfg!(windows));
        assert_eq!(caps.contains("\"thumbnail\""), cfg!(windows));
        assert!(!headers.contains("self-update"));
        assert!(!caps.contains("self-update"));
        fs::write(dir.join("a.txt"), b"x").unwrap();
        let (code, _, _) = raw_request(addr, "GET", "/_nx/v1/thumb?path=/a.txt&px=64", &[token], b"");
        assert_ne!(code, 200, "plain text has no Shell thumbnail");
        if !cfg!(windows) {
            assert_eq!(code, 404, "non-Windows Companions have no thumbnails at all");
        }
        let (code, _, _) = raw_request(addr, "GET", "/_nx/v1/thumb?path=/../outside.txt", &[token], b"");
        assert!(code == 403 || code == 400 || code == 404, "path escapes stay jailed (got {code})");
        // Without a target, updates are refused outright.
        let exe = crate::self_update::tests::fake_companion_exe("99.0.0");
        let sha = {
            let mut h = Sha256::new();
            h.update(&exe);
            h.finalize_hex()
        };
        let (code, _, _) = raw_request(
            addr,
            "POST",
            "/_nx/v1/companion/update",
            &[token, ("X-Companion-Version", "99.0.0"), ("X-Content-SHA256", &sha)],
            &exe,
        );
        assert_eq!(code, 404);
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn companion_update_selects_a_different_named_build_over_usb() {
        // Exercise a named target even when this test binary has only a numeric version.
        let name = concat!(env!("CARGO_PKG_VERSION"), ".de76543");
        check_named_swap(Some(name), true);
    }

    #[test]
    fn companion_update_refuses_same_version_for_an_unnamed_target() {
        check_named_swap(Some(COMPANION_VERSION), false);
    }

    #[test]
    fn companion_update_uses_the_actual_compiled_build() {
        let expected = option_env!("NX_BUILD_SUFFIX").map(|s| format!("{COMPANION_VERSION}.{s}"))
            .filter(|name| crate::self_update::named_version(name).is_some());
        assert_eq!(crate::self_update::build_name(), expected.as_deref().unwrap_or(COMPANION_VERSION));
        check_named_swap(None, expected.is_some());
    }

    fn check_named_swap(test_build: Option<&'static str>, can_replace: bool) {
        let work = std::env::temp_dir().join(format!("nx-swap-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&work).unwrap();
        let path = work.join("newexplorer-companion.exe");
        fs::write(&path, b"original").unwrap();
        let target = SelfUpdateTarget { exe_path: path.clone(), relaunch: false, test_build };
        let (dir, local, shutdown) = start_server_with_tls(
            AuthMode::Token("UPD".to_string()), true, true, Some(target.clone()), None);
        let token = ("Authorization", "Bearer UPD");
        let version = COMPANION_VERSION;
        let current = target.running_build();
        let other = if current == format!("{version}.ab12345-laptop") {
            format!("{version}.de76543")
        } else { format!("{version}.ab12345-laptop") };
        let make = |name: &str| {
            let mut exe = crate::self_update::tests::fake_companion_exe(version);
            exe.extend_from_slice(format!("NXCompanionBuild[{name}]").as_bytes());
            exe
        };
        let sha = |exe: &[u8]| {
            let mut h = Sha256::new();
            h.update(exe);
            h.finalize_hex()
        };
        let line = shutdown.cable_line();
        let post = |name: &str, exe: &[u8]| {
            raw_request_over(Some(&line), local, "POST", "/_nx/v1/companion/update", &[token,
                ("X-Companion-Version", version), ("X-Companion-Build", name),
                ("X-Content-SHA256", &sha(exe))], exe).0
        };
        let exe = make(&other);
        assert_eq!(post("invalid", &exe), 409);
        if can_replace {
            assert_eq!(post(current, &make(current)), 409);
            assert_ne!(post(&other, &make(current)), 202);
            assert_eq!(fs::read(&path).unwrap(), b"original");
            assert_eq!(post(&other, &exe), 202);
            assert_eq!(fs::read(&path).unwrap(), exe);
            let stage = work.join("staged");
            fs::write(&stage, make(current)).unwrap();
            let apply = |data: &[u8]| crate::self_update::apply_staged(&target, &stage, version, &sha(data), version);
            assert!(apply(&make(current)).is_err());
            fs::write(&stage, &exe).unwrap();
            assert!(apply(&exe).is_ok());
            assert_eq!(fs::read(&path).unwrap(), exe);
        } else {
            assert_eq!(post(&other, &exe), 409);
        }
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&work);
    }

    #[test]
    fn companion_update_checks_usb_version_digest_and_installs() {
        let work = std::env::temp_dir().join(format!("nx-upd-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&work).unwrap();
        let exe_path = work.join("newexplorer-companion.exe");
        fs::write(&exe_path, b"running build").unwrap();
        let target = SelfUpdateTarget { exe_path: exe_path.clone(), relaunch: false, test_build: None };
        let token = ("Authorization", "Bearer UPD");
        let (dir, local, shutdown) = start_server_with_tls(
            AuthMode::Token("UPD".to_string()),
            true,
            true,
            Some(target.clone()),
            None,
        );
        let (_, headers, caps) = raw_request(local, "GET", "/_nx/v1/caps", &[token], b"");
        assert!(String::from_utf8_lossy(&caps).contains("\"self-update\""), "{headers}");

        let sha_of = |bytes: &[u8]| {
            let mut h = Sha256::new();
            h.update(bytes);
            h.finalize_hex()
        };
        let newer = crate::self_update::tests::fake_companion_exe("99.0.0");
        let newer_sha = sha_of(&newer);
        let line = shutdown.cable_line();
        let post = |version: &str, sha: &str, body: &[u8]| {
            raw_request_over(
                Some(&line),
                local,
                "POST",
                "/_nx/v1/companion/update",
                &[token, ("X-Companion-Version", version), ("X-Content-SHA256", sha)],
                body,
            )
        };

        // Not newer than this Companion.
        let same = crate::self_update::tests::fake_companion_exe(COMPANION_VERSION);
        let (code, _, _) = post(COMPANION_VERSION, &sha_of(&same), &same);
        assert_eq!(code, 409);
        let (code, _, response) = post("0.0.1", &sha_of(&same), &same);
        assert_eq!(code, 409);
        assert!(String::from_utf8_lossy(&response).contains("Choose a higher version or a different build of this version."));
        // Digest mismatch, wrong program, wrong marker, missing token.
        let (code, _, _) = post("99.0.0", &"0".repeat(64), &newer);
        assert_eq!(code, 400);
        let text = b"not a program".to_vec();
        let (code, _, _) = post("99.0.0", &sha_of(&text), &text);
        assert_eq!(code, 400);
        let (code, _, _) = post("98.0.0", &newer_sha, &newer);
        assert_eq!(code, 400);
        let (code, _, _) = raw_request_over(
            Some(&line),
            local,
            "POST",
            "/_nx/v1/companion/update",
            &[("X-Companion-Version", "99.0.0"), ("X-Content-SHA256", &newer_sha)],
            b"",
        );
        assert_eq!(code, 401);
        assert_eq!(fs::read(&exe_path).unwrap(), b"running build", "refused updates change nothing");

        // Over Wi-Fi the update is refused even with the right token.
        {
            let wifi = shutdown.wifi_peer();
            let (code, _, _) = raw_request(
                wifi.addr,
                "POST",
                "/_nx/v1/companion/update",
                &[token, ("X-Companion-Version", "99.0.0"), ("X-Content-SHA256", &newer_sha)],
                &newer,
            );
            assert_eq!(code, 403);
            assert_eq!(fs::read(&exe_path).unwrap(), b"running build");
        }
        // Build 84: neither from this PC without the cable's line, with the same words.
        let (code, _, answer) = raw_request(local, "POST", "/_nx/v1/companion/update",
            &[token, ("X-Companion-Version", "99.0.0"), ("X-Content-SHA256", &newer_sha)], &newer);
        assert_eq!(code, 403);
        assert_eq!(answer, b"Connect the USB cable to update NewExplorer Companion.");
        assert_eq!(fs::read(&exe_path).unwrap(), b"running build");

        let (code, _, body) = post("99.0.0", &newer_sha, &newer);
        assert_eq!(code, 202, "{}", String::from_utf8_lossy(&body));
        let body = String::from_utf8_lossy(&body).to_string();
        assert!(body.contains("\"version\":\"99.0.0\""));
        assert!(body.contains(&newer_sha));
        assert!(body.contains("\"restarting\":false"));
        assert_eq!(fs::read(&exe_path).unwrap(), newer);
        assert_eq!(fs::read(target.old_path()).unwrap(), b"running build");

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&work);
    }

    fn framed(method: &str, response: &[u8]) -> Option<(u16, usize, usize)> {
        let end = response.windows(4).position(|x| x == b"\r\n\r\n")? + 4;
        let text = std::str::from_utf8(&response[..end]).ok()?;
        let mut lines = text.lines();
        let status = lines.next()?.split_whitespace().nth(1)?.parse::<u16>().ok()?;
        let mut length = None;
        for line in lines.filter(|l| !l.is_empty()) {
            let (name, value) = line.split_once(':')?;
            if name.eq_ignore_ascii_case("transfer-encoding") { return None; }
            if name.eq_ignore_ascii_case("content-length") {
                if length.is_some() { return None; }
                length = Some(value.trim().parse::<usize>().ok()?);
            }
        }
        let empty = method == "HEAD" || matches!(status, 100..=199 | 204 | 304);
        Some((status, end, if empty { 0 } else { length? }))
    }

    #[test]
    fn b77_denial_precedes_delayed_body_and_publishes_nothing() {
        let (root, addr, shutdown) = start_test_server(AuthMode::Token("refuse".into()), true);
        for method in ["PUT", "POST"] {
            let mut client = TcpStream::connect(addr).unwrap();
            client.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            write!(client, "{method} /denied HTTP/1.1\r\nHost: {addr}\r\nContent-Length: 4\r\nConnection: close\r\n\r\n").unwrap();
            // A response byte is the barrier: parsing and rejection precede the body.
            let mut first = [0; 1];
            client.read_exact(&mut first).unwrap();
            client.write_all(b"late").unwrap();
            let mut reply = first.to_vec();
            client.read_to_end(&mut reply).unwrap();
            let (status, offset, length) = framed(method, &reply).unwrap();
            assert_eq!((status, reply.len() - offset), (401, length));
            assert!(!root.join("denied").exists());
        }
        drop(shutdown);
        fs::remove_dir_all(root).unwrap();
    }

    // Wait for the final status line before sending any body. A premature FIN
    // can reset these writes even when the response frame arrived intact.
    fn delayed_rejection(addr: SocketAddr, method: &str, path: &str, headers: &[(&str, &str)],
                         declared: u64, sent: usize, expected: u16) {
        let mut client = TcpStream::connect(addr).unwrap();
        let timeout = Some(Duration::from_secs(3));
        client.set_read_timeout(timeout).unwrap();
        client.set_write_timeout(timeout).unwrap();
        let mut req = format!("{method} {path} HTTP/1.1\r\nHost: {addr}\r\nContent-Length: {declared}\r\n");
        for (k, v) in headers { req.push_str(&format!("{k}: {v}\r\n")); }
        req.push_str("Expect: 100-continue\r\nConnection: keep-alive\r\n\r\n");
        client.write_all(req.as_bytes()).unwrap();
        let mut reply = vec![0; 12];
        client.read_exact(&mut reply).expect("final rejection before body");
        assert_eq!(reply, format!("HTTP/1.1 {expected}").as_bytes());
        for chunk in vec![7; sent].chunks(4096) {
            client.write_all(chunk).unwrap_or_else(|e| panic!("{expected} delayed body write: {e}"));
        }
        client.read_to_end(&mut reply).expect("rejection EOF");
        let (code, offset, len) = framed(method, &reply).unwrap();
        assert_eq!((code, reply.len() - offset), (expected, len));
        let headers = std::str::from_utf8(&reply[..offset]).unwrap();
        assert_eq!(header_value(headers, "Connection").as_deref(), Some("close"));
    }

    #[test]
    fn b77_early_rejections_discard_only_inflight_bodies() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("TEST".into()), true);
        let auth = ("Authorization", "Bearer TEST");
        let (_, headers, _) = raw_request(addr, "OPTIONS", "/", &[auth], &[]);
        let stamp = header_value(&headers, "X-NX-Root").unwrap();
        let size = 262144;
        delayed_rejection(addr, "PUT", "/blocked", &[], size, 65536, 401);
        delayed_rejection(addr, "PUT", "/blocked", &[auth, ("X-NX-Root", "old")], size, 1, 409);
        delayed_rejection(addr, "PUT", "/blocked", &[auth, ("X-NX-Bench", "0123456789abcdef0123456789abcdef")], size, size as usize, 404);
        // Unlike an early PUT refusal, upload/init consumes its small JSON before replying 400.
        // The pipelined OPTIONS must still be intact.
        let mut pipeline = TcpStream::connect(addr).unwrap();
        let timeout = Some(Duration::from_secs(3));
        pipeline.set_read_timeout(timeout).unwrap();
        pipeline.set_write_timeout(timeout).unwrap();
        let json = r#"{"path":"/missing/blocked","size":20000}"#;
        let requests = format!(concat!(
            "POST /_nx/v1/upload/init HTTP/1.1\r\nHost: local\r\nAuthorization: Bearer TEST\r\n",
            "X-NX-Root: {}\r\nContent-Length: {}\r\n\r\n{}",
            "OPTIONS / HTTP/1.1\r\nHost: local\r\nAuthorization: Bearer TEST\r\nConnection: close\r\n\r\n"
        ), stamp, json.len(), json);
        pipeline.write_all(requests.as_bytes()).unwrap();
        let mut replies = Vec::new();
        pipeline.read_to_end(&mut replies).unwrap();
        let (code, start, len) = framed("POST", &replies).unwrap();
        assert_eq!(code, 409);
        let second = &replies[start + len..];
        let (code, start, len) = framed("OPTIONS", second).unwrap();
        assert_eq!((code, start + len), (200, second.len()));
        delayed_rejection(addr, "PUT", "/missing/blocked", &[auth], size, 1, 409);
        assert!(!dir.join("blocked").exists() && !dir.join("missing").exists());
        drop(shutdown);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn b77_early_update_and_unknown_api_reject_before_continue() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("TEST".into()), true);
        let auth = [("Authorization", "Bearer TEST")];
        delayed_rejection(addr, "POST", "/_nx/v1/companion/update", &auth, 1024, 1024, 404);
        delayed_rejection(addr, "POST", "/_nx/v1/unknown", &auth, 1024, 1024, 404);
        drop(shutdown);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn b77_denied_echo_keeps_the_complete_challenge() {
        let (root, addr, shutdown) = start_test_server(AuthMode::Token("deny".into()), true);
        let path = "/_nx/v1/upload/init";
        for size in [1, 65536, 65537, 262144] {
            let (status, headers, body) = raw_request(addr, "POST", path, &[], &vec![7; size]);
            assert_eq!(status, 401, "size {size}");
            assert_eq!(header_value(&headers, "Connection").as_deref(), Some("close"));
            assert!(header_value(&headers, "WWW-Authenticate").is_some());
            assert_eq!(body, b"Authentication required.");
        }

        // Wait for the rejection before sending the rest of a probe. A write
        // failure here must not be mistaken for a truncated response or EOF.
        let mut client = TcpStream::connect(addr).unwrap();
        let timeout = Some(Duration::from_secs(3));
        client.set_read_timeout(timeout).unwrap();
        client.set_write_timeout(timeout).unwrap();
        write!(client, "POST {path} HTTP/1.1\r\nHost: {addr}\r\nContent-Length: 262144\r\nExpect: 100-continue\r\n\r\n").unwrap();
        let mut first = [0; 1];
        client.read_exact(&mut first).expect("denial before body");
        for _ in 0..64 {
            client.write_all(&[7; 4096]).expect("delayed probe write");
        }
        let mut reply = first.to_vec();
        client.read_to_end(&mut reply).expect("clean denial EOF");
        let (status, start, length) = framed("POST", &reply).unwrap();
        assert_eq!((status, length), (401, reply.len() - start));
        assert_eq!(&reply[start..], b"Authentication required.");
        assert_eq!(raw_request(addr, "PUT", "/denied", &[], &vec![7; 262144]).0, 401);

        // Partial uploads keep their write half open. Even an oversized claim
        // must get one complete 401 and EOF without a second request.
        for declared in [262144, u64::MAX] {
            let mut stalled = TcpStream::connect(addr).unwrap();
            stalled.set_read_timeout(timeout).unwrap();
            stalled.set_write_timeout(timeout).unwrap();
            write!(stalled, "PUT /denied HTTP/1.1\r\nHost: {addr}\r\nContent-Length: {declared}\r\n\r\npart").unwrap();
            let mut response = Vec::new();
            stalled.read_to_end(&mut response).expect("partial upload denial EOF");
            let (code, offset, len) = framed("PUT", &response).unwrap();
            assert_eq!((code, response.len() - offset), (401, len));
            assert_eq!(&response[offset..], b"Authentication required.");
        }
        drop(shutdown);
        assert!(!root.join("denied").exists());
        assert!(!root.join("_nx").exists());
        fs::remove_dir_all(root).unwrap();
    }

    /// Build 87: the same over Wi-Fi and from outside. The reason comes first, then the rest of the body, and nothing breaks. A very busy PC can
    /// need longer than the server waits, so one of a few tries is enough. Without the repair none of them works.
    #[test]
    fn b87_a_refusal_over_tls_is_heard_while_the_body_still_comes() {
        let (dir, addr, shutdown, tunnels, _switch, fp, tls_dir) = start_gated_server(false);
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), PAIR_A);
        set_rules(&tunnels, PAIR_A, Rules::shared(Level::Look));
        let one = || -> io::Result<String> {
            let mut tls = tls_line(addr, &fp)?;
            write!(tls, "PUT /new.txt HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {grant}\r\nContent-Length: 65536\r\n\r\n")?;
            tls.flush()?;
            let mut first = [0; 1];
            tls.read_exact(&mut first)?;
            for _ in 0..16 {
                tls.write_all(&[7; 4096])?;
                thread::sleep(Duration::from_millis(1));
            }
            let mut reply = first.to_vec();
            tls.read_to_end(&mut reply)?;
            Ok(String::from_utf8_lossy(&reply).into_owned())
        };
        let tries: Vec<io::Result<String>> = (0..5).map(|_| one()).collect();
        let heard = tries.iter().flatten().filter(|r| r.contains(" 403 ") && refusal(r) == "level" && r.contains("may only look and copy")).count();
        assert!(heard > 0, "{tries:?}");
        assert!(!dir.join("new.txt").exists());
        drop(shutdown);
        let _ = (fs::remove_dir_all(&dir), fs::remove_dir_all(&tls_dir));
    }

    #[test]
    fn b77_denial_cleanup_respects_the_declared_length_and_probe_limit() {
        // Inspect the reader before the socket drops. A successful client write
        // alone cannot tell whether the server discarded unread bytes at close.
        for (declared, expected) in [(4, 4), (65536, 65536), (262144, 262144), (u64::MAX, 262144)] {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let mut client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
            let (socket, _) = listener.accept().unwrap();
            socket.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            let mut writer = Conn::Plain(socket.try_clone().unwrap());
            let mut reader = HttpInput::reader(Conn::Plain(socket));
            let sender = thread::spawn(move || {
                client.set_write_timeout(Some(Duration::from_secs(3))).unwrap();
                client.write_all(&vec![7; expected]).unwrap();
                client.write_all(b"!").unwrap();
                client // Keep the peer alive until we check the marker.
            });
            // Simulate bytes buffered during header parsing.
            assert!(!std::io::BufRead::fill_buf(&mut reader).unwrap().is_empty());
            finish_denial(&mut reader, &mut writer, declared).unwrap();
            let mut next = [0];
            reader.read_exact(&mut next).unwrap();
            let mut client = sender.join().unwrap();
            assert_eq!(next, *b"!", "incorrect drain for length {declared}");
            client.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
            assert_eq!(client.read(&mut next).unwrap(), 0, "server FIN");
        }
    }

    /// Build 85: a small upload looks a second time too, at the file it is to replace and at its own bytes.
    #[test]
    fn b85_a_small_upload_replaces_nothing_that_was_changed_meanwhile() {
        let (dir, addr, stop) = start_test_server(AuthMode::Token("TOK".to_string()), true);
        let hidden = || fs::read_dir(&dir).unwrap().map(|e| e.unwrap().path()).find(|p| p.file_name().unwrap().to_string_lossy().starts_with(".NX-put-"));
        let later = |p: &Path| OpenOptions::new().write(true).open(p).unwrap().set_modified(SystemTime::now() + Duration::from_secs(60)).unwrap();
        // Half of the file has arrived, then another program does something, then the rest comes.
        let upload = |touch: &dyn Fn()| -> (u16, String) {
            fs::write(dir.join("a.txt"), b"old").unwrap();
            let mut client = TcpStream::connect(addr).unwrap();
            client.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            write!(client, "PUT /a.txt HTTP/1.1\r\nHost: {addr}\r\nAuthorization: Bearer TOK\r\nContent-Length: 8\r\nConnection: close\r\n\r\nnew ").unwrap();
            let end = Instant::now() + Duration::from_secs(5);
            while hidden().is_none() {
                assert!(Instant::now() < end);
                thread::sleep(Duration::from_millis(5));
            }
            touch();
            client.write_all(b"file").unwrap();
            let mut answer = String::new();
            client.read_to_string(&mut answer).unwrap();
            (answer.split(' ').nth(1).unwrap().parse().unwrap(), answer)
        };
        let text = || fs::read_to_string(dir.join("a.txt")).unwrap();

        assert_eq!(upload(&|| {}).0, 204);
        assert_eq!(text(), "new file");
        let (code, answer) = upload(&|| { fs::write(dir.join("a.txt"), b"saved by a program").unwrap(); later(&dir.join("a.txt")) });
        assert_eq!(code, 409);
        assert!(answer.contains("X-NX-Refusal: destination-changed") && answer.ends_with("The destination changed during upload."), "{answer}");
        assert_eq!(text(), "saved by a program");
        let (code, _) = upload(&|| fs::remove_file(dir.join("a.txt")).unwrap());
        assert_eq!(code, 409);
        assert!(!dir.join("a.txt").exists() && hidden().is_none());

        drop(stop);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn b77_denial_after_partial_read_preserves_the_next_byte() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (socket, _) = listener.accept().unwrap();
        let timeout = Some(Duration::from_secs(3));
        client.set_write_timeout(timeout).unwrap();
        socket.set_read_timeout(timeout).unwrap();
        let mut writer = Conn::Plain(socket.try_clone().unwrap());
        let mut reader = HttpInput::reader(Conn::Plain(socket));
        client.write_all(b"PUT / HTTP/1.1\r\nContent-Length: 6\r\n\r\nabcdeF!").unwrap();
        let head = read_request_head(&mut reader).unwrap().unwrap();
        let start = HttpInput::position(&reader);
        let mut prefix = [0; 3];
        reader.read_exact(&mut prefix).unwrap();
        assert_eq!(&prefix, b"abc");
        let left = HttpInput::remaining(&reader, start, head.content_length().unwrap());
        assert_eq!(left, 3);
        finish_denial(&mut reader, &mut writer, left).unwrap();
        assert_eq!(HttpInput::remaining(&reader, start, 6), 0);
        let mut next = [0];
        reader.read_exact(&mut next).unwrap();
        assert_eq!(&next, b"!");
    }

    #[test]
    fn b77_denial_cleanup_after_peer_fin() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (socket, _) = listener.accept().unwrap();
        client.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        socket.set_read_timeout(Some(Duration::from_secs(3))).unwrap();
        let mut writer = Conn::Plain(socket.try_clone().unwrap());
        let mut reader = HttpInput::reader(Conn::Plain(socket));
        client.write_all(b"partial").unwrap();
        client.shutdown(Shutdown::Write).unwrap();
        // Observe peer FIN before cleanup, with the declared body incomplete.
        let mut bytes = Vec::new();
        reader.read_to_end(&mut bytes).unwrap();
        assert_eq!(bytes, b"partial");
        writer.write_all(b"reply").unwrap();
        finish_denial(&mut reader, &mut writer, 262144 - 7).unwrap();
        let mut reply = Vec::new();
        client.read_to_end(&mut reply).unwrap();
        assert_eq!(reply, b"reply");
    }

    #[test]
    fn b77_denial_cleanup_releases_a_stalled_sender() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let mut client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (socket, _) = listener.accept().unwrap();
        client.write_all(b"partial").unwrap();
        let (tx, rx) = std::sync::mpsc::channel();
        let server = thread::spawn(move || {
            let mut writer = Conn::Plain(socket.try_clone().unwrap());
            let mut reader = HttpInput::reader(Conn::Plain(socket));
            finish_denial(&mut reader, &mut writer, 262144).unwrap();
            tx.send(()).unwrap();
        });
        // No client FIN. The server must release the connection on its own.
        rx.recv_timeout(Duration::from_secs(2)).expect("denial cleanup stalled");
        drop(client);
        server.join().unwrap();
    }

    #[test]
    fn b77_framing_detects_truncation_even_after_valid_headers() {
        let short = b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nabc";
        let (_, offset, expected) = framed("GET", short).unwrap();
        assert_ne!(short.len() - offset, expected);
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let mut client = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
        let (mut peer, _) = listener.accept().unwrap();
        peer.write_all(short).unwrap();
        peer.shutdown(Shutdown::Write).unwrap();
        let mut response = Vec::new();
        client.read_to_end(&mut response).unwrap();
        let (_, start, len) = framed("GET", &response).unwrap();
        assert_ne!(response.len() - start, len, "clean EOF cannot complete a short body");
        assert_eq!(framed("HEAD", short).unwrap().2, 0);
        assert!(framed("GET", &short[..20]).is_none());
        assert_eq!(framed("GET", b"HTTP/1.1 204 No Content\r\n\r\n").unwrap().2, 0);
    }

    #[track_caller]
    fn raw_request(
        addr: SocketAddr,
        method: &str,
        target: &str,
        headers: &[(&str, &str)],
        body: &[u8],
    ) -> (u16, String, Vec<u8>) {
        raw_request_over(None, addr, method, target, headers, body)
    }

    /// Build 84: as `raw_request`, and with `line` as the Companion's own cable part opens a connection.
    #[track_caller]
    fn raw_request_over(
        line: Option<&[u8]>,
        addr: SocketAddr,
        method: &str,
        target: &str,
        headers: &[(&str, &str)],
        body: &[u8],
    ) -> (u16, String, Vec<u8>) {
        static REQUEST: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
        let ordinal = REQUEST.fetch_add(1, Ordering::Relaxed);
        let started = std::time::Instant::now();
        let mut s = TcpStream::connect(addr).expect("raw request connect");
        s.set_read_timeout(Some(Duration::from_secs(10))).expect("raw request read timeout");
        let mut req = format!("{method} {target} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n");
        for (k, v) in headers {
            req.push_str(&format!("{k}: {v}\r\n"));
        }
        if !body.is_empty() || matches!(method, "PUT" | "POST") {
            req.push_str(&format!("Content-Length: {}\r\n", body.len()));
        }
        req.push_str("\r\n");
        if let Some(line) = line {
            s.write_all(line).expect("raw request first line");
        }
        s.write_all(req.as_bytes()).expect("raw request header write");
        if !body.is_empty() {
            s.write_all(body).expect("raw request body write");
        }
        s.flush().expect("raw request flush");

        let mut resp = Vec::new();
        let closed = s.read_to_end(&mut resp);
        let frame = framed(method, &resp);
        let complete = frame.is_some_and(|(_, offset, len)| resp.len() - offset == len);
        let route = if target.starts_with("/_nx/v1/preview") { "preview" }
            else if target.starts_with("/_nx/") { "api" } else { "dav" };
        assert!(closed.is_ok() && complete,
            "B77 trace #{ordinal} {method} {route} ms={} sent={} received={} frame={frame:?} complete={complete} error={:?}",
            started.elapsed().as_millis(), body.len(), resp.len(), closed.err().and_then(|e| e.raw_os_error()));
        let split = resp.windows(4).position(|w| w == b"\r\n\r\n").unwrap();
        let header_text = String::from_utf8_lossy(&resp[..split]).to_string();
        let status = header_text
            .lines()
            .next()
            .unwrap()
            .split_whitespace()
            .nth(1)
            .unwrap()
            .parse::<u16>()
            .unwrap();
        (status, header_text, resp[split + 4..].to_vec())
    }

    #[test]
    fn auth_enforced_and_standard_webdav_crud_works() {
        let token = "SECRET-1234";
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token(token.to_string()), true);

        // Unauthenticated request rejected with 401.
        let (code, _, _) = raw_request(addr, "OPTIONS", "/", &[], b"");
        assert_eq!(code, 401);

        // Wrong token rejected with 401.
        let (code, _, _) = raw_request(
            addr,
            "OPTIONS",
            "/",
            &[("Authorization", "Bearer WRONG")],
            b"",
        );
        assert_eq!(code, 401);

        // Valid Bearer token works and advertises Companion headers.
        let auth = ("Authorization", "Bearer SECRET-1234");
        let (code, hdrs, _) = raw_request(addr, "OPTIONS", "/", &[auth], b"");
        assert_eq!(code, 200);
        assert!(hdrs.contains("DAV: 1, 2"));
        assert!(hdrs.contains("X-NewExplorer-Companion: 1"));

        // Basic auth with token as password also works (for generic WebDAV clients).
        let basic_val = format!("Basic {}", base64_encode(b"any:SECRET-1234"));
        let (code, _, _) = raw_request(addr, "OPTIONS", "/", &[("Authorization", &basic_val)], b"");
        assert_eq!(code, 200);

        // Traversal attempt blocked with 403.
        let (code, _, _) = raw_request(addr, "GET", "/../outside.txt", &[auth], b"");
        assert_eq!(code, 403);

        // MKCOL + PUT + PROPFIND + Range GET + MOVE (with case-only) + DELETE.
        let (code, _, _) = raw_request(addr, "MKCOL", "/Projects", &[auth], b"");
        assert_eq!(code, 201);

        let payload = b"0123456789abcdefghijklmnopqrstuvwxyz";
        let (code, _, _) = raw_request(addr, "PUT", "/Projects/note.txt", &[auth], payload);
        assert_eq!(code, 201);

        let (code, _, xml) = raw_request(
            addr,
            "PROPFIND",
            "/Projects",
            &[auth, ("Depth", "1")],
            b"",
        );
        assert_eq!(code, 207);
        let xml_str = String::from_utf8(xml).unwrap();
        assert!(xml_str.contains("/Projects/note.txt"));
        assert!(xml_str.contains("<D:getcontentlength>36</D:getcontentlength>"));

        // A changed shared folder or revision must never retarget a read or deletion.
        assert!(hdrs.contains("X-NX-Root:"));
        let path = "/Projects/note.txt";
        assert_eq!(raw_request(addr,"DELETE",path,&[auth,("X-NX-Root","old")],b"").0,409);
        assert_eq!(raw_request(addr,"DELETE",path,&[auth,("X-NX-Revision","old")],b"").0,412);
        assert_eq!(raw_request(addr,"GET",path,&[auth,("X-NX-Revision","old"),("Range","bytes=1-2")],b"").0,412);
        assert_eq!(fs::read(dir.join("Projects/note.txt")).unwrap(),payload);

        // Byte-range download
        let (code, hdrs, part) = raw_request(
            addr,
            "GET",
            "/Projects/note.txt",
            &[auth, ("Range", "bytes=10-19")],
            b"",
        );
        assert_eq!(code, 206);
        assert!(hdrs.contains("Content-Range: bytes 10-19/36"));
        assert_eq!(part, b"abcdefghij");

        // MOVE
        let (code, _, _) = raw_request(
            addr,
            "MOVE",
            "/Projects/note.txt",
            &[
                auth,
                ("Destination", &format!("http://{addr}/Projects/NOTE.txt")),
                ("Overwrite", "F"),
            ],
            b"",
        );
        assert!(code == 201 || code == 204);
        let (code, _, body) = raw_request(addr, "GET", "/Projects/NOTE.txt", &[auth], b"");
        assert_eq!(code, 200);
        assert_eq!(body, payload);

        // DELETE folder recursively
        let (code, _, _) = raw_request(addr, "DELETE", "/Projects", &[auth], b"");
        assert_eq!(code, 204);
        assert!(!dir.join("Projects").exists());

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn fast_companion_parallel_chunked_upload_abort_and_search_work() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("FAST".to_string()), true);
        let auth = ("Authorization", "Bearer FAST");

        // Seed an existing file to verify abort preserves it untouched.
        let original = b"ORIGINAL-CONTENT-MUST-SURVIVE";
        fs::write(dir.join("keep.bin"), original).unwrap();

        // 1. Init chunked upload with overwrite=true, write chunk, then ABORT.
        let init_body = r#"{"path":"/keep.bin","size":1024,"overwrite":true}"#;
        let (code, _, resp) = raw_request(addr, "POST", "/_nx/v1/upload/init", &[auth], init_body.as_bytes());
        assert_eq!(code, 201);
        let parsed = parse_flat_json_object(&String::from_utf8(resp).unwrap()).unwrap();
        let id = match parsed.get("id") {
            Some(JsonVal::Str(s)) => s.clone(),
            _ => panic!("missing id"),
        };
        let (code, _, _) = raw_request(addr, "PUT", &format!("/_nx/v1/upload/{id}?offset=0"), &[auth], &[0xAA; 512]);
        assert_eq!(code, 200);
        let (code, _, _) = raw_request(addr, "DELETE", &format!("/_nx/v1/upload/{id}"), &[auth], b"");
        assert_eq!(code, 204);
        assert_eq!(fs::read(dir.join("keep.bin")).unwrap(), original);

        // 2. Parallel out-of-order 4-chunk upload with SHA-256 verification.
        let total = 512 * 1024usize;
        let data: Vec<u8> = (0..total).map(|i| ((i * 37 + 13) & 0xff) as u8).collect();
        let mut h = Sha256::new();
        h.update(&data);
        let expected_sha = h.finalize_hex();

        let init_body = format!(r#"{{"path":"/parallel.bin","size":{total},"overwrite":true}}"#);
        let (code, _, resp) = raw_request(addr, "POST", "/_nx/v1/upload/init", &[auth], init_body.as_bytes());
        assert_eq!(code, 201);
        let parsed = parse_flat_json_object(&String::from_utf8(resp).unwrap()).unwrap();
        let up_id = match parsed.get("id") {
            Some(JsonVal::Str(s)) => s.clone(),
            _ => panic!("missing id"),
        };

        // Upload 4 chunks concurrently out of order from 4 threads.
        let data_arc = Arc::new(data.clone());
        let mut handles = Vec::new();
        for chunk_idx in [3usize, 1, 2, 0] {
            let d = data_arc.clone();
            let uid = up_id.clone();
            handles.push(thread::spawn(move || {
                let offset = chunk_idx * 128 * 1024;
                let slice = &d[offset..offset + 128 * 1024];
                let (c, _, _) = raw_request(
                    addr,
                    "PUT",
                    &format!("/_nx/v1/upload/{uid}?offset={offset}"),
                    &[("Authorization", "Bearer FAST")],
                    slice,
                );
                assert_eq!(c, 200);
            }));
        }
        for handle in handles {
            handle.join().unwrap();
        }

        let commit_body = format!(r#"{{"sha256":"{expected_sha}"}}"#);
        let (code, _, resp) = raw_request(
            addr,
            "POST",
            &format!("/_nx/v1/upload/{up_id}/commit"),
            &[auth],
            commit_body.as_bytes(),
        );
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&resp).contains(&expected_sha));
        assert_eq!(fs::read(dir.join("parallel.bin")).unwrap(), data);

        // 3. Server-side stat + SHA-256, fast list, measure, and search.
        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/stat?path=/parallel.bin&sha256=1", &[auth], b"");
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&body).contains(&expected_sha));

        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/search?path=/&q=para", &[auth], b"");
        assert_eq!(code, 200);
        assert!(String::from_utf8_lossy(&body).contains("parallel.bin"));

        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/measure?path=/", &[auth], b"");
        assert_eq!(code, 200);
        let text = String::from_utf8_lossy(&body);
        assert!(text.contains("\"files\":2"));
        assert!(text.contains("\"complete\":true"));

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn disabled_fast_extensions_acts_as_pure_standard_webdav() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Anonymous, false);
        let (code, hdrs, _) = raw_request(addr, "OPTIONS", "/", &[], b"");
        assert_eq!(code, 200);
        assert!(hdrs.contains("DAV: 1, 2"));
        assert!(!hdrs.contains("X-NewExplorer-Companion"));

        let (code, _, _) = raw_request(addr, "GET", "/_nx/v1/caps", &[], b"");
        assert_eq!(code, 404);

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn b77_finish_write_preserves_resets() {
        finish_write(Err(io::ErrorKind::NotConnected.into())).unwrap();
        for kind in [io::ErrorKind::ConnectionReset, io::ErrorKind::ConnectionAborted, io::ErrorKind::BrokenPipe] {
            assert_eq!(finish_write(Err(kind.into())).unwrap_err().kind(), kind);
        }
        assert_eq!(finish_write(Err(io::Error::from_raw_os_error(10054))).unwrap_err().raw_os_error(), Some(10054));
    }

    #[test]
    fn keep_alive_connection_rotates_after_request_budget() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Anonymous, true);

        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let mut reader = BufReader::new(s.try_clone().unwrap());

        for i in 1..=MAX_KEEPALIVE_REQUESTS {
            let req = format!(
                "GET /_nx/v1/caps HTTP/1.1\r\nHost: {addr}\r\nConnection: keep-alive\r\n\r\n"
            );
            s.write_all(req.as_bytes()).unwrap();
            s.flush().unwrap();

            let mut hdr = String::new();
            let mut content_len = 0usize;
            let mut saw_keep_alive = false;
            let mut saw_close = false;
            loop {
                let mut line = String::new();
                let n = std::io::BufRead::read_line(&mut reader, &mut line).unwrap();
                assert!(n > 0, "Unexpected EOF on request {i}");
                if line == "\r\n" || line == "\n" {
                    break;
                }
                let lower = line.to_ascii_lowercase();
                if let Some(v) = lower.strip_prefix("content-length:") {
                    content_len = v.trim().parse().unwrap();
                }
                if lower.starts_with("connection:") {
                    if lower.contains("keep-alive") {
                        saw_keep_alive = true;
                    }
                    if lower.contains("close") {
                        saw_close = true;
                    }
                }
                hdr.push_str(&line);
            }
            assert!(hdr.starts_with("HTTP/1.1 200 OK"), "Unexpected status on request {i}: {hdr}");
            let mut body = vec![0u8; content_len];
            reader.read_exact(&mut body).unwrap();

            if i < MAX_KEEPALIVE_REQUESTS {
                assert!(saw_keep_alive, "Expected keep-alive on request {i}");
                assert!(!saw_close, "Unexpected close on request {i}");
            } else {
                assert!(saw_close, "Expected Connection: close on request {i}");
            }
        }

        // Server must close cleanly right after the final rotated response.
        let mut extra = [0u8; 1];
        assert_eq!(reader.read(&mut extra).unwrap(), 0);

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    // NX073-02 S1-S8: Replace is checked against the destination revision the user approved.
    fn header_value(headers: &str, name: &str) -> Option<String> {
        headers.lines().find_map(|line| {
            let (k, v) = line.split_once(':')?;
            k.trim().eq_ignore_ascii_case(name).then(|| v.trim().to_string())
        })
    }

    fn head_revision(addr: SocketAddr, auth: (&str, &str), path: &str) -> String {
        let (code, hdrs, _) = raw_request(addr, "HEAD", path, &[auth], b"");
        assert_eq!(code, 200, "HEAD {path}");
        header_value(&hdrs, "X-NX-Revision").expect("X-NX-Revision")
    }

    fn pinned_move(addr: SocketAddr, auth: (&str, &str), from: &str, to: &str, rev: &str) -> (u16, String) {
        let dest = format!("http://{addr}{to}");
        let (code, hdrs, _) = raw_request(addr, "MOVE", from,
            &[auth, ("Destination", &dest), ("Overwrite", "T"), ("X-NX-Dest-Revision", rev)], b"");
        (code, hdrs)
    }

    fn chunked_init(addr: SocketAddr, auth: (&str, &str), body: &str) -> (u16, String, String) {
        let (code, hdrs, resp) = raw_request(addr, "POST", "/_nx/v1/upload/init", &[auth], body.as_bytes());
        let id = parse_flat_json_object(&String::from_utf8_lossy(&resp))
            .and_then(|m| match m.get("id") { Some(JsonVal::Str(s)) => Some(s.clone()), _ => None })
            .unwrap_or_default();
        (code, hdrs, id)
    }

    fn chunked_finish(addr: SocketAddr, auth: (&str, &str), id: &str, bytes: &[u8]) -> (u16, String) {
        let (code, _, _) = raw_request(addr, "PUT", &format!("/_nx/v1/upload/{id}?offset=0"), &[auth], bytes);
        assert_eq!(code, 200);
        let (code, hdrs, _) = raw_request(addr, "POST", &format!("/_nx/v1/upload/{id}/commit"), &[auth], b"{}");
        (code, hdrs)
    }

    #[test]
    fn s1_options_advertises_dest_revision() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("REV".to_string()), true);
        let (code, hdrs, _) = raw_request(addr, "OPTIONS", "/", &[("Authorization", "Bearer REV")], b"");
        assert_eq!(code, 200);
        let caps = header_value(&hdrs, "X-NewExplorer-Capabilities").unwrap();
        assert!(caps.split(',').any(|c| c.trim() == "dest-revision"), "{caps}");
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    /// Build 83 (second review): the iPhone moves a file onto another one within the PC in this one step.
    #[test]
    fn b83_review_a_move_within_the_pc_replaces_only_the_file_that_was_seen() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("MOVE".to_string()), true);
        let auth = ("Authorization", "Bearer MOVE");
        fs::create_dir(dir.join("from")).unwrap();
        fs::write(dir.join("from/a.txt"), b"moved").unwrap();
        fs::write(dir.join("a.txt"), b"seen").unwrap();
        let revision = || {
            let (code, hdrs, _) = raw_request(addr, "HEAD", "/a.txt", &[auth], b"");
            assert_eq!(code, 200);
            header_value(&hdrs, "X-NX-Revision").unwrap()
        };
        let to = format!("http://{addr}/a.txt");
        let send = |seen: &str, own: Option<&str>| {
            let mut headers = vec![auth, ("Destination", to.as_str()), ("Overwrite", "T"), ("X-NX-Dest-Revision", seen)];
            headers.extend(own.map(|v| ("X-NX-Revision", v)));
            raw_request(addr, "MOVE", "/from/a.txt", &headers, b"")
        };
        let seen = revision();
        fs::write(dir.join("a.txt"), b"newer, never seen").unwrap();
        let (code, hdrs, _) = send(&seen, None);
        assert_eq!(code, 412);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal").as_deref(), Some("destination-changed"));
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"newer, never seen");
        assert_eq!(fs::read(dir.join("from/a.txt")).unwrap(), b"moved");
        // Third review: while the iPhone asked, another program put another file in the place of the one to move.
        let own = head_revision(addr, auth, "/from/a.txt");
        fs::rename(dir.join("from/a.txt"), dir.join("from/first.txt")).unwrap();
        fs::write(dir.join("from/a.txt"), b"another file").unwrap();
        let (code, hdrs, _) = send(&revision(), Some(&own));
        assert_eq!(code, 412);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal").as_deref(), Some("source-changed"));
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"newer, never seen");
        assert_eq!(fs::read(dir.join("from/a.txt")).unwrap(), b"another file");
        fs::rename(dir.join("from/first.txt"), dir.join("from/a.txt")).unwrap();
        assert_eq!(send(&revision(), Some(&head_revision(addr, auth, "/from/a.txt"))).0, 204);
        assert_eq!(fs::read(dir.join("a.txt")).unwrap(), b"moved");
        assert!(!dir.join("from/a.txt").exists());
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    /// Build 84: a file or a folder that a program has open can't be renamed. The iPhone gets a clear no, not a "maybe".
    #[cfg(windows)]
    #[test]
    fn b84_a_move_of_something_that_is_open_is_a_clear_no() {
        use std::os::windows::fs::OpenOptionsExt;
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("OPEN".to_string()), true);
        fs::create_dir(dir.join("Photos")).unwrap();
        for name in ["a.txt", "c.txt"] { fs::write(dir.join(name), b"old").unwrap(); }
        let names = || {
            let mut all: Vec<_> = fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
            all.sort();
            all
        };
        for (name, new) in [("a.txt", "b.txt"), ("c.txt", "C.txt"), ("Photos", "Photos 2")] {
            let before = names();
            let to = format!("http://{addr}/{}", new.replace(' ', "%20"));
            let send = || raw_request(addr, "MOVE", &format!("/{name}"),
                &[("Authorization", "Bearer OPEN"), ("Destination", &to), ("Overwrite", "F")], b"");
            // Others may read and write it meanwhile, but not rename it. The flag is needed for a folder.
            let open = fs::OpenOptions::new().read(true).share_mode(3).custom_flags(0x0200_0000).open(dir.join(name)).unwrap();
            let (code, hdrs, body) = send();
            assert_eq!(code, 409, "{name}");
            assert_eq!(String::from_utf8(body).unwrap(), "A program on the PC has it open.");
            assert_eq!(header_value(&hdrs, REFUSAL_HEADER).as_deref(), Some("in-use"));
            assert_eq!(names(), before, "{name}");
            drop(open);
            assert!(matches!(send().0, 201 | 204), "{name}");
            assert!(names().contains(&new.to_string()) && !names().contains(&name.to_string()), "{name}");
        }
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn diagnostics_endpoint_is_advertised_and_needs_the_key() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("DIAG".to_string()), true);
        let (code, hdrs, _) = raw_request(addr, "OPTIONS", "/", &[("Authorization", "Bearer DIAG")], b"");
        assert_eq!(code, 200);
        let caps = header_value(&hdrs, "X-NewExplorer-Capabilities").unwrap();
        assert!(caps.split(',').any(|c| c.trim() == "diagnostics"), "{caps}");
        // Build 76 (NX076-09): an iPhone asks to trust only a PC that needs Approve here.
        assert!(caps.split(',').any(|c| c.trim() == "pairing-v2"), "{caps}");
        let (code, _, _) = raw_request(addr, "GET", "/_nx/v1/diagnostics", &[], b"");
        assert_eq!(code, 401);
        let (code, hdrs, body) = raw_request(addr, "GET", "/_nx/v1/diagnostics", &[("Authorization", "Bearer DIAG")], b"");
        assert_eq!(code, 200);
        assert!(header_value(&hdrs, "Content-Type").unwrap().starts_with("application/x-ndjson"));
        for line in String::from_utf8(body).unwrap().lines() {
            let v: serde_json::Value = serde_json::from_str(line).unwrap();
            assert_eq!(v["schema"], 72);
        }
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn s2_to_s6_pinned_move_replaces_only_the_approved_file() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("REV".to_string()), true);
        let auth = ("Authorization", "Bearer REV");

        // S2: unchanged destination is replaced.
        fs::write(dir.join("test.txt"), b"old").unwrap();
        fs::write(dir.join(".NX-put-1"), b"new").unwrap();
        let rev = head_revision(addr, auth, "/test.txt");
        let (code, _) = pinned_move(addr, auth, "/.NX-put-1", "/test.txt", &rev);
        assert_eq!(code, 204);
        assert_eq!(fs::read(dir.join("test.txt")).unwrap(), b"new");

        // S3: edited after approval: 412 with the refusal header, both copies kept.
        let rev = head_revision(addr, auth, "/test.txt");
        fs::write(dir.join("test.txt"), b"edited on the PC").unwrap();
        fs::write(dir.join(".NX-put-2"), b"newer").unwrap();
        let (code, hdrs) = pinned_move(addr, auth, "/.NX-put-2", "/test.txt", &rev);
        assert_eq!(code, 412);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal").as_deref(), Some("destination-changed"));
        assert_eq!(fs::read(dir.join("test.txt")).unwrap(), b"edited on the PC");
        assert_eq!(fs::read(dir.join(".NX-put-2")).unwrap(), b"newer");

        // S4: deleted after approval: 412, nothing created at the approved name.
        let rev = head_revision(addr, auth, "/test.txt");
        fs::remove_file(dir.join("test.txt")).unwrap();
        let (code, hdrs) = pinned_move(addr, auth, "/.NX-put-2", "/test.txt", &rev);
        assert_eq!(code, 412);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal").as_deref(), Some("destination-changed"));
        assert!(!dir.join("test.txt").exists());

        // S5: recreated under the same name: 412.
        fs::write(dir.join("test.txt"), b"same").unwrap();
        let rev = head_revision(addr, auth, "/test.txt");
        thread::sleep(Duration::from_millis(20));
        fs::write(dir.join("test.tmp"), b"same").unwrap();
        fs::rename(dir.join("test.tmp"), dir.join("test.txt")).unwrap();
        let (code, _) = pinned_move(addr, auth, "/.NX-put-2", "/test.txt", &rev);
        assert_eq!(code, 412);
        assert_eq!(fs::read(dir.join("test.txt")).unwrap(), b"same");

        // S6: malformed revisions are refused with 400, never treated as absent.
        let rev = head_revision(addr, auth, "/test.txt");
        for bad in ["", "abc", "not-a-revision-not-a-revision-not-a-revision-not-a-revision-xx"] {
            let (code, _) = pinned_move(addr, auth, "/.NX-put-2", "/test.txt", bad);
            assert_eq!(code, 400, "{bad:?}");
        }
        let dest = format!("http://{addr}/copy.txt");
        let (code, _, _) = raw_request(addr, "COPY", "/test.txt",
            &[auth, ("Destination", &dest), ("X-NX-Dest-Revision", &rev)], b"");
        assert_eq!(code, 400);
        assert_eq!(fs::read(dir.join("test.txt")).unwrap(), b"same");
        assert_eq!(fs::read(dir.join(".NX-put-2")).unwrap(), b"newer");

        // Unpinned MOVE keeps its old behaviour, with no refusal header on a plain conflict.
        let dest = format!("http://{addr}/test.txt");
        let (code, hdrs, _) = raw_request(addr, "MOVE", "/.NX-put-2",
            &[auth, ("Destination", &dest), ("Overwrite", "F")], b"");
        assert_eq!(code, 409);
        assert!(header_value(&hdrs, "X-NX-Refusal").is_none());
        let (code, _, _) = raw_request(addr, "MOVE", "/.NX-put-2",
            &[auth, ("Destination", &dest), ("Overwrite", "T")], b"");
        assert_eq!(code, 204);
        assert_eq!(fs::read(dir.join("test.txt")).unwrap(), b"newer");

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn s7_pinned_chunked_upload_is_checked_at_init_and_commit() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("REV".to_string()), true);
        let auth = ("Authorization", "Bearer REV");

        fs::write(dir.join("big.bin"), b"old").unwrap();
        let rev = head_revision(addr, auth, "/big.bin");
        let (code, _, id) = chunked_init(addr, auth,
            &format!(r#"{{"path":"/big.bin","size":4,"overwrite":true,"revision":"{rev}"}}"#));
        assert_eq!(code, 201);
        assert_eq!(chunked_finish(addr, auth, &id, b"new!").0, 200);
        assert_eq!(fs::read(dir.join("big.bin")).unwrap(), b"new!");

        // Changed before init: refused before staging.
        let rev = head_revision(addr, auth, "/big.bin");
        fs::write(dir.join("big.bin"), b"edited").unwrap();
        let (code, hdrs, _) = chunked_init(addr, auth,
            &format!(r#"{{"path":"/big.bin","size":4,"overwrite":true,"revision":"{rev}"}}"#));
        assert_eq!(code, 412);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal").as_deref(), Some("destination-changed"));

        // Changed during the upload: refused at commit with the header; PC copy kept.
        let rev = head_revision(addr, auth, "/big.bin");
        let (code, _, id) = chunked_init(addr, auth,
            &format!(r#"{{"path":"/big.bin","size":4,"overwrite":true,"revision":"{rev}"}}"#));
        assert_eq!(code, 201);
        fs::write(dir.join("big.bin"), b"edited during upload").unwrap();
        let (code, hdrs) = chunked_finish(addr, auth, &id, b"new!");
        assert_eq!(code, 412);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal").as_deref(), Some("destination-changed"));
        assert_eq!(fs::read(dir.join("big.bin")).unwrap(), b"edited during upload");

        // Deleted before init: refused, not created.
        let rev = head_revision(addr, auth, "/big.bin");
        fs::remove_file(dir.join("big.bin")).unwrap();
        let (code, _, _) = chunked_init(addr, auth,
            &format!(r#"{{"path":"/big.bin","size":4,"overwrite":true,"revision":"{rev}"}}"#));
        assert_eq!(code, 412);
        assert!(!dir.join("big.bin").exists());

        // Malformed revision values: 400.
        for bad in [r#""revision":"abc""#, r#""revision":12"#, r#""revision":true"#, r#""revision":"""#] {
            let (code, _, _) = chunked_init(addr, auth,
                &format!(r#"{{"path":"/big.bin","size":4,"overwrite":true,{bad}}}"#));
            assert_eq!(code, 400, "{bad}");
        }
        assert!(fs::read_dir(&dir).unwrap().flatten()
            .all(|e| !e.file_name().to_string_lossy().starts_with(".NX-up-")));

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn nx073_03_pinned_init_on_a_file_that_became_a_folder_is_412_unpinned_is_409() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("REV".to_string()), true);
        let auth = ("Authorization", "Bearer REV");

        // Pinned: the approved file became a folder before init. 412 with the refusal, nothing staged.
        fs::write(dir.join("big.bin"), b"old").unwrap();
        let rev = head_revision(addr, auth, "/big.bin");
        fs::remove_file(dir.join("big.bin")).unwrap();
        fs::create_dir(dir.join("big.bin")).unwrap();
        let (code, hdrs, _) = chunked_init(addr, auth,
            &format!(r#"{{"path":"/big.bin","size":4,"overwrite":true,"revision":"{rev}"}}"#));
        assert_eq!(code, 412);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal").as_deref(), Some("destination-changed"));
        assert!(dir.join("big.bin").is_dir());
        assert!(fs::read_dir(&dir).unwrap().flatten()
            .all(|e| !e.file_name().to_string_lossy().starts_with(".NX-up-")));

        // Unpinned: the original 409 for a folder at the name, without the refusal header.
        let (code, hdrs, _) = chunked_init(addr, auth, r#"{"path":"/big.bin","size":4,"overwrite":true}"#);
        assert_eq!(code, 409);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal"), None);

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn s8_older_requests_keep_their_status_and_gain_refusal_headers() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("REV".to_string()), true);
        let auth = ("Authorization", "Bearer REV");

        // Unpinned chunked upload whose destination changes: still 409, now with the header.
        fs::write(dir.join("big.bin"), b"old").unwrap();
        let (code, _, id) = chunked_init(addr, auth, r#"{"path":"/big.bin","size":4,"overwrite":true}"#);
        assert_eq!(code, 201);
        fs::write(dir.join("big.bin"), b"edited during upload").unwrap();
        let (code, hdrs) = chunked_finish(addr, auth, &id, b"new!");
        assert_eq!(code, 409);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal").as_deref(), Some("destination-changed"));
        assert_eq!(fs::read(dir.join("big.bin")).unwrap(), b"edited during upload");

        // A changed shared folder is labelled separately.
        let (code, hdrs, _) = raw_request(addr, "DELETE", "/big.bin", &[auth, ("X-NX-Root", "old")], b"");
        assert_eq!(code, 409);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal").as_deref(), Some("root-changed"));

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }


    /// Build 83 (section 6, rule 7): bench-v1 is gone; an older app sees no bench-v1 capability and never hangs.
    #[test]
    fn b83_older_app_sees_no_bench_v1_and_does_not_hang() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Token("NOBENCH".to_string()), true);
        let auth = ("Authorization", "Bearer NOBENCH");

        let (code, headers, _) = raw_request(addr, "OPTIONS", "/", &[auth], &[]);
        assert_eq!(code, 200);
        let caps = header_value(&headers, "X-NewExplorer-Capabilities").unwrap();
        assert!(!caps.split(',').any(|c| c.trim() == "bench-v1"), "OPTIONS must not advertise bench-v1: {caps}");

        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/caps", &[auth], &[]);
        assert_eq!(code, 200);
        let caps_json: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let feats: Vec<&str> = caps_json["features"].as_array().unwrap().iter().filter_map(|v| v.as_str()).collect();
        assert!(!feats.contains(&"bench-v1"), "caps must not advertise bench-v1: {feats:?}");

        // Direct call from an older client returns 404 promptly and never hangs.
        let (code, _, _) = raw_request(addr, "POST", "/_nx/v1/bench/open", &[auth], br#"{"direction":"send","bytes":10000}"#);
        assert_eq!(code, 404);

        // Stale X-NX-Bench header never touches the real shared folder.
        fs::write(dir.join("real.txt"), b"keep").unwrap();
        let (code, hdrs, _) = raw_request(addr, "DELETE", "/real.txt", &[auth, ("X-NX-Bench", "0123456789abcdef0123456789abcdef")], b"");
        assert_eq!(code, 404);
        assert_eq!(header_value(&hdrs, "X-NX-Refusal").as_deref(), Some("bench-closed"));
        assert!(dir.join("real.txt").exists(), "stale X-NX-Bench must never touch real share files");

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    /// Build 76 review (B76-03): a server with the Wi-Fi password `LANPASS`, HTTPS, the trust store in
    /// memory and "Allow other WebDAV apps (shared password)" as given.
    fn start_gated_server(shared: bool) -> (PathBuf, SocketAddr, TestListener, SharedPhoneTunnels, Arc<AtomicBool>, String, PathBuf) {
        start_gated_server_with(shared, Default::default())
    }

    fn start_gated_server_with(shared: bool, away: crate::away::SharedAway) -> (PathBuf, SocketAddr, TestListener, SharedPhoneTunnels, Arc<AtomicBool>, String, PathBuf) {
        let dir = std::env::temp_dir().join(format!("nx-gate-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let tls_dir = std::env::temp_dir().join(format!("nx-gate-tls-{}", generate_hex_id().unwrap()));
        let tls = Arc::new(CompanionTls::load_or_create(&tls_dir).unwrap());
        let fingerprint = tls.fingerprint().to_string();
        let tunnels: SharedPhoneTunnels = Default::default();
        tunnels.use_trust_in_memory(&fingerprint);
        let switch = Arc::new(AtomicBool::new(shared));
        let cfg = ServerConfig {
            phone_transfers: Default::default(),
            root: Arc::new(RwLock::new(dir.clone())),
            hostname: "test-pc".to_string(),
            auth: AuthMode::Token("LANPASS".to_string()),
            fast_extensions: true,
            max_streams: 4,
            lan_enabled: Arc::new(AtomicBool::new(true)),
            thumbnails: false,
            self_update: None,
            tls: Some(tls),
            phone_tunnels: tunnels.clone(),
            away,
            peer_id: String::new(),
            previews: None,
            shared_password: switch.clone(),
            gate: Gate::Open,
            cable: Some(CableSecret::new().unwrap()),
            road: Road::default(),
            visit: None,
            reach: Default::default(),
            shared: None,
        };
        let server = CompanionServer::bind("127.0.0.1:0", cfg).unwrap();
        let addr = server.local_addr();
        let listener = TestListener::start(server);
        (dir, addr, listener, tunnels, switch, fingerprint, tls_dir)
    }

    /// Pairs a phone named "iPhone" with this id and key, approves it on the PC and returns its grant.
    fn pair_and_approve(addr: SocketAddr, tunnels: &SharedPhoneTunnels, phone_id: &str, key: &str, pairing: &str) -> String {
        let lan = ("Authorization", "Bearer LANPASS");
        let (code, _, _) = raw_request(addr, "POST", "/_nx/v1/phone-key", &[lan,
            ("X-NX-Phone-Id", phone_id), ("X-NX-Phone-Name", "iPhone"), ("X-NX-Phone-Version", "2.0.76"),
            ("X-NX-Phone-Key", key), ("X-NX-Pairing-Id", pairing)], b"");
        assert_eq!(code, 200);
        // Before Approve there is no grant.
        let (_, _, body) = raw_request(addr, "GET", "/_nx/v1/pairing", &[lan, ("X-NX-Phone-Key", key), ("X-NX-Pairing-Id", pairing)], b"");
        assert!(!String::from_utf8_lossy(&body).contains("share_grant"));
        tunnels.change_trust("approve", pairing).unwrap();
        let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/pairing", &[lan, ("X-NX-Phone-Key", key), ("X-NX-Pairing-Id", pairing)], b"");
        assert_eq!(code, 200);
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let grant = v["share_grant"].as_str().expect("approved: grant given").to_string();
        assert!(crate::trust::clean_grant(&grant).is_some());
        // Another key for the same pairing gets nothing.
        let other = "z".repeat(43);
        let (_, _, body) = raw_request(addr, "GET", "/_nx/v1/pairing", &[lan, ("X-NX-Phone-Key", &other), ("X-NX-Pairing-Id", pairing)], b"");
        assert!(!String::from_utf8_lossy(&body).contains(&grant));
        grant
    }

    fn tls_status(addr: SocketAddr, fingerprint: &str, method: &str, path: &str, bearer: &str) -> String {
        tls_status_over(None, addr, fingerprint, method, path, bearer)
    }

    fn tls_status_over(line: Option<&[u8]>, addr: SocketAddr, fingerprint: &str, method: &str, path: &str, bearer: &str) -> String {
        let req = format!("{method} {path} HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {bearer}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
        let answer = tls_request_over(line, addr, fingerprint, req.as_bytes()).unwrap();
        answer.lines().next().unwrap_or("").to_string()
    }

    /// Build 76 review (B76-03): two iPhones with the same name each get their own grant. Revoking one
    /// ends its every way into the share, over the cable (plain loopback) and HTTPS, and nothing else;
    /// the shared Wi-Fi password only lets an iPhone pair while "Allow other WebDAV apps" is off.
    #[test]
    fn b76_03_revoking_one_iphone_ends_its_share_access_only() {
        let (dir, addr, shutdown, tunnels, switch, fp, tls_dir) = start_gated_server(false);
        fs::write(dir.join("doc.txt"), b"hello").unwrap();
        let grant_a = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), "pair-a-000000000000000000000001");
        let grant_b = pair_and_approve(addr, &tunnels, "PHONE-B", &"b".repeat(43), "pair-b-000000000000000000000001");
        assert_ne!(grant_a, grant_b);
        let ba = format!("Bearer {grant_a}");
        let bb = format!("Bearer {grant_b}");
        let a = ("Authorization", ba.as_str());
        let b = ("Authorization", bb.as_str());

        // Each grant opens the share.
        assert_eq!(raw_request(addr, "GET", "/doc.txt", &[a], b"").0, 200);
        assert_eq!(raw_request(addr, "PUT", "/a.txt", &[a], b"from A").0, 201);
        assert_eq!(raw_request(addr, "MKCOL", "/folder-a", &[a], b"").0, 201);
        assert_eq!(raw_request(addr, "GET", "/doc.txt", &[b], b"").0, 200);
        assert!(tls_status(addr, &fp, "GET", "/doc.txt", &grant_a).contains(" 200 "));

        // The shared password with the switch off: pairing and the description only.
        let lan = ("Authorization", "Bearer LANPASS");
        let (code, hdrs, _) = raw_request(addr, "GET", "/doc.txt", &[lan], b"");
        assert_eq!(code, 403);
        assert!(hdrs.contains("X-NX-Share: pair"), "{hdrs}");
        assert_eq!(raw_request(addr, "PUT", "/x.txt", &[lan], b"x").0, 403);
        assert_eq!(raw_request(addr, "POST", "/_nx/v1/copy", &[lan], br#"{"id":"0123456789abcdef0123456789abcdef","from":"/a","to":"/b"}"#).0, 403);
        assert_eq!(raw_request(addr, "OPTIONS", "/", &[lan], b"").0, 200);
        assert_eq!(raw_request(addr, "GET", "/_nx/v1/caps", &[lan], b"").0, 200);
        assert!(!dir.join("x.txt").exists());
        // Switched on in the Companion window: other WebDAV apps work with it again.
        switch.store(true, Ordering::SeqCst);
        assert_eq!(raw_request(addr, "GET", "/doc.txt", &[lan], b"").0, 200);
        switch.store(false, Ordering::SeqCst);

        // Revoke A on the PC.
        tunnels.change_trust("revoke", "pair-a-000000000000000000000001").unwrap();
        for (method, path, body) in [
            ("GET", "/doc.txt", &b""[..]),
            ("PUT", "/a2.txt", &b"late"[..]),
            ("DELETE", "/a.txt", &b""[..]),
            ("MKCOL", "/folder-a2", &b""[..]),
            ("PROPFIND", "/", &b""[..]),
            ("POST", "/_nx/v1/upload/init", &br#"{"path":"/u.bin","size":10}"#[..]),
            ("POST", "/_nx/v1/copy", &br#"{"id":"0123456789abcdef0123456789abcdef","from":"/a","to":"/b"}"#[..]),
        ] {
            let (code, hdrs, _) = raw_request(addr, method, path, &[a], body);
            assert_eq!(code, 401, "{method} {path} after revoke");
            assert!(hdrs.contains("X-NX-Share: check"), "{hdrs}");
            assert!(tls_status(addr, &fp, method, path, &grant_a).contains(" 401 "), "{method} {path} over HTTPS");
        }
        assert!(dir.join("a.txt").exists() && !dir.join("a2.txt").exists() && !dir.join("folder-a2").exists());
        // B is untouched.
        assert_eq!(raw_request(addr, "GET", "/doc.txt", &[b], b"").0, 200);
        assert!(tls_status(addr, &fp, "GET", "/doc.txt", &grant_b).contains(" 200 "));
        // A, paired again later, gets a new grant; the old one stays dead.
        let grant_a2 = pair_and_approve(addr, &tunnels, "PHONE-A", &"c".repeat(43), "pair-a-000000000000000000000002");
        assert_ne!(grant_a2, grant_a);
        assert_eq!(raw_request(addr, "GET", "/doc.txt", &[a], b"").0, 401);
        // Disconnect (pause) ends it too, Connect brings it back.
        tunnels.change_trust("disconnect", "pair-b-000000000000000000000001").unwrap();
        assert_eq!(raw_request(addr, "GET", "/doc.txt", &[b], b"").0, 401);
        tunnels.change_trust("connect", "pair-b-000000000000000000000001").unwrap();
        assert_eq!(raw_request(addr, "GET", "/doc.txt", &[b], b"").0, 200);

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    const PAIR_A: &str = "pair-a-000000000000000000000001";

    /// Build 87: the folders of this device and what it may do in each.
    fn set_rules(tunnels: &SharedPhoneTunnels, pairing: &str, rules: Rules) { tunnels.change_rules(pairing, Path::new("/"), |r| { *r = rules.clone(); Ok(()) }).unwrap(); }

    fn refusal(headers: &str) -> String { headers.lines().find_map(|l| l.strip_prefix("X-NX-Refusal: ")).unwrap_or("").to_string() }

    fn files_under(dir: &Path) -> std::collections::BTreeMap<String, Vec<u8>> {
        let mut all = std::collections::BTreeMap::new();
        for e in fs::read_dir(dir).unwrap().flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if e.path().is_dir() {
                all.insert(format!("{name}/"), Vec::new());
                all.extend(files_under(&e.path()).into_iter().map(|(n, v)| (format!("{name}/{n}"), v)));
            } else { all.insert(name, fs::read(e.path()).unwrap()); }
        }
        all
    }

    /// Build 87: every kind of change with every level, as real requests. What a level doesn't allow changes nothing on the disk.
    #[test]
    fn b87_each_level_with_real_requests() {
        let (dir, addr, shutdown, tunnels, _switch, fp, tls_dir) = start_gated_server(false);
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), PAIR_A);
        let bearer = format!("Bearer {grant}");
        let go = |method: &str, path: &str, more: &[(&str, &str)], body: &[u8]| {
            let mut all = vec![("Authorization", bearer.as_str())];
            all.extend_from_slice(more);
            raw_request(addr, method, path, &all, body)
        };
        let fill = || {
            for e in fs::read_dir(&dir).unwrap().flatten() { if e.path().is_dir() { fs::remove_dir_all(e.path()).unwrap() } else { fs::remove_file(e.path()).unwrap() } }
            fs::create_dir(dir.join("folder")).unwrap();
            fs::write(dir.join("a.txt"), b"hello").unwrap();
            fs::write(dir.join("b.txt"), b"other").unwrap();
        };
        let copy = |to: &str, overwrite: bool| serde_json::json!({ "id": generate_hex_id().unwrap(), "from": "/a.txt", "to": to, "overwrite": overwrite }).to_string();
        // What is asked, the level it needs, and the code when it is allowed.
        type Ask<'a> = (&'a str, &'a str, &'a str, Vec<(&'a str, &'a str)>, Vec<u8>);
        let asks: Vec<(Level, u16, Ask)> = vec![
            (Level::Look, 200, ("a file", "GET", "/a.txt", vec![], vec![])),
            (Level::Look, 207, ("a folder", "PROPFIND", "/", vec![("Depth", "1")], vec![])),
            (Level::Look, 200, ("the fast list", "GET", "/_nx/v1/list?path=/", vec![], vec![])),
            (Level::Look, 200, ("size and checksum", "GET", "/_nx/v1/stat?path=/a.txt&sha256=1", vec![], vec![])),
            (Level::Look, 200, ("the size of a folder", "GET", "/_nx/v1/measure?path=/folder", vec![], vec![])),
            (Level::Look, 200, ("search", "GET", "/_nx/v1/search?path=/&q=a", vec![], vec![])),
            (Level::Add, 201, ("a new folder", "MKCOL", "/new", vec![], vec![])),
            (Level::Add, 201, ("a file with a free name", "PUT", "/new.txt", vec![], b"new".to_vec())),
            (Level::Add, 201, ("the app's own unfinished file", "PUT", "/.NX-put-1", vec![], b"new".to_vec())),
            (Level::Add, 201, ("pieces with a free name", "POST", "/_nx/v1/upload/init", vec![], br#"{"path":"/big.bin","size":6}"#.to_vec())),
            (Level::Add, 202, ("a copy inside the PC", "POST", "/_nx/v1/copy", vec![], copy("/c.txt", false).into_bytes())),
            (Level::All, 204, ("a file with a name that is taken", "PUT", "/a.txt", vec![], b"new".to_vec())),
            (Level::All, 204, ("delete", "DELETE", "/a.txt", vec![], vec![])),
            (Level::All, 204, ("delete a folder", "DELETE", "/folder", vec![], vec![])),
            (Level::All, 201, ("rename", "MOVE", "/a.txt", vec![("Destination", "/c.txt"), ("Overwrite", "F")], vec![])),
            (Level::All, 201, ("move", "MOVE", "/a.txt", vec![("Destination", "/folder/a.txt"), ("Overwrite", "F")], vec![])),
            (Level::All, 204, ("move over a file", "MOVE", "/a.txt", vec![("Destination", "/b.txt"), ("Overwrite", "T")], vec![])),
            (Level::All, 201, ("pieces over a file", "POST", "/_nx/v1/upload/init", vec![], br#"{"path":"/a.txt","size":6,"overwrite":true}"#.to_vec())),
            (Level::All, 202, ("a copy over a file", "POST", "/_nx/v1/copy", vec![], copy("/b.txt", true).into_bytes())),
            (Level::Add, 201, ("a WebDAV copy", "COPY", "/a.txt", vec![("Destination", "/c.txt")], vec![])),
            (Level::All, 204, ("a WebDAV copy over a file", "COPY", "/a.txt", vec![("Destination", "/b.txt"), ("Overwrite", "T")], vec![])),
        ];
        for level in [Level::Look, Level::Add, Level::All] {
            set_rules(&tunnels, PAIR_A, Rules::shared(level));
            let caps: serde_json::Value = serde_json::from_slice(&go("GET", "/_nx/v1/caps", &[], b"").2).unwrap();
            assert_eq!((&caps["place"], &caps["level"], caps["places"].as_array().unwrap().len()), (&serde_json::json!("shared"), &serde_json::json!(level.word()), 1));
            assert_eq!(caps["places"][0]["level"], level.word());
            for (needs, good, (what, method, path, more, body)) in &asks {
                fill();
                let before = files_under(&dir);
                let (code, headers, words) = go(method, path, more, body);
                if level >= *needs {
                    // A small copy inside the PC can be done before the answer goes out.
                    assert!(code == *good || (*good == 202 && code == 200), "{what} with {level:?}: {code} {}", String::from_utf8_lossy(&words));
                    // A copy inside the PC goes on by itself.
                    if path.ends_with("/copy") { std::thread::sleep(Duration::from_millis(120)); }
                    if path.ends_with("/init") {
                        let id = serde_json::from_slice::<serde_json::Value>(&words).unwrap()["id"].as_str().unwrap().to_string();
                        assert!(go("DELETE", &format!("/_nx/v1/upload/{id}"), &[], b"").0 < 300);
                    }
                } else {
                    assert_eq!((code, refusal(&headers).as_str()), (403, "level"), "{what} with {level:?}");
                    assert!(String::from_utf8_lossy(&words).starts_with("In this folder of the PC, this device may"), "{what}");
                    assert_eq!(files_under(&dir), before, "{what} with {level:?}");
                    // The same over Wi-Fi.
                    if more.is_empty() && body.is_empty() { assert!(tls_status(addr, &fp, method, path, &grant).contains(" 403 "), "{what}"); }
                }
            }
        }
        // Also add: an unfinished file of the app gets its name and may go again. Nothing else.
        set_rules(&tunnels, PAIR_A, Rules::shared(Level::Add));
        fill();
        assert_eq!(go("PUT", "/.NX-put-1", &[], b"new").0, 201);
        assert_eq!(go("MOVE", "/.NX-put-1", &[("Destination", "/c.txt"), ("Overwrite", "F")], b"").0, 201);
        assert_eq!(go("PUT", "/.NX-put-2", &[], b"half").0, 201);
        assert_eq!(go("MOVE", "/.NX-put-2", &[("Destination", "/a.txt"), ("Overwrite", "T")], b"").0, 403);
        assert_eq!(go("DELETE", "/.NX-put-2", &[], b"").0, 204);
        assert_eq!(files_under(&dir), [("a.txt", &b"hello"[..]), ("b.txt", b"other"), ("c.txt", b"new"), ("folder/", b"")].into_iter().map(|(n, v)| (n.to_string(), v.to_vec())).collect());

        drop(shutdown);
        let _ = (fs::remove_dir_all(&dir), fs::remove_dir_all(&tls_dir));
    }

    /// Build 87: a text of each direction goes after its time, and nobody asked the engine for anything meanwhile.
    #[test]
    fn b87_the_engine_lets_a_text_go_by_itself() {
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server(false);
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), PAIR_A);
        tunnels.change_word("allow", PAIR_A, Word::Clipboard.word()).unwrap();
        tunnels.texts_kept().set_life(Duration::from_millis(500));
        let bearer = format!("Bearer {grant}");
        for from_the_phone in [true, false] {
            if from_the_phone {
                assert_eq!(raw_request(addr, "POST", "/_nx/v1/clipboard", &[("Authorization", bearer.as_str()), ("X-NX-Item", "0123456789abcdef")], b"hello").0, 200);
            } else {
                tunnels.text_to_phone(PAIR_A, "fedcba9876543210", "hello");
            }
            assert_eq!(tunnels.texts_kept().held(), 1, "{from_the_phone}");
            let until = Instant::now() + Duration::from_secs(10);
            while tunnels.texts_kept().held() > 0 && Instant::now() < until { thread::sleep(Duration::from_millis(20)); }
            assert_eq!(tunnels.texts_kept().held(), 0, "{from_the_phone}");
        }
        drop(shutdown);
        let _ = (fs::remove_dir_all(&dir), fs::remove_dir_all(&tls_dir));
    }

    /// Build 87: the page of this PC marks the drive of the shared folder, also when the request names another place.
    #[test]
    fn b87_the_marked_drive_is_the_one_of_the_shared_folder() {
        let folder = |p: &str| Arc::new(RwLock::new(PathBuf::from(p)));
        let config = ServerConfig {
            phone_transfers: Default::default(), root: folder(r"C:\Plans"), shared: Some(folder(r"D:\Shared")), hostname: "test-pc".to_string(),
            auth: AuthMode::Token("LANPASS".to_string()), fast_extensions: true, max_streams: 4, lan_enabled: Arc::new(AtomicBool::new(true)), thumbnails: false,
            self_update: None, tls: None, phone_tunnels: Default::default(), away: Default::default(), peer_id: String::new(), previews: None,
            shared_password: Arc::new(AtomicBool::new(false)), gate: Gate::Open, cable: None, road: Road::default(), visit: None, reach: Default::default(),
        };
        assert_eq!(config.this_pc().shared_drive, Some('D'));
        // A device without a place has no folder at all.
        let config = ServerConfig { root: folder(""), ..config };
        assert_eq!(config.this_pc().shared_drive, Some('D'));
    }

    /// Build 87: two places with different levels, and every way out of one.
    #[test]
    fn b87_no_way_leads_out_of_a_place() {
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server(false);
        let base = std::env::temp_dir().join(format!("nx-places-{}", generate_hex_id().unwrap()));
        let (plans, secret) = (base.join("Plans"), base.join("Secret"));
        for d in [&plans, &secret] { fs::create_dir_all(d).unwrap(); }
        fs::write(dir.join("shared.txt"), b"shared").unwrap();
        fs::write(plans.join("plan.txt"), b"plan").unwrap();
        fs::write(secret.join("secret.txt"), b"SECRET").unwrap();
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), PAIR_A);
        let other = pair_and_approve(addr, &tunnels, "PHONE-B", &"b".repeat(43), "pair-b-000000000000000000000001");
        let (bearer, second) = (format!("Bearer {grant}"), format!("Bearer {other}"));
        let go = |place: Option<&str>, method: &str, path: &str, more: &[(&str, &str)], body: &[u8]| {
            let mut all = vec![("Authorization", bearer.as_str())];
            all.extend(place.map(|p| ("X-NX-Place", p)));
            all.extend_from_slice(more);
            raw_request(addr, method, path, &all, body)
        };
        tunnels.change_rules(PAIR_A, &dir, |r| r.add(Some(&plans), Level::Look, &dir)).unwrap();
        let caps: serde_json::Value = serde_json::from_slice(&go(None, "GET", "/_nx/v1/caps", &[], b"").2).unwrap();
        let id = caps["places"][1]["id"].as_str().unwrap().to_string();
        assert_eq!((&caps["places"][1]["name"], &caps["places"][1]["level"]), (&serde_json::json!("Plans"), &serde_json::json!("look")));
        assert!(!caps.to_string().contains("nx-places"), "no path of the PC");
        let plan = Some(id.as_str());
        // Each place has its own root, its own ID and its own level.
        assert_eq!(go(plan, "GET", "/plan.txt", &[], b"").2, b"plan");
        assert_eq!(go(None, "GET", "/shared.txt", &[], b"").2, b"shared");
        assert_eq!(go(plan, "GET", "/shared.txt", &[], b"").0, 404);
        let own: serde_json::Value = serde_json::from_slice(&go(plan, "GET", "/_nx/v1/caps", &[], b"").2).unwrap();
        assert_eq!((&own["place"], &own["level"]), (&serde_json::json!(id), &serde_json::json!("look")));
        assert_ne!(own["root_id"], caps["root_id"]);
        assert_eq!(refusal(&go(plan, "DELETE", "/plan.txt", &[], b"").1), "level");

        // Out of it, by every kind of path.
        let (up, whole) = (secret.join("secret.txt"), dir.join("shared.txt"));
        let mut ways = vec!["/../Secret/secret.txt".to_string(), "/%2e%2e/Secret/secret.txt".into(), "/..%5cSecret%5csecret.txt".into(), "/x/../../Secret/secret.txt".into(),
            up.to_string_lossy().into_owned(), format!("/{}", up.to_string_lossy()), whole.to_string_lossy().into_owned()];
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&secret, plans.join("link")).unwrap();
            ways.extend(["/link/secret.txt".into(), "/link/".into()]);
        }
        ways.push("/../PLANS/../secret/SECRET.TXT".into());
        for way in &ways {
            let seen = go(plan, "GET", way, &[], b"");
            assert!(seen.0 >= 400 && !String::from_utf8_lossy(&seen.2).contains("SECRET"), "{way}: {}", seen.0);
            let list = go(plan, "GET", &format!("/_nx/v1/list?path={}", way.replace('\\', "%5c")), &[], b"");
            assert!(list.0 >= 400 || !String::from_utf8_lossy(&list.2).contains("secret.txt"), "{way}");
            // With everything allowed in this place it still ends at its edge.
            set_level(&tunnels, &id, Level::All);
            assert!(go(plan, "PUT", way, &[], b"over").0 >= 400, "{way}");
            assert!(go(plan, "DELETE", way, &[], b"").0 >= 400, "{way}");
            assert!(go(plan, "MOVE", "/plan.txt", &[("Destination", way), ("Overwrite", "T")], b"").0 >= 400, "{way}");
            set_level(&tunnels, &id, Level::Look);
        }
        assert_eq!((fs::read(&up).unwrap(), fs::read(&whole).unwrap(), fs::read(plans.join("plan.txt")).unwrap()), (b"SECRET".to_vec(), b"shared".to_vec(), b"plan".to_vec()));

        // A place of another device, one that nobody has, and nonsense.
        let as_other = |place: &str| raw_request(addr, "GET", "/plan.txt", &[("Authorization", second.as_str()), ("X-NX-Place", place)], b"");
        assert_eq!((as_other(&id).0, refusal(&as_other(&id).1)), (403, "place-closed".into()));
        for odd in ["", "x", "SHARED", "/", "../", &id.to_uppercase()] {
            assert_eq!(go(Some(odd), "GET", "/shared.txt", &[], b"").0, 403, "{odd:?}");
        }
        // An upload belongs to the place where it began, also with the same device.
        let (code, _, body) = go(None, "POST", "/_nx/v1/upload/init", &[], br#"{"path":"/up.bin","size":4}"#);
        assert_eq!(code, 201);
        let up = serde_json::from_slice::<serde_json::Value>(&body).unwrap()["id"].as_str().unwrap().to_string();
        set_level(&tunnels, &id, Level::All);
        assert_eq!(go(plan, "PUT", &format!("/_nx/v1/upload/{up}?offset=0"), &[], b"data").0, 404);
        assert_eq!(go(plan, "POST", &format!("/_nx/v1/upload/{up}/commit"), &[], b"{}").0, 404);
        assert_eq!(go(None, "PUT", &format!("/_nx/v1/upload/{up}?offset=0"), &[], b"data").0, 200);
        assert_eq!(go(None, "POST", &format!("/_nx/v1/upload/{up}/commit"), &[], b"{}").0, 200);
        assert_eq!(fs::read(dir.join("up.bin")).unwrap(), b"data");

        // The folder goes, as with a drive that is pulled out: this place answers so, and the other one works.
        fs::rename(&plans, base.join("away")).unwrap();
        let gone = go(plan, "GET", "/plan.txt", &[], b"");
        assert_eq!((gone.0, refusal(&gone.1).as_str()), (404, "place-gone"));
        assert_eq!(go(plan, "PUT", "/new.txt", &[], b"x").0, 404);
        assert_eq!(go(plan, "MKCOL", "/", &[], b"").0, 404);
        assert!(!plans.exists());
        assert_eq!(go(None, "GET", "/shared.txt", &[], b"").0, 200);
        // It is taken away in the window.
        tunnels.change_rules(PAIR_A, &dir, |r| { r.remove(&id); Ok(()) }).unwrap();
        fs::rename(base.join("away"), &plans).unwrap();
        assert_eq!(refusal(&go(plan, "GET", "/plan.txt", &[], b"").1), "place-closed");

        drop(shutdown);
        for d in [&dir, &base, &tls_dir] { let _ = fs::remove_dir_all(d); }
    }

    /// Build 87: Windows also knows a file by a short name, such as `PROGRA~1`, and doesn't tell capitals apart. Neither gives a second place or
    /// gets round a name that is taken.
    #[cfg(windows)]
    #[test]
    fn b87_a_short_name_or_other_capitals_change_nothing() {
        use std::os::windows::ffi::{OsStrExt, OsStringExt};
        #[link(name = "kernel32")]
        extern "system" { fn GetShortPathNameW(long: *const u16, short: *mut u16, len: u32) -> u32; }
        let short = |path: &Path| {
            let (long, mut out) = (path.as_os_str().encode_wide().chain([0]).collect::<Vec<u16>>(), [0u16; 1024]);
            let n = unsafe { GetShortPathNameW(long.as_ptr(), out.as_mut_ptr(), out.len() as u32) } as usize;
            PathBuf::from(std::ffi::OsString::from_wide(&out[..n.min(1023)]))
        };
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server(false);
        let base = std::env::temp_dir().join(format!("nx-short-{}", generate_hex_id().unwrap()));
        let long = base.join("Long name of a folder");
        fs::create_dir_all(long.join("inside")).unwrap();
        fs::write(long.join("Long name of a file.txt"), b"hello").unwrap();
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), PAIR_A);
        tunnels.change_rules(PAIR_A, &dir, |r| r.add(Some(&long), Level::Add, &dir)).unwrap();
        let other_case = PathBuf::from(long.to_string_lossy().to_uppercase());
        let brief = short(&long);
        // A drive can be set up without short names. Then this is the long one once more.
        for again in [&brief, &other_case, &brief.join("inside"), &other_case.join("INSIDE")] {
            assert!(tunnels.change_rules(PAIR_A, &dir, |r| r.add(Some(again), Level::All, &dir)).is_err(), "{}", again.display());
        }
        let bearer = format!("Bearer {grant}");
        let id = tunnels.trusted_devices().0[0].rules.places[1].id();
        let file = short(&long.join("Long name of a file.txt"));
        for name in [file.file_name().unwrap().to_str().unwrap().replace(' ', "%20"), "LONG%20NAME%20OF%20A%20FILE.TXT".into()] {
            let go = |method: &str, body: &[u8]| raw_request(addr, method, &format!("/{name}"), &[("Authorization", bearer.as_str()), ("X-NX-Place", id.as_str())], body).0;
            assert_eq!((go("GET", b""), go("PUT", b"over"), go("DELETE", b"")), (200, 403, 403), "{name}");
        }
        assert_eq!(fs::read(long.join("Long name of a file.txt")).unwrap(), b"hello");
        drop(shutdown);
        for d in [&dir, &base, &tls_dir] { let _ = fs::remove_dir_all(d); }
    }

    fn set_level(tunnels: &SharedPhoneTunnels, place: &str, level: Level) { tunnels.change_rules(PAIR_A, Path::new("/"), |r| { r.set_level(place, level); Ok(()) }).unwrap(); }

    /// Build 87: a level that goes down counts at once, also for what runs already: pieces of an upload, a copy inside the PC, a file on its way
    /// to the device. What was there stays.
    #[test]
    fn b87_a_rule_that_gets_narrower_holds_for_what_runs() {
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server(false);
        fs::write(dir.join("a.txt"), b"hello").unwrap();
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), PAIR_A);
        let bearer = format!("Bearer {grant}");
        let go = |method: &str, path: &str, body: &[u8]| raw_request(addr, method, path, &[("Authorization", bearer.as_str())], body);
        let begin = |body: &[u8]| {
            let (code, _, v) = go("POST", "/_nx/v1/upload/init", body);
            assert_eq!(code, 201);
            serde_json::from_slice::<serde_json::Value>(&v).unwrap()["id"].as_str().unwrap().to_string()
        };
        // Everything when it began, "also add" at its end: it may not replace any more, and with a free name it may still end.
        let (over, free) = (begin(br#"{"path":"/a.txt","size":3,"overwrite":true}"#), begin(br#"{"path":"/new.txt","size":3}"#));
        for id in [&over, &free] { assert_eq!(go("PUT", &format!("/_nx/v1/upload/{id}?offset=0"), b"new").0, 200); }
        set_rules(&tunnels, PAIR_A, Rules::shared(Level::Add));
        let end = go("POST", &format!("/_nx/v1/upload/{over}/commit"), b"{}");
        assert_eq!((end.0, refusal(&end.1).as_str(), fs::read(dir.join("a.txt")).unwrap()), (403, "level", b"hello".to_vec()));
        assert_eq!(go("POST", &format!("/_nx/v1/upload/{free}/commit"), b"{}").0, 200);
        // Down to looking: neither a piece more nor the end.
        let late = begin(br#"{"path":"/late.txt","size":6}"#);
        assert_eq!(go("PUT", &format!("/_nx/v1/upload/{late}?offset=0"), b"one").0, 200);
        set_rules(&tunnels, PAIR_A, Rules::shared(Level::Look));
        assert_eq!(go("PUT", &format!("/_nx/v1/upload/{late}?offset=3"), b"two").0, 403);
        assert_eq!(go("POST", &format!("/_nx/v1/upload/{late}/commit"), b"{}").0, 403);
        assert!(!dir.join("late.txt").exists());
        // Its own unfinished file may still go.
        assert!(matches!(go("DELETE", &format!("/_nx/v1/upload/{late}"), b"").0, 200 | 204));

        // A file of the PC that is on its way while the place is taken away stops.
        let size = 96 * 1024 * 1024;
        fs::write(dir.join("big.bin"), vec![5u8; size]).unwrap();
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        s.write_all(format!("GET /big.bin HTTP/1.1\r\nHost: x\r\nAuthorization: {bearer}\r\nConnection: close\r\n\r\n").as_bytes()).unwrap();
        let (mut piece, mut got) = (vec![0u8; 256 * 1024], 0);
        while got < 1024 * 1024 { got += s.read(&mut piece).unwrap(); }
        tunnels.change_rules(PAIR_A, &dir, |r| { r.remove(crate::rules::SHARED); Ok(()) }).unwrap();
        loop { match s.read(&mut piece) { Ok(0) | Err(_) => break, Ok(n) => got += n } }
        assert!(got < size, "{got}");
        let closed = go("GET", "/a.txt", b"");
        assert_eq!((closed.0, refusal(&closed.1).as_str()), (403, "place-closed"));
        // A device without a place can still ask how things are, and hears that there is none.
        let caps: serde_json::Value = serde_json::from_slice(&go("GET", "/_nx/v1/caps", b"").2).unwrap();
        assert_eq!((&caps["places"], &caps["level"]), (&serde_json::json!([]), &serde_json::json!("nothing")));

        drop(shutdown);
        let _ = (fs::remove_dir_all(&dir), fs::remove_dir_all(&tls_dir));
    }

    /// Build 87: the same for a WebDAV copy inside the PC. Windows copies in one go, so it is asked at the end: nothing is replaced any more.
    #[test]
    fn b87_a_webdav_copy_replaces_nothing_when_the_rule_gets_narrower() {
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server(false);
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), PAIR_A);
        fs::write(dir.join("big.bin"), vec![5u8; 64 * 1024 * 1024]).unwrap();
        // The disk can be faster than the change of the rule. So it is tried until the change came in the middle of a copy.
        let stopped = (0..20).any(|_| {
            set_rules(&tunnels, PAIR_A, Rules::shared(Level::All));
            fs::write(dir.join("old.bin"), b"old").unwrap();
            let (done, hear) = (Arc::new(AtomicBool::new(false)), grant.clone());
            let ends = done.clone();
            let copy = thread::spawn(move || {
                let bearer = format!("Bearer {hear}");
                let out = raw_request(addr, "COPY", "/big.bin", &[("Authorization", bearer.as_str()), ("Destination", "/old.bin"), ("Overwrite", "T")], b"");
                ends.store(true, Ordering::SeqCst);
                out
            });
            let began = || fs::read_dir(&dir).unwrap().flatten().any(|e| e.file_name().to_string_lossy().starts_with(".NX-copy-"));
            while !began() && !done.load(Ordering::SeqCst) { thread::yield_now(); }
            set_rules(&tunnels, PAIR_A, Rules::shared(Level::Add));
            let (code, _, words) = copy.join().unwrap();
            assert!(!began(), "nothing of it stays");
            if code == 403 {
                assert_eq!(String::from_utf8_lossy(&words), crate::fs_ops::NARROWED);
                assert_eq!(fs::read(dir.join("old.bin")).unwrap(), b"old");
            }
            code == 403
        });
        assert!(stopped, "a copy that had begun replaced the file each time");
        drop(shutdown);
        let _ = (fs::remove_dir_all(&dir), fs::remove_dir_all(&tls_dir));
    }

    /// Build 87: a large file that is being written in one piece stops too, with words, and nothing of it stays.
    #[test]
    fn b87_a_file_that_is_written_stops_when_the_rule_gets_narrower() {
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server(false);
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), PAIR_A);
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        s.set_write_timeout(Some(Duration::from_secs(10))).unwrap();
        let size = 64 * 1024 * 1024;
        s.write_all(format!("PUT /big.bin HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {grant}\r\nContent-Length: {size}\r\nConnection: close\r\n\r\n").as_bytes()).unwrap();
        let piece = vec![7u8; 1024 * 1024];
        for _ in 0..4 { s.write_all(&piece).unwrap(); }
        set_rules(&tunnels, PAIR_A, Rules::shared(Level::Look));
        // It may close the line before everything is sent.
        for _ in 4..64 { if s.write_all(&piece).is_err() { break; } }
        let mut answer = Vec::new();
        let _ = s.read_to_end(&mut answer);
        let answer = String::from_utf8_lossy(&answer).into_owned();
        assert!(!answer.contains(" 201 "), "{answer}");
        if !answer.is_empty() { assert!(answer.starts_with("HTTP/1.1 403"), "{answer}"); }
        assert!(files_under(&dir).is_empty(), "{:?}", files_under(&dir).keys());

        drop(shutdown);
        let _ = (fs::remove_dir_all(&dir), fs::remove_dir_all(&tls_dir));
    }

    /// Build 76 review (B76-03): a download that started before Revoke stops within a few MiB.
    #[test]
    fn b76_03_a_download_stops_when_its_iphone_is_revoked() {
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server(false);
        let size: usize = 96 * 1024 * 1024;
        fs::write(dir.join("big.bin"), vec![5u8; size]).unwrap();
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), "pair-a-000000000000000000000001");
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        s.write_all(format!("GET /big.bin HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {grant}\r\nConnection: close\r\n\r\n").as_bytes()).unwrap();
        let mut first = vec![0u8; 1024 * 1024];
        s.read_exact(&mut first).unwrap();
        assert!(String::from_utf8_lossy(&first[..64]).starts_with("HTTP/1.1 200"));
        tunnels.change_trust("revoke", "pair-a-000000000000000000000001").unwrap();
        let mut rest = Vec::new();
        let _ = s.read_to_end(&mut rest);
        let got = first.len() + rest.len();
        assert!(got < size / 2, "stopped early, got {got} of {size}");
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    /// Build 80 (NX080-05): Send report from the iPhone. A trusted iPhone and the cable session may; the shared
    /// password, no key and a GET may not. One report at a time, one every 5 s, and the body stays small.
    #[test]
    fn b80_report_route_gates_and_answers() {
        let (dir, addr, shutdown, tunnels, switch, _fp, tls_dir) = start_gated_server(true);
        let caps = header_value(&raw_request(addr, "OPTIONS", "/", &[("Authorization", "Bearer LANPASS")], b"").1, "X-NewExplorer-Capabilities").unwrap();
        assert!(caps.split(',').any(|c| c.trim() == "report-v1"), "{caps}");
        let body = br#"{"kind":"nx_report_summary","schema":80,"app_version":"2.0.80"}"#;
        let route = "/_nx/v1/diagnostics/report";
        assert_eq!(raw_request(addr, "POST", route, &[("Authorization", "Bearer LANPASS")], body).0, 403, "the shared password may not");
        switch.store(false, Ordering::SeqCst);
        assert_eq!(raw_request(addr, "POST", route, &[("Authorization", "Bearer LANPASS")], body).0, 403);
        assert_eq!(raw_request(addr, "POST", route, &[], body).0, 401);
        let grant = pair_and_approve(addr, &tunnels, "PHONE-R", &"r".repeat(43), "pair-r-000000000000000000000001");
        let trusted = format!("Bearer {grant}");
        let auth = ("Authorization", trusted.as_str());
        assert_eq!(raw_request(addr, "GET", route, &[auth], b"").0, 405);
        // A body that is too big is refused from its length, before it is read. Only the length is sent, because the
        // server may close the connection while a client is still writing the body (a broken pipe on macOS).
        let too_big = (crate::protocol::MAX_SMALL_BODY_BYTES + 1).to_string();
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        s.write_all(format!("POST {route} HTTP/1.1\r\nHost: {addr}\r\nAuthorization: {trusted}\r\nContent-Length: {too_big}\r\nConnection: close\r\n\r\n").as_bytes()).unwrap();
        let mut answer = Vec::new();
        let _ = s.read_to_end(&mut answer);
        assert!(String::from_utf8_lossy(&answer).starts_with("HTTP/1.1 413"), "{}", String::from_utf8_lossy(&answer));
        // No folder chosen in tests: 409 no_folder, and the answer has no path. Build 86: the same tap again needn't wait.
        assert!(caps.split(',').any(|c| c.trim() == "report-known-again"), "{caps}");
        for _ in 0..2 {
            let (code, _, answer) = raw_request(addr, "POST", route, &[auth, ("X-NX-Item", "0123456789abcdef0123456789abcdef")], body);
            assert_eq!(code, 409);
            assert_eq!(String::from_utf8_lossy(&answer), r#"{"error":"no_folder"}"#);
        }
        // At once again: too soon. The cable session gets as far.
        assert_eq!(raw_request(addr, "POST", route, &[auth], body).0, 429);
        tunnels.set_usb_unlocked(Some("PHONE-C".to_string()));
        let session = tunnels.sync_usb_session(Some("PHONE-C")).unwrap();
        let cable = format!("Bearer {session}");
        let line = shutdown.cable_line();
        assert_eq!(raw_request_over(Some(&line), addr, "POST", route, &[("Authorization", cable.as_str())], body).0, 429);
        assert_eq!(raw_request(addr, "POST", route, &[("Authorization", cable.as_str())], body).0, 401, "not the cable");
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    /// Build 76 review (B76-03): an iPhone that isn't paired reaches the share over the cable only while
    /// the Companion window is unlocked with its PIN, and only over the cable.
    #[test]
    fn b76_03_cable_session_needs_the_pin_and_the_cable() {
        let (dir, addr, shutdown, tunnels, _switch, fp, tls_dir) = start_gated_server(false);
        fs::write(dir.join("doc.txt"), b"hello").unwrap();
        // On the cable but the window isn't unlocked: no session.
        assert_eq!(tunnels.sync_usb_session(Some("PHONE-C")), None);
        tunnels.set_usb_unlocked(Some("PHONE-C".to_string()));
        // Unlocked for another phone than the one on the cable: none either.
        assert_eq!(tunnels.sync_usb_session(Some("PHONE-D")), None);
        let session = tunnels.sync_usb_session(Some("PHONE-C")).expect("session while unlocked");
        assert_eq!(tunnels.sync_usb_session(Some("PHONE-C")).as_deref(), Some(session.as_str()), "kept while true");
        let bearer = format!("Bearer {session}");
        let line = shutdown.cable_line();
        let cable = |bearer: &str| raw_request_over(Some(&line), addr, "GET", "/doc.txt", &[("Authorization", bearer)], b"").0;
        assert_eq!(cable(&bearer), 200);
        // Build 84: a connection that only starts on this PC isn't the cable.
        assert_eq!(raw_request(addr, "GET", "/doc.txt", &[("Authorization", bearer.as_str())], b"").0, 401);
        {
            let wifi = shutdown.wifi_peer();
            // The same cable grant works over TLS on the cable but not over Wi-Fi or from this PC.
            assert!(tls_status_over(Some(&line), addr, &fp, "GET", "/doc.txt", &session).contains(" 200 "));
            assert!(tls_status(addr, &fp, "GET", "/doc.txt", &session).contains(" 401 "));
            assert!(tls_status(wifi.addr, &fp, "GET", "/doc.txt", &session).contains(" 401 "));
        }
        // Unplugged: it ends, and plugging in again makes a new one.
        assert_eq!(tunnels.sync_usb_session(None), None);
        assert_eq!(cable(&bearer), 401);
        let again = tunnels.sync_usb_session(Some("PHONE-C")).unwrap();
        assert_ne!(again, session);
        // PIN cleared: it ends at once.
        tunnels.set_usb_unlocked(None);
        let bearer = format!("Bearer {again}");
        assert_eq!(cable(&bearer), 401);
        // A paired iPhone uses its own grant, never a cable session.
        let grant = pair_and_approve(addr, &tunnels, "PHONE-C", &"c".repeat(43), "pair-c-000000000000000000000001");
        tunnels.set_usb_unlocked(Some("PHONE-C".to_string()));
        assert_eq!(tunnels.sync_usb_session(Some("PHONE-C")), None);
        let bearer = format!("Bearer {grant}");
        assert_eq!(cable(&bearer), 200);
        assert_eq!(raw_request(addr, "GET", "/doc.txt", &[("Authorization", bearer.as_str())], b"").0, 200);
        // Revoked here: no cable session for it either.
        tunnels.change_trust("revoke", "pair-c-000000000000000000000001").unwrap();
        assert_eq!(tunnels.sync_usb_session(Some("PHONE-C")), None);
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    /// Build 84: only the Companion's own cable part is the cable. Its first line is taken once, with TLS or a plain
    /// request behind it; every other line that begins with its first byte closes the connection without an answer,
    /// and a line from the network is no line at all.
    #[test]
    fn b84_the_cables_line_decides_the_way() {
        fn answer(addr: SocketAddr, parts: &[&[u8]]) -> String {
            let mut s = TcpStream::connect(addr).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
            for part in parts {
                if s.write_all(part).is_err() { break; }
            }
            let mut text = Vec::new();
            let _ = s.read_to_end(&mut text);
            String::from_utf8_lossy(&text).to_string()
        }
        let (dir, addr, server, tunnels, _switch, fp, tls_dir) = start_gated_server(false);
        fs::write(dir.join("doc.txt"), b"hello").unwrap();
        tunnels.set_usb_unlocked(Some("PHONE-C".to_string()));
        let session = tunnels.sync_usb_session(Some("PHONE-C")).unwrap();
        let line = server.cable_line();
        let request = format!("GET /doc.txt HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {session}\r\nConnection: close\r\n\r\n");
        let request = request.as_bytes();
        let open = |reply: &str| reply.starts_with("HTTP/1.1 200") && reply.ends_with("hello");

        // Right: in one piece with the request, and in two.
        assert!(open(&answer(addr, &[&[&line[..], request].concat()])));
        assert!(open(&answer(addr, &[&line, request])));
        // With TLS behind it.
        assert!(tls_status_over(Some(&line), addr, &fp, "GET", "/doc.txt", &session).contains(" 200 "));
        // It counts for the whole connection.
        let keep = format!("OPTIONS / HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {session}\r\n\r\n");
        let both = answer(addr, &[&line, keep.as_bytes(), request]);
        assert_eq!(both.matches("HTTP/1.1 200").count(), 2, "{both}");
        // None: this PC, and no cable session.
        assert!(answer(addr, &[request]).starts_with("HTTP/1.1 401"));
        // Wrong, too long, of an earlier start: closed without a word.
        let other = CableSecret::new().unwrap().line();
        let long = [&line[..73], b"0\n"].concat();
        for wrong in [&other[..], &long[..], b"NX-CABLE \n", b"NOTIFY / HTTP/1.1\r\nHost: x\r\n\r\n"] {
            assert_eq!(answer(addr, &[wrong, request]), "");
        }
        // Twice: the second one is no request.
        assert!(!answer(addr, &[&line, &line, request]).contains("hello"));
        // Cut in the middle: it waits two seconds, not ninety.
        let begun = Instant::now();
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(10))).unwrap();
        s.write_all(&line[..40]).unwrap();
        let mut rest = Vec::new();
        let _ = s.read_to_end(&mut rest);
        assert!(rest.is_empty() && begun.elapsed() < Duration::from_secs(6), "{:?}", begun.elapsed());
        // The right line from the network changes nothing: no plain answer but "use https".
        {
            let wifi = server.wifi_peer();
            let reply = answer(wifi.addr, &[&line, request]);
            assert!(!reply.contains("hello") && !reply.starts_with("HTTP/1.1 200"), "{reply}");
        }
        drop(server);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    /// Build 84: the decision moved into one place, the answers stayed. Every refusal says what it said before.
    #[test]
    fn b84_refusals_keep_their_answers() {
        let (dir, addr, server, tunnels, switch, _fp, tls_dir) = start_gated_server(false);
        fs::write(dir.join("doc.txt"), b"hello").unwrap();
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), "pair-a-000000000000000000000001");
        let bearer = format!("Bearer {grant}");
        let paired = ("Authorization", bearer.as_str());
        let lan = ("Authorization", "Bearer LANPASS");
        let line = server.cable_line();
        let ask = |line: Option<&[u8]>, auth, method: &str, path: &str| {
            let (code, head, body) = raw_request_over(line, addr, method, path, &[auth], b"");
            (code, header_value(&head, "X-NX-Share"), String::from_utf8_lossy(&body).to_string())
        };
        let nothing_here = (404, None, "Unknown companion endpoint.".to_string());
        for line in [None, Some(&line[..])] {
            // "Pairing only": everything but the description and pairing itself, also what doesn't exist.
            for (method, path) in [("GET", "/doc.txt"), ("DELETE", "/doc.txt"), ("PATCH", "/doc.txt"), ("GET", "/_nx/v1/list"), ("GET", "/_nx/v1/unknown"),
                                   ("POST", "/_nx/v1/diagnostics/report"), ("POST", "/_nx/v1/companion/update"), ("PUT", "/_nx/v1/caps")] {
                let (code, share, _) = ask(line, lan, method, path);
                assert_eq!((code, share.as_deref()), (403, Some("pair")), "{method} {path}");
            }
            assert_eq!(ask(line, lan, "OPTIONS", "/_nx/v1/unknown"), nothing_here);
            assert_eq!(ask(line, lan, "GET", "/_nx/v1/pairing/revoke"), (400, None, r#"{"state":"invalid"}"#.to_string()));
            // A paired iPhone.
            for (method, path) in [("GET", "/_nx/v1/unknown"), ("GET", "/_nx/v1/clipboard"), ("POST", "/_nx/v1/caps"), ("PUT", "/_nx/v1/upload/1/2")] {
                assert_eq!(ask(line, paired, method, path), nothing_here, "{method} {path}");
            }
            for method in ["POST", "PATCH", "LOCK"] {
                assert_eq!(ask(line, paired, method, "/doc.txt"), (405, None, "Method not allowed.".to_string()));
            }
            assert_eq!(ask(line, paired, "GET", "/_nx/v1/copy"), (405, None, "Use POST to start a copy.".to_string()));
            assert_eq!(ask(line, paired, "POST", "/_nx/v1/copy/1"), (405, None, "Use GET or DELETE.".to_string()));
            assert_eq!(ask(line, paired, "GET", "/_nx/v1/copy/1/2"), (404, None, "No such copy here.".to_string()));
            assert_eq!(ask(line, paired, "GET", "/_nx/v1/diagnostics/report"), (405, None, r#"{"error":"post"}"#.to_string()));
            // This server can't be updated at all, and says that first.
            assert_eq!(ask(line, paired, "POST", "/_nx/v1/companion/update").0, 404);
            switch.store(true, Ordering::SeqCst);
            assert_eq!(ask(line, lan, "POST", "/_nx/v1/diagnostics/report"), (403, None, r#"{"error":"not_trusted"}"#.to_string()));
            switch.store(false, Ordering::SeqCst);
        }
        assert_eq!(fs::read(dir.join("doc.txt")).unwrap(), b"hello");
        drop(server);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    /// Build 84: `caps` says what this iPhone may do beside files and which way it came. A no counts at once, also for
    /// work that is under way.
    #[test]
    fn b84_caps_tell_the_words_and_the_way() {
        let (dir, addr, server, tunnels, _switch, fp, tls_dir) = start_gated_server(false);
        let pairing = "pair-a-000000000000000000000001";
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), pairing);
        let other = pair_and_approve(addr, &tunnels, "PHONE-B", &"b".repeat(43), "pair-b-000000000000000000000001");
        let line = server.cable_line();
        let caps = |line: Option<&[u8]>, secret: &str| {
            let auth = format!("Bearer {secret}");
            let (code, _, body) = raw_request_over(line, addr, "GET", "/_nx/v1/caps", &[("Authorization", auth.as_str())], b"");
            assert_eq!(code, 200);
            let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
            assert!(v["features"].as_array().unwrap().iter().any(|f| f == "permissions"));
            (v["allowed"].clone(), v["road"].as_str().unwrap().to_string())
        };
        use serde_json::json;
        assert_eq!(caps(None, &grant), (json!([]), "this_pc".into()));
        assert_eq!(caps(Some(&line), &grant), (json!([]), "cable".into()));
        tunnels.change_word("allow", pairing, "clipboard").unwrap();
        assert_eq!(caps(Some(&line), &grant), (json!(["clipboard"]), "cable".into()));
        // Nobody else has it: another iPhone, the shared password, a cable session.
        assert_eq!(caps(Some(&line), &other).0, json!([]));
        assert_eq!(caps(Some(&line), "LANPASS").0, json!([]));
        tunnels.set_usb_unlocked(Some("PHONE-C".to_string()));
        let session = tunnels.sync_usb_session(Some("PHONE-C")).unwrap();
        assert_eq!(caps(Some(&line), &session), (json!([]), "cable".into()));
        {
            let wifi = server.wifi_peer();
            let request = format!("GET /_nx/v1/caps HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer {grant}\r\nConnection: close\r\n\r\n");
            let answer = tls_request(wifi.addr, &fp, request.as_bytes()).unwrap();
            assert!(answer.contains(r#""allowed":["clipboard"],"road":"network""#), "{answer}");
        }
        // A long answer asks again while it runs. The no is there before the next piece.
        let mut sent = 0;
        for piece in 0..10 {
            if piece == 4 { tunnels.change_word("deny", pairing, "clipboard").unwrap(); }
            if !tunnels.word_live(pairing, &grant, Word::Clipboard) { break; }
            sent += 1;
        }
        assert_eq!(sent, 4);
        assert!(tunnels.grant_live(pairing, &grant), "files still go");
        assert_eq!(caps(None, &grant).0, json!([]));
        drop(server);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    /// Build 85: the details of this PC are for a paired iPhone, the clipboard for one with the word. The text waits in
    /// memory and is nowhere else.
    /// Build 86: what an iPhone hears about Away: nothing from a version that can't open it, "not allowed" without the word, and
    /// open or closed, how long, port and address with it. It can't change any of that.
    #[test]
    fn b86_the_iphone_hears_how_away_stands() {
        use crate::away::{Away, NoWay, WayIn};
        struct Way;
        impl WayIn for Way {
            fn open(&self, _port: u16, _: &crate::away::keys::Own) -> Result<(), NoWay> { Ok(()) }
            fn close(&self) {}
        }
        let away = Arc::new(Away::default());
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server_with(true, away.clone());
        let pairing = "pair-a-000000000000000000000001";
        let own = format!("Bearer {}", pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), pairing));
        let hears = || {
            let (code, _, body) = raw_request(addr, "GET", "/_nx/v1/device", &[("Authorization", &own)], b"");
            assert_eq!(code, 200);
            serde_json::from_slice::<serde_json::Value>(&body).unwrap().get("away").cloned()
        };
        tunnels.change_word("allow", pairing, "away").unwrap();
        assert_eq!(hears(), None, "this version has no Away");
        away.use_way(Arc::new(Way));
        away.set_port(23_456).unwrap();
        away.set_address("203.0.113.7").unwrap();
        tunnels.change_word("deny", pairing, "away").unwrap();
        assert_eq!(hears(), Some(serde_json::json!({ "allowed": false })));
        tunnels.change_word("allow", pairing, "away").unwrap();
        assert_eq!(hears(), Some(serde_json::json!({ "allowed": true, "key": false, "open": false, "left": 0, "port": 23456, "address": "203.0.113.7", "door": away.own().unwrap().pin() })));
        away.open(12).unwrap();
        let open = hears().unwrap();
        assert!(open["open"] == true && (43_190..=43_200).contains(&open["left"].as_u64().unwrap()), "{open}");
        for (method, path) in [("POST", "/_nx/v1/away"), ("GET", "/_nx/v1/away"), ("POST", "/_nx_ui/away"), ("POST", "/_nx/v1/away-key")] {
            let (code, _, _) = raw_request(addr, method, path, &[("Authorization", &own)], b"{\"action\":\"close\"}");
            assert!((400..500).contains(&code), "{method} {path}: {code}");
        }
        assert!(away.left() > 0);
        tunnels.change_trust("revoke", pairing).unwrap();
        assert_ne!(raw_request(addr, "GET", "/_nx/v1/device", &[("Authorization", &own)], b"").0, 200);
        away.close().unwrap();
        drop(shutdown);
        let _ = (fs::remove_dir_all(dir), fs::remove_dir_all(tls_dir));
    }

    #[test]
    fn b85_device_and_clipboard_over_http() {
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server(true);
        let pairing = "pair-a-000000000000000000000001";
        let grant = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), pairing);
        let own = format!("Bearer {grant}");
        let ask = |method: &str, path: &str, headers: &[(&str, &str)], body: &[u8]| {
            let (code, _, body) = raw_request(addr, method, path, headers, body);
            (code, serde_json::from_slice::<serde_json::Value>(&body).unwrap_or_default())
        };
        let (code, pc) = ask("GET", "/_nx/v1/device", &[("Authorization", &own)], b"");
        assert_eq!((code, pc["system"].as_str(), pc["companion"].as_str()), (200, Some("windows"), Some(crate::self_update::build_name())));
        assert!(!pc.to_string().contains(&dir.file_name().unwrap().to_string_lossy().to_string()), "the shared folder's name isn't in it");
        // The shared password opens files, not this.
        let shared = ("Authorization", "Bearer LANPASS");
        assert_eq!(ask("GET", "/_nx/v1/caps", &[shared], b"").0, 200);
        assert_eq!(ask("GET", "/_nx/v1/device", &[shared], b"").0, 403);

        let (item, again) = (("X-NX-Item", "0123456789abcdef"), ("X-NX-Item", "0123456789abcdee"));
        let send = |headers: &[(&str, &str)], body: &[u8]| ask("POST", "/_nx/v1/clipboard", headers, body);
        let text = "Straße, 100 €\nhttps://example.com";
        assert_eq!(send(&[("Authorization", &own), item], text.as_bytes()), (403, serde_json::json!({ "error": "not_allowed" })));
        assert!(tunnels.text_waiting("PHONE-A").is_none());
        tunnels.change_word("allow", pairing, "clipboard").unwrap();
        assert_eq!(send(&[shared, item], text.as_bytes()).0, 403);
        assert_eq!(send(&[("Authorization", &own), item], text.as_bytes()).0, 200);
        assert_eq!(tunnels.text_to_copy("PHONE-A", "0123456789abcdef").as_deref(), Some(text));
        assert_eq!(send(&[("Authorization", &own)], text.as_bytes()), (400, serde_json::json!({ "error": "no_number" })));
        assert_eq!(send(&[("Authorization", &own), again], b"\xff\xfe"), (400, serde_json::json!({ "error": "empty" })));
        assert_eq!(send(&[("Authorization", &own), again], &vec![b'x'; crate::clipboard::MAX_CHARS + 1]), (413, serde_json::json!({ "error": "too_long" })));
        assert_eq!(tunnels.text_to_copy("PHONE-A", "0123456789abcdef").as_deref(), Some(text), "a refused one takes no place");
        // A text that comes slowly: the word goes before it is whole, or the iPhone is disconnected or revoked. Then nothing of it stays.
        use std::io::{Read, Write};
        for (round, action) in ["", "deny", "disconnect", "revoke"].into_iter().enumerate() {
            let mut slow = std::net::TcpStream::connect(addr).unwrap();
            slow.set_read_timeout(Some(std::time::Duration::from_secs(10))).unwrap();
            write!(slow, "POST /_nx/v1/clipboard HTTP/1.1\r\nHost: x\r\nAuthorization: {own}\r\nX-NX-Item: 000000000000000{round}\r\nContent-Length: 10\r\nConnection: close\r\n\r\nfirst").unwrap();
            thread::sleep(std::time::Duration::from_millis(200));
            match action {
                "" => {}
                "deny" => { tunnels.change_word("deny", pairing, "clipboard").unwrap(); }
                _ => tunnels.change_trust(action, pairing).unwrap(),
            }
            slow.write_all(b" half").unwrap();
            let mut answer = String::new();
            let _ = slow.read_to_string(&mut answer);
            assert!(answer.starts_with(if action.is_empty() { "HTTP/1.1 200" } else { "HTTP/1.1 403" }), "{action}: {answer}");
            assert_eq!(tunnels.text_waiting("PHONE-A").map(|t| t.begins), action.is_empty().then(|| "first half".to_string()), "{action}");
            match action {
                "deny" => tunnels.change_word("allow", pairing, "clipboard").unwrap(),
                "disconnect" => tunnels.change_trust("connect", pairing).unwrap(),
                _ => {}
            }
        }
        // Not in the shared folder, not beside the settings, not in the log.
        for folder in [&dir, &tls_dir] {
            for file in fs::read_dir(folder).unwrap().flatten().filter(|f| f.path().is_file()) {
                assert!(!String::from_utf8_lossy(&fs::read(file.path()).unwrap()).contains("Straße"), "{:?}", file.path());
            }
        }
        assert!(!crate::nxlog::rows().unwrap_or_default().join("\n").contains("Straße"));
        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    /// Build 84: a Companion that runs without the cable part has no secret, so no line opens anything.
    #[test]
    fn b84_without_the_cable_part_no_line_counts() {
        let root = std::env::temp_dir().join(format!("nx-b84-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&root).unwrap();
        let (addr, stop, _) = b75_serve(&root, "");
        assert!(b75_ask(addr, "OPTIONS / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n").starts_with("HTTP/1.1 200"));
        let line = String::from_utf8(CableSecret::new().unwrap().line().to_vec()).unwrap();
        assert_eq!(b75_ask(addr, &format!("{line}OPTIONS / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")), "");
        stop.store(true, Ordering::SeqCst);
        let _ = TcpStream::connect(addr);
        let _ = fs::remove_dir_all(&root);
    }

    /// Build 83 (section 2): end-to-end HTTP test for PC-side copy: advertised feature word, accents,
    /// idempotent replay, per-iPhone owner isolation, honest cancel after done, revision replace and clash refusal.
    #[test]
    fn b83_http_server_copy_advertises_feature_copies_idempotently_and_isolates_owners() {
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server(false);
        let grant_a = pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), "pair-a-000000000000000000000001");
        let grant_b = pair_and_approve(addr, &tunnels, "PHONE-B", &"b".repeat(43), "pair-b-000000000000000000000002");
        let auth_a = format!("Bearer {grant_a}");
        let auth_b = format!("Bearer {grant_b}");

        // 1. Advertised in OPTIONS and /_nx/v1/caps.
        let (opt_code, opt_hdrs, _) = raw_request(addr, "OPTIONS", "/", &[("Authorization", auth_a.as_str())], b"");
        assert_eq!(opt_code, 200);
        let caps_hdr = header_value(&opt_hdrs, "X-NewExplorer-Capabilities").unwrap();
        assert!(caps_hdr.split(',').any(|c| c.trim() == "copy-v1"), "{caps_hdr}");
        let (caps_code, _, caps_body) = raw_request(addr, "GET", "/_nx/v1/caps", &[("Authorization", auth_a.as_str())], b"");
        assert_eq!(caps_code, 200);
        assert!(String::from_utf8_lossy(&caps_body).contains("\"copy-v1\""));

        // 2. Copy accented file in one POST, verify idempotent replay and other-iPhone isolation.
        let src_dir = dir.join("Dossier été");
        let dst_dir = dir.join("Cible été");
        fs::create_dir_all(&src_dir).unwrap();
        fs::create_dir_all(&dst_dir).unwrap();
        fs::write(src_dir.join("café.txt"), b"hello-accented-copy").unwrap();

        let job_id = "0123456789abcdef0123456789abcdef";
        let payload = serde_json::json!({
            "id": job_id,
            "from": "/Dossier été/café.txt",
            "to": "/Cible été/café.txt",
            "overwrite": false
        }).to_string();

        let (c1, _, b1) = raw_request(addr, "POST", "/_nx/v1/copy", &[("Authorization", auth_a.as_str()), ("Content-Type", "application/json")], payload.as_bytes());
        assert_eq!(c1, 200, "{}", String::from_utf8_lossy(&b1));
        assert!(String::from_utf8_lossy(&b1).contains("\"state\":\"done\""));
        assert_eq!(fs::read(dst_dir.join("café.txt")).unwrap(), b"hello-accented-copy");

        // Same start sent twice -> 200 done, never 409.
        let (c2, _, b2) = raw_request(addr, "POST", "/_nx/v1/copy", &[("Authorization", auth_a.as_str()), ("Content-Type", "application/json")], payload.as_bytes());
        assert_eq!(c2, 200, "{}", String::from_utf8_lossy(&b2));
        assert!(String::from_utf8_lossy(&b2).contains("\"state\":\"done\""));

        // Another iPhone cannot see or cancel the job.
        let (cb_get, _, _) = raw_request(addr, "GET", &format!("/_nx/v1/copy/{job_id}"), &[("Authorization", auth_b.as_str())], b"");
        assert_eq!(cb_get, 404);
        let (cb_del, _, _) = raw_request(addr, "DELETE", &format!("/_nx/v1/copy/{job_id}"), &[("Authorization", auth_b.as_str())], b"");
        assert_eq!(cb_del, 404);

        // Owner DELETE on already-done job truthfully returns done.
        let (cd_del, _, bd_del) = raw_request(addr, "DELETE", &format!("/_nx/v1/copy/{job_id}"), &[("Authorization", auth_a.as_str())], b"");
        assert_eq!(cd_del, 200);
        assert!(String::from_utf8_lossy(&bd_del).contains("\"state\":\"done\""));

        // Build 83 (second review): a copy the PC doesn't remember. The iPhone that knew it gets no answer, a Cancel
        // that overtook its own start still ends it.
        for (query, code) in [("?known=1", 404), ("", 200)] {
            let path = format!("/_nx/v1/copy/{}{query}", "00000000000000000000000000000abc");
            assert_eq!(raw_request(addr, "DELETE", &path, &[("Authorization", auth_a.as_str())], b"").0, code, "{query}");
        }

        // New job id without overwrite when destination exists -> 409 + X-NX-Refusal: name-taken.
        let clash = serde_json::json!({
            "id": "fedcba9876543210fedcba9876543210",
            "from": "/Dossier été/café.txt",
            "to": "/Cible été/café.txt",
            "overwrite": false
        }).to_string();
        let (cc, ch, _) = raw_request(addr, "POST", "/_nx/v1/copy", &[("Authorization", auth_a.as_str()), ("Content-Type", "application/json")], clash.as_bytes());
        assert_eq!(cc, 409);
        assert_eq!(header_value(&ch, REFUSAL_HEADER).as_deref(), Some("name-taken"));

        // Replace with matching revision succeeds; stale revision returns 412 destination-changed.
        let (head_code, head_hdrs, _) = raw_request(addr, "HEAD", "/Cible%20%C3%A9t%C3%A9/caf%C3%A9.txt", &[("Authorization", auth_a.as_str())], b"");
        assert_eq!(head_code, 200);
        let rev = header_value(&head_hdrs, "X-NX-Revision").expect("HEAD must return X-NX-Revision");
        fs::write(src_dir.join("café.txt"), b"updated-accented-copy").unwrap();
        let rep = serde_json::json!({
            "id": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
            "from": "/Dossier été/café.txt",
            "to": "/Cible été/café.txt",
            "overwrite": true,
            "revision": rev
        }).to_string();
        let (cr, _, br) = raw_request(addr, "POST", "/_nx/v1/copy", &[("Authorization", auth_a.as_str()), ("Content-Type", "application/json")], rep.as_bytes());
        assert_eq!(cr, 200, "{}", String::from_utf8_lossy(&br));
        assert_eq!(fs::read(dst_dir.join("café.txt")).unwrap(), b"updated-accented-copy");

        let stale = serde_json::json!({
            "id": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
            "from": "/Dossier été/café.txt",
            "to": "/Cible été/café.txt",
            "overwrite": true,
            "revision": rev
        }).to_string();
        let (cs, sh, _) = raw_request(addr, "POST", "/_nx/v1/copy", &[("Authorization", auth_a.as_str()), ("Content-Type", "application/json")], stale.as_bytes());
        assert_eq!(cs, 412);
        assert_eq!(header_value(&sh, REFUSAL_HEADER).as_deref(), Some("destination-changed"));

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    /// Build 84: Windows refuses to put a file in the place of an old one that is open or write-protected. Every way says why, the old
    /// file stays as it was, and the log has one fixed word. The deletion of a single open file is a clear no too.
    #[cfg(windows)]
    #[test]
    fn b84_what_keeps_an_old_file_in_its_place_is_said() {
        use crate::fs_ops::{OLD_OPEN, OLD_WRITE_PROTECTED};
        use std::os::windows::fs::OpenOptionsExt;
        let (dir, addr, shutdown, tunnels, _switch, _fp, tls_dir) = start_gated_server(false);
        let bearer = format!("Bearer {}", pair_and_approve(addr, &tunnels, "PHONE-A", &"a".repeat(43), "pair-a-000000000000000000000001"));
        let auth = ("Authorization", bearer.as_str());
        let old = dir.join("old.txt");
        let hold = |share: u32| fs::OpenOptions::new().read(true).share_mode(share).open(&old).unwrap();
        let write_protect = |on: bool| {
            let mut p = fs::metadata(&old).unwrap().permissions();
            p.set_readonly(on);
            fs::set_permissions(&old, p).unwrap();
        };
        let names = || {
            let mut all: Vec<_> = fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
            all.sort();
            all
        };
        const WAYS: [&str; 6] = ["move", "move onto this version", "copy", "copy inside the PC", "upload", "big upload"];
        let replace = |way: &str, op: &str| -> (u16, String) {
            fs::write(dir.join("new.txt"), b"new").unwrap();
            let op = ("X-NX-Operation", op);
            let to = format!("http://{addr}/old.txt");
            let onto = [auth, op, ("Destination", to.as_str()), ("Overwrite", "T")];
            let (code, _, body) = match way {
                "move" => raw_request(addr, "MOVE", "/new.txt", &onto, b""),
                "move onto this version" => {
                    let seen = head_revision(addr, auth, "/old.txt");
                    raw_request(addr, "MOVE", "/new.txt", &[onto[0], onto[1], onto[2], onto[3], ("X-NX-Dest-Revision", &seen)], b"")
                }
                "copy" => raw_request(addr, "COPY", "/new.txt", &onto, b""),
                "copy inside the PC" => {
                    let ask = serde_json::json!({"id": generate_hex_id().unwrap(), "from": "/new.txt", "to": "/old.txt", "overwrite": true});
                    raw_request(addr, "POST", "/_nx/v1/copy", &[auth, op], ask.to_string().as_bytes())
                }
                "upload" => raw_request(addr, "PUT", "/old.txt", &[auth, op], b"new"),
                _ => {
                    let (code, _, id) = chunked_init(addr, auth, r#"{"path":"/old.txt","size":3,"overwrite":true}"#);
                    assert_eq!(code, 201);
                    assert_eq!(raw_request(addr, "PUT", &format!("/_nx/v1/upload/{id}?offset=0"), &[auth], b"new").0, 200);
                    raw_request(addr, "POST", &format!("/_nx/v1/upload/{id}/commit"), &[auth, op], b"{}")
                }
            };
            (code, String::from_utf8(body).unwrap())
        };

        // Others may only read it, or read and write it, but not take its place. Or nobody has it open and it is write-protected.
        fs::write(&old, b"old").unwrap();
        for (share, words, word) in [(Some(1), OLD_OPEN, "old_open"), (Some(3), OLD_OPEN, "old_open"),
                                     (None, OLD_WRITE_PROTECTED, "old_write_protected")] {
            let open = share.map(hold);
            if open.is_none() { write_protect(true); }
            for way in WAYS {
                let op = generate_hex_id().unwrap();
                assert_eq!(replace(way, &op), (403, words.to_string()), "{way}, {share:?}");
                assert_eq!(fs::read(&old).unwrap(), b"old", "{way}, {share:?}");
                assert_eq!(names(), ["new.txt", "old.txt"], "{way}, {share:?}");
                let rows: Vec<serde_json::Value> = crate::nxlog::rows().unwrap().iter().filter_map(|line| serde_json::from_str(line).ok())
                    .filter(|row: &serde_json::Value| row["operation"] == op.as_str()).collect();
                assert!(rows.iter().any(|row| row["data"]["reason"] == word), "{way}, {share:?}: {rows:?}");
            }
            if open.is_some() {
                let (code, hdrs, body) = raw_request(addr, "DELETE", "/old.txt", &[auth], b"");
                assert_eq!((code, body.as_slice()), (409, &b"A program on the PC has it open."[..]), "{share:?}");
                assert_eq!(header_value(&hdrs, REFUSAL_HEADER).as_deref(), Some("in-use"));
                assert_eq!(fs::read(&old).unwrap(), b"old");
            }
        }
        // What is write-protected can be renamed and deleted, as before.
        let to = format!("http://{addr}/other.txt");
        assert_eq!(raw_request(addr, "MOVE", "/old.txt", &[auth, ("Destination", &to), ("Overwrite", "F")], b"").0, 201);
        assert_eq!(raw_request(addr, "DELETE", "/other.txt", &[auth], b"").0, 204);
        assert_eq!(names(), ["new.txt"]);

        // A program that allows everything is in nobody's way.
        for way in WAYS {
            fs::write(&old, b"old").unwrap();
            let open = hold(7);
            assert!((200..300).contains(&replace(way, "").0), "{way}");
            drop(open);
            assert_eq!(fs::read(&old).unwrap(), b"new", "{way}");
        }
        // Of a folder a part may be gone already, so its answer is no clear no.
        fs::create_dir(dir.join("Photos")).unwrap();
        fs::write(dir.join("Photos/a.txt"), b"old").unwrap();
        let open = fs::OpenOptions::new().read(true).share_mode(3).open(dir.join("Photos/a.txt")).unwrap();
        assert_eq!(raw_request(addr, "DELETE", "/Photos", &[auth], b"").0, 500);
        drop(open);
        assert_eq!(fs::read(dir.join("Photos/a.txt")).unwrap(), b"old");

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
        let _ = fs::remove_dir_all(&tls_dir);
    }

    /// Build 83 (section 3): inline SHA-256 for small GETs, revision-checked stat?sha256=1, and 404 when vanished.
    #[test]
    fn b83_download_sha256_inline_header_and_stat_revision_and_404_on_vanish() {
        let (dir, addr, shutdown) = start_test_server(AuthMode::Anonymous, true);
        let (_, opt_hdrs, _) = raw_request(addr, "OPTIONS", "/", &[], b"");
        let caps = header_value(&opt_hdrs, "X-NewExplorer-Capabilities").unwrap();
        assert!(caps.split(',').any(|c| c.trim() == "download-sha256"), "OPTIONS must advertise download-sha256: {caps}");

        let payload = b"hello small verified download";
        fs::write(dir.join("small.txt"), payload).unwrap();
        let mut h = crate::crypto::Sha256::new();
        h.update(payload);
        let want_hex = h.finalize_hex();

        // Without X-NX-Want-SHA256: no X-NX-SHA256 header.
        let (c_plain, h_plain, b_plain) = raw_request(addr, "GET", "/small.txt", &[], b"");
        assert_eq!(c_plain, 200);
        assert_eq!(b_plain, payload);
        assert!(header_value(&h_plain, "X-NX-SHA256").is_none());

        // With X-NX-Want-SHA256: 1 on < 4 MiB: X-NX-SHA256 matches the exact bytes sent.
        let (c_inline, h_inline, b_inline) = raw_request(addr, "GET", "/small.txt", &[("X-NX-Want-SHA256", "1")], b"");
        assert_eq!(c_inline, 200);
        assert_eq!(b_inline, payload);
        assert_eq!(header_value(&h_inline, "X-NX-SHA256").as_deref(), Some(want_hex.as_str()));
        let rev = header_value(&h_inline, "X-NX-Revision").expect("X-NX-Revision on GET");

        // 0-byte file also gets inline X-NX-SHA256.
        fs::write(dir.join("empty.txt"), b"").unwrap();
        let (c_empty, h_empty, b_empty) = raw_request(addr, "GET", "/empty.txt", &[("X-NX-Want-SHA256", "1")], b"");
        assert_eq!(c_empty, 200);
        assert!(b_empty.is_empty());
        assert_eq!(header_value(&h_empty, "X-NX-SHA256").as_deref(), Some("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"));

        // stat?sha256=1 returns sha256 + revision matching GET, and rejects stale X-NX-Revision with 412.
        let (c_stat, h_stat, b_stat) = raw_request(addr, "GET", "/_nx/v1/stat?path=/small.txt&sha256=1", &[("X-NX-Revision", rev.as_str())], b"");
        assert_eq!(c_stat, 200);
        assert_eq!(header_value(&h_stat, "X-NX-Revision").as_deref(), Some(rev.as_str()));
        let v: serde_json::Value = serde_json::from_slice(&b_stat).unwrap();
        assert_eq!(v["sha256"].as_str(), Some(want_hex.as_str()));
        assert_eq!(v["revision"].as_str(), Some(rev.as_str()));

        let stale_rev = "0".repeat(64);
        let (c_stale, _, b_stale) = raw_request(addr, "GET", "/_nx/v1/stat?path=/small.txt&sha256=1", &[("X-NX-Revision", stale_rev.as_str())], b"");
        assert_eq!(c_stale, 412);
        assert_eq!(String::from_utf8_lossy(&b_stale), "The source changed during download.");

        // Missing file returns 404 without panicking.
        let (c_miss, _, _) = raw_request(addr, "GET", "/_nx/v1/stat?path=/gone.txt&sha256=1", &[], b"");
        assert_eq!(c_miss, 404);

        drop(shutdown);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn b83_peer_disconnected_detects_closed_client_socket() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let client = TcpStream::connect(addr).unwrap();
        let (server_sock, _) = listener.accept().unwrap();
        let conn = Conn::Plain(server_sock);
        assert!(!peer_disconnected(&conn), "open idle socket is still connected");
        drop(client);
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while !peer_disconnected(&conn) && std::time::Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
        assert!(peer_disconnected(&conn), "closed client socket must be detected promptly");
    }
}
