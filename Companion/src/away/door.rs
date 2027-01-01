//! Build 86: the door of its own, the way in from outside.
//!
//! It has its own port and listens on every network of this PC, only while Away is open. TLS 1.3 only, and the lock is in the
//! greeting itself: without the certificate and the key of an iPhone that is allowed in, nobody reaches a line that reads a request.
//! Behind the lock the same code serves as at home (`server.rs`), as `Road::Away`, so the one check decides what may be asked.
//!
//! The list of open connections and the word "closed" are under one lock. So nobody slips in while it closes.
use std::collections::HashMap;
use std::io::{self, Read};
use std::net::{IpAddr, Ipv4Addr, Shutdown, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering::SeqCst};
use std::sync::{Arc, Mutex, Weak};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use rustls::client::danger::HandshakeSignatureValid;
use rustls::crypto::CryptoProvider;
use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer, UnixTime};
use rustls::server::danger::{ClientCertVerified, ClientCertVerifier};
use rustls::server::NoServerSessionStorage;
use rustls::{CertificateError, DigitallySignedStruct, DistinguishedName, Error, ServerConfig, ServerConnection, SignatureScheme};

use super::{keys::Own, lock, Away, NoWay, WayIn};
use crate::server::Rooms;
use crate::trust::certificate_hash;

/// Before the lock. When the places are taken, one that waits goes (`who_goes`), never the new one, and without an answer.
/// The threads: one for each place before the lock and behind it, and 40 more for those who are just leaving.
const MOST_THREADS: usize = 320;
const MOST_WAITING: usize = 256;
const MOST_FROM_ONE_ADDRESS: usize = 16;
/// An iPhone opens up to eight connections at once. With no more than these an address isn't a crowd of its own.
const AT_ONCE: usize = 8;
/// An iPhone on mobile data needs a few tenths of a second for its greeting. Whoever still waits after this long can go first.
const WAITED_ENOUGH: Duration = Duration::from_secs(1);
/// Behind the lock, counted apart from the connections at home.
const MOST_INSIDE: usize = 24;
/// The whole greeting takes at most this long.
const GREETING: Duration = Duration::from_secs(10);
/// Behind the lock a connection may be quiet this long. One that a change of the network left behind goes away by itself.
const QUIET: Duration = Duration::from_secs(30);
/// This often it looks whether everybody inside is still allowed in.
const LOOK_EVERY: Duration = Duration::from_millis(250);
/// How long nobody calls before the next look at the port.
const LISTEN_EVERY: Duration = Duration::from_millis(20);
/// "Closed" waits at most this long until the last one has gone.
const LEAVES_WITHIN: Duration = Duration::from_secs(2);

/// Somebody behind the lock: whose certificate it was, and the opening of the door through which it came.
#[derive(Clone)]
pub struct Visit {
    pub pairing: String,
    open: Arc<AtomicBool>,
}

impl Visit {
    /// The door hasn't been closed since.
    pub fn door_is_open(&self) -> bool { self.open.load(SeqCst) }
}

struct Inside {
    id: usize,
    certificate: String,
    pairing: String,
    socket: TcpStream,
}

/// Somebody before the lock.
struct Waits {
    number: usize,
    from: IpAddr,
    socket: TcpStream,
    since: Instant,
}

/// Who goes when one more comes `from` there. `w`: the longest waiting first. An address with all its places gives its own oldest. When all
/// places are taken, the oldest goes if it has waited enough. Else a few strangers could push out an iPhone in the middle of its greeting
/// just by calling often, so then the address with the most places gives its oldest, if it has more than an iPhone needs. When many strangers
/// have a place or two each, nobody has that many, and the oldest goes: the iPhone with its eight would be the one with the most.
fn who_goes(w: &[Waits], from: IpAddr, now: Instant) -> Option<usize> {
    let mut places = HashMap::new();
    for x in w { *places.entry(x.from).or_insert(0) += 1; }
    if places.get(&from).is_some_and(|n| *n >= MOST_FROM_ONE_ADDRESS) { return w.iter().position(|x| x.from == from); }
    if w.len() < MOST_WAITING { return None; }
    if now.saturating_duration_since(w[0].since) >= WAITED_ENOUGH { return Some(0); }
    let most = places.values().copied().max().filter(|n| *n > AT_ONCE);
    Some(most.and_then(|most| w.iter().position(|x| places[&x.from] == most)).unwrap_or(0))
}

#[derive(Default)]
struct List {
    inside: Vec<Inside>,
    closed: bool,
}

/// One opening of the door.
struct Opening {
    away: Weak<Away>,
    rooms: Rooms,
    greeting: Duration,
    open: Arc<AtomicBool>,
    list: Mutex<List>,
    waiting: Mutex<Vec<Waits>>,
    threads: AtomicUsize,
}

impl std::fmt::Debug for Opening {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str("Opening") }
}

pub struct Door {
    away: Weak<Away>,
    rooms: Rooms,
    listen: Ipv4Addr,
    greeting: Duration,
    now: Mutex<Option<(Arc<Opening>, JoinHandle<()>)>>,
}

impl Door {
    pub fn new(away: &Arc<Away>, rooms: Rooms) -> Door {
        Door { away: Arc::downgrade(away), rooms, listen: Ipv4Addr::UNSPECIFIED, greeting: GREETING, now: Mutex::new(None) }
    }

    #[cfg(test)]
    pub(crate) fn for_tests(away: &Arc<Away>, rooms: Rooms, greeting: Duration) -> Door {
        Door { listen: Ipv4Addr::LOCALHOST, greeting, ..Door::new(away, rooms) }
    }
}

impl WayIn for Door {
    fn open(&self, port: u16, own: &Own) -> Result<(), NoWay> {
        let mut now = lock(&self.now);
        if now.is_some() { return Err(NoWay::Failed); }
        let listener = TcpListener::bind((self.listen, port)).map_err(|e| match e.kind() {
            // Windows also says "not allowed" for a port that it keeps for something else. Another port helps for both.
            io::ErrorKind::AddrInUse | io::ErrorKind::PermissionDenied => NoWay::PortTaken,
            _ => NoWay::Failed,
        })?;
        listener.set_nonblocking(true).map_err(|_| NoWay::Failed)?;
        let opening = Arc::new(Opening {
            away: self.away.clone(), rooms: self.rooms.clone(), greeting: self.greeting, open: Arc::new(AtomicBool::new(true)),
            list: Default::default(), waiting: Default::default(), threads: AtomicUsize::new(0),
        });
        let config = Arc::new(greeting(own, &opening).ok_or(NoWay::Failed)?);
        let (listens, looks) = (opening.clone(), opening.clone());
        let thread = thread::Builder::new().name("away-door".into()).spawn(move || listens.listen(listener, config)).map_err(|_| NoWay::Failed)?;
        if thread::Builder::new().name("away-look".into()).spawn(move || looks.look()).is_err() {
            opening.close();
            let _ = thread.join();
            return Err(NoWay::Failed);
        }
        *now = Some((opening, thread));
        Ok(())
    }

    fn close(&self) {
        let Some((opening, thread)) = lock(&self.now).take() else { return };
        opening.close();
        // From here on the port is given back.
        let _ = thread.join();
        let until = Instant::now() + LEAVES_WITHIN;
        while opening.threads.load(SeqCst) > 0 && Instant::now() < until { thread::sleep(Duration::from_millis(5)); }
    }
}

/// TLS 1.3 only, and nothing is remembered between two visits: no tickets, no sessions, no early data.
fn greeting(own: &Own, opening: &Arc<Opening>) -> Option<ServerConfig> {
    #[allow(deprecated)] // as in tls.rs
    let provider = Arc::new(rustls::crypto::ring::default_provider());
    let lock = Arc::new(Lock { opening: opening.clone(), provider: provider.clone() });
    let mut c = ServerConfig::builder_with_provider(provider)
        .with_protocol_versions(&[&rustls::version::TLS13]).ok()?
        .with_client_cert_verifier(lock)
        .with_single_cert(vec![CertificateDer::from(own.certificate.clone())], PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(own.key.clone()))).ok()?;
    c.send_tls13_tickets = 0;
    c.max_early_data_size = 0;
    c.session_storage = Arc::new(NoServerSessionStorage {});
    Some(c)
}

/// The lock. The certificate has to stand on this PC's list, whoever signed it and whatever it says about itself.
#[derive(Debug)]
struct Lock {
    opening: Arc<Opening>,
    provider: Arc<CryptoProvider>,
}

impl ClientCertVerifier for Lock {
    fn client_auth_mandatory(&self) -> bool { true }
    /// Nobody is told whose certificates count here.
    fn root_hint_subjects(&self) -> &[DistinguishedName] { &[] }

    fn verify_client_cert(&self, certificate: &CertificateDer<'_>, more: &[CertificateDer<'_>], _: UnixTime) -> Result<ClientCertVerified, Error> {
        if more.is_empty() && self.opening.owner(&certificate_hash(certificate)).is_some() { return Ok(ClientCertVerified::assertion()); }
        Err(Error::InvalidCertificate(CertificateError::ApplicationVerificationFailure))
    }

    fn verify_tls12_signature(&self, _: &[u8], _: &CertificateDer<'_>, _: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> {
        Err(Error::General("TLS 1.3 only".into()))
    }

    fn verify_tls13_signature(&self, message: &[u8], certificate: &CertificateDer<'_>, signed: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> {
        rustls::crypto::verify_tls13_signature(message, certificate, signed, &self.provider.signature_verification_algorithms)
    }

    /// Keys of the Secure Enclave are of this kind, and there are no others here.
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> { vec![SignatureScheme::ECDSA_NISTP256_SHA256] }
}

impl Opening {
    /// Whose certificate this is, if it opens the door now.
    fn owner(&self, certificate: &str) -> Option<String> {
        self.rooms.phones().away_owner(certificate, self.away.upgrade()?.date())
    }

    fn close(&self) {
        self.open.store(false, SeqCst);
        let mut l = lock(&self.list);
        l.closed = true;
        for one in &l.inside { cut(&one.socket); }
        for one in lock(&self.waiting).iter() { cut(&one.socket); }
    }

    /// Calls come in here. It ends within a moment after "closed", and with it the port is free.
    fn listen(self: Arc<Self>, listener: TcpListener, config: Arc<ServerConfig>) {
        let mut number = 0;
        while self.open.load(SeqCst) {
            if self.threads.load(SeqCst) >= MOST_THREADS { thread::sleep(Duration::from_millis(1)); continue; }
            let Ok((socket, from)) = listener.accept() else { thread::sleep(LISTEN_EVERY); continue };
            number += 1;
            // On Windows it would inherit "don't wait" from the listener.
            let _ = socket.set_nonblocking(false);
            let _ = socket.set_nodelay(true);
            let Ok(copy) = socket.try_clone() else { continue };
            self.takes_a_place(number, from.ip(), copy);
            self.threads.fetch_add(1, SeqCst);
            let (me, config) = (self.clone(), config.clone());
            let started = thread::Builder::new().name("away-visit".into()).spawn(move || {
                let _thread = Thread(&me);
                me.greet(number, socket, config);
            });
            if started.is_err() {
                self.threads.fetch_sub(1, SeqCst);
                self.leaves_the_place(number);
            }
        }
    }

    fn takes_a_place(&self, number: usize, from: IpAddr, socket: TcpStream) {
        let (mut w, now) = (lock(&self.waiting), Instant::now());
        if let Some(i) = who_goes(&w, from, now) { cut(&w.remove(i).socket); }
        w.push(Waits { number, from, socket, since: now });
    }

    fn leaves_the_place(&self, number: usize) { lock(&self.waiting).retain(|x| x.number != number); }

    fn greet(self: &Arc<Self>, number: usize, mut socket: TcpStream, config: Arc<ServerConfig>) {
        let greeted = ServerConnection::new(config).ok().filter(|_| self.open.load(SeqCst))
            .and_then(|mut c| greets(&mut c, &mut socket, self.greeting).then_some(c));
        self.leaves_the_place(number);
        let certificate = greeted.as_ref().and_then(|c| c.peer_certificates()).and_then(|c| c.first()).map(|c| certificate_hash(c));
        let (Some(connection), Some(certificate)) = (greeted, certificate) else {
            cut(&socket);
            if self.open.load(SeqCst) { if let Some(away) = self.away.upgrade() { away.turned_away(); } }
            return;
        };
        let Some(pairing) = self.comes_in(number, &certificate, &socket) else { return cut(&socket) };
        let _place = Place(self, number);
        if let Some(away) = self.away.upgrade() { away.used(&pairing); }
        self.rooms.phones().away_came(&pairing, &certificate);
        self.rooms.serve(connection, socket, Visit { pairing, open: self.open.clone() });
    }

    /// Asked again after the greeting, and noted as inside in the same step.
    fn comes_in(&self, id: usize, certificate: &str, socket: &TcpStream) -> Option<String> {
        let mut l = lock(&self.list);
        if l.closed || l.inside.len() >= MOST_INSIDE { return None; }
        let pairing = self.owner(certificate)?;
        l.inside.push(Inside { id, certificate: certificate.into(), pairing: pairing.clone(), socket: socket.try_clone().ok()? });
        Some(pairing)
    }

    /// Whoever isn't allowed in any more is cut: the word or the pairing was taken away, it was disconnected, or its key is an old one.
    fn look(&self) {
        let mut seen_open = false;
        while self.open.load(SeqCst) {
            let left = self.away.upgrade().map_or(0, |a| a.left());
            seen_open |= left > 0;
            // The PC slept over the end, or Away itself is gone. Away's own look closes it in order.
            if left == 0 && seen_open || self.away.strong_count() == 0 { return self.close(); }
            for one in &lock(&self.list).inside {
                if self.owner(&one.certificate).as_ref() != Some(&one.pairing) { cut(&one.socket); }
            }
            thread::sleep(LOOK_EVERY);
        }
    }
}

/// Ends a connection, also under a thread that waits on it now. On Windows `shutdown` alone tells only the other side: a read or a write
/// that has begun goes on waiting. So it is taken back too. Whatever begins after the `shutdown` ends by itself.
fn cut(socket: &TcpStream) {
    let _ = socket.shutdown(Shutdown::Both);
    #[cfg(windows)]
    {
        use std::os::windows::io::AsRawSocket;
        #[link(name = "kernel32")]
        extern "system" {
            fn CancelIoEx(file: *mut std::ffi::c_void, one: *const std::ffi::c_void) -> i32;
        }
        // SAFETY: the socket is open for as long as `socket` is borrowed. Without a second part it means everything that waits on it.
        unsafe { CancelIoEx(socket.as_raw_socket() as *mut std::ffi::c_void, std::ptr::null()) };
    }
}

/// One thread of a visitor. Counted down however it ends.
struct Thread<'a>(&'a Opening);
impl Drop for Thread<'_> {
    fn drop(&mut self) { self.0.threads.fetch_sub(1, SeqCst); }
}

/// One place behind the lock.
struct Place<'a>(&'a Opening, usize);
impl Drop for Place<'_> {
    fn drop(&mut self) {
        let mut l = lock(&self.0.list);
        if let Some(i) = l.inside.iter().position(|x| x.id == self.1) { cut(&l.inside.remove(i).socket); }
    }
}

/// The greeting, with one time limit for all of it.
fn greets(c: &mut ServerConnection, socket: &mut TcpStream, limit: Duration) -> bool {
    let until = Instant::now() + limit;
    while c.is_handshaking() {
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() || socket.set_read_timeout(Some(left)).is_err() || socket.set_write_timeout(Some(left)).is_err() { return false; }
        let done = if c.wants_write() { c.write_tls(socket).map(|_| ()) } else {
            match c.read_tls(socket) {
                Ok(0) => return false,
                Ok(_) => match c.process_new_packets() {
                    Ok(_) => Ok(()),
                    Err(e) => {
                        let _ = c.write_tls(socket);
                        if matches!(e, Error::InvalidCertificate(_)) { hears_the_no(socket, until.saturating_duration_since(Instant::now())); }
                        return false;
                    }
                },
                Err(e) => Err(e),
            }
        };
        if done.is_err() {
            let _ = c.write_tls(socket);
            return false;
        }
    }
    socket.set_read_timeout(Some(QUIET)).is_ok() && socket.set_write_timeout(Some(QUIET)).is_ok()
}

/// An iPhone whose key counts no more is told so by the lock, and its app says it in words. It sends its first request together with the
/// key, and a connection that is closed over bytes that nobody has read can lose what was said last. So they are taken and thrown away,
/// for one second at most. Its place at the door is still counted meanwhile.
fn hears_the_no(socket: &mut TcpStream, left: Duration) {
    let (until, mut junk) = (Instant::now() + left.min(Duration::from_secs(1)), [0u8; 4096]);
    let _ = socket.shutdown(Shutdown::Write);
    loop {
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() || socket.set_read_timeout(Some(left)).is_err() || !matches!(socket.read(&mut junk), Ok(n) if n > 0) { return; }
    }
}

#[cfg(test)]
mod tests;
