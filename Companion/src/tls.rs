//! HTTPS for "Share over Wi-Fi". The Companion makes its own certificate the first time it runs and keeps
//! it next to its settings, so its fingerprint stays the same. The iPhone app asks once to trust that
//! fingerprint and then accepts only this certificate. Loopback (the USB tunnel and this PC) stays plain HTTP.

use std::cell::RefCell;
use std::fs;
use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::Arc;

use rustls::pki_types::{CertificateDer, PrivateKeyDer, PrivatePkcs8KeyDer};
use rustls::{ServerConfig, ServerConnection, StreamOwned};

use crate::crypto::Sha256;

const CERT_FILE: &str = "companion-tls-cert.der";
const KEY_FILE: &str = "companion-tls-key.der";
const PEER_ID_FILE: &str = "peer-id.txt";

/// Build 75 review (FIX-02): the longest `Conn::finish` spends sending the closing alert.
const FINISH_LIMIT: std::time::Duration = std::time::Duration::from_secs(2);

/// The first byte of a TLS connection (a handshake record).
pub(crate) const TLS_HANDSHAKE: u8 = 0x16;

pub struct CompanionTls {
    config: Arc<ServerConfig>,
    fingerprint: String,
}

impl CompanionTls {
    /// Reads the certificate kept in `dir`, or makes one and keeps it there.
    pub fn load_or_create(dir: &Path) -> io::Result<Self> {
        let cert_path = dir.join(CERT_FILE);
        let key_path = dir.join(KEY_FILE);
        if let (Ok(cert), Ok(key)) = (fs::read(&cert_path), fs::read(&key_path)) {
            if let Ok(tls) = Self::from_der(cert, key) {
                return Ok(tls);
            }
        }
        let made = rcgen::generate_simple_self_signed(vec!["newexplorer-companion".to_string()])
            .map_err(|e| io::Error::new(io::ErrorKind::Other, format!("could not make a certificate: {e}")))?;
        let cert = made.cert.der().to_vec();
        let key = made.key_pair.serialize_der();
        fs::create_dir_all(dir)?;
        write_private(&key_path, &key)?;
        fs::write(&cert_path, &cert)?;
        Self::from_der(cert, key)
    }

    fn from_der(cert: Vec<u8>, key: Vec<u8>) -> io::Result<Self> {
        let fingerprint = fingerprint(&cert);
        // ring's provider has no post-quantum key exchange, which rustls now warns about; aws-lc-rs would add
        // CMake and NASM to the Windows build. X25519 is what the iPhone offers first anyway.
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let config = ServerConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions()
            .and_then(|b| {
                b.with_no_client_auth().with_single_cert(
                    vec![CertificateDer::from(cert)],
                    PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(key)),
                )
            })
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidData, format!("bad certificate: {e}")))?;
        Ok(Self { config: Arc::new(config), fingerprint })
    }

    /// SHA-256 of the certificate, as the iPhone app shows it: upper-case hex pairs joined by colons.
    pub fn fingerprint(&self) -> &str {
        &self.fingerprint
    }

    /// Build 75 (NX075-03): the certificate's SHA-256 as 64 upper-case hex digits, the iPhone's pin
    /// without its colons. The iPhone matches it to the PC it trusts, never the PC's name.
    pub fn peer_id(&self) -> String {
        self.fingerprint.replace(':', "")
    }

    pub(crate) fn accept(&self, stream: TcpStream) -> io::Result<Conn> {
        let conn = ServerConnection::new(self.config.clone())
            .map_err(|e| io::Error::new(io::ErrorKind::Other, e.to_string()))?;
        Ok(Conn::Tls(Rc::new(RefCell::new(StreamOwned::new(conn, stream)))))
    }
}

/// The folder the certificate is kept in: next to the settings file.
pub fn default_dir(config_path: &Path) -> PathBuf {
    config_path.parent().map(Path::to_path_buf).unwrap_or_else(|| PathBuf::from("."))
}

/// Build 75 (NX075-03): who this Companion is. With HTTPS it is the certificate's SHA-256. Without it
/// (Wi-Fi sharing is then off) a random id kept in `peer-id.txt` beside the settings, which can never
/// match a pin, so it is never taken for a PC trusted over Wi-Fi. Empty when neither can be had: the
/// iPhone then treats this Companion as an older one and never switches routes with it.
pub fn peer_id(tls: Option<&CompanionTls>, dir: &Path) -> String {
    if let Some(t) = tls {
        return t.peer_id();
    }
    let path = dir.join(PEER_ID_FILE);
    if let Ok(text) = fs::read_to_string(&path) {
        let id = text.trim().to_ascii_uppercase();
        if id.len() == 64 && id.bytes().all(|b| b.is_ascii_hexdigit()) {
            return id;
        }
    }
    let mut raw = [0u8; 32];
    if crate::crypto::fill_random(&mut raw).is_err() {
        return String::new();
    }
    let id = crate::crypto::to_hex(&raw).to_ascii_uppercase();
    if fs::create_dir_all(dir).and_then(|_| fs::write(&path, &id)).is_err() {
        return String::new();
    }
    id
}

pub(crate) fn fingerprint(der: &[u8]) -> String {
    let mut hash = Sha256::new();
    hash.update(der);
    hash.finalize().iter().map(|b| format!("{b:02X}")).collect::<Vec<_>>().join(":")
}

fn write_private(path: &Path, bytes: &[u8]) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        let mut f = fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(path)?;
        f.write_all(bytes)
    }
    #[cfg(not(unix))]
    {
        fs::write(path, bytes)
    }
}

/// One connection, plain or TLS. A request is read and its answer written on the same thread, so the
/// reading and writing halves of a TLS connection share it.
pub(crate) enum Conn {
    Plain(TcpStream),
    Tls(Rc<RefCell<StreamOwned<ServerConnection, TcpStream>>>),
}

impl Conn {
    /// Build 86: a connection whose greeting is over (`away/door.rs`).
    pub(crate) fn greeted(connection: ServerConnection, socket: TcpStream) -> Conn {
        Conn::Tls(Rc::new(RefCell::new(StreamOwned::new(connection, socket))))
    }

    pub(crate) fn try_clone(&self) -> io::Result<Conn> {
        match self {
            Conn::Plain(s) => Ok(Conn::Plain(s.try_clone()?)),
            Conn::Tls(s) => Ok(Conn::Tls(s.clone())),
        }
    }

    /// Runs `f` on the network socket under the connection itself (not a copy: on Windows a copied
    /// socket keeps its own blocking mode and timeouts).
    pub(crate) fn with_socket<R>(&self, f: impl FnOnce(&TcpStream) -> R) -> R {
        match self {
            Conn::Plain(s) => f(s),
            Conn::Tls(s) => f(&s.borrow().sock),
        }
    }

    /// Build 75 (NX075-02): closes only the writing half, so the other side still sends its answer.
    /// TLS sends close_notify; the connection can still be read after it.
    pub(crate) fn close_write(&self) {
        match self {
            Conn::Plain(s) => {
                let _ = s.shutdown(std::net::Shutdown::Write);
            }
            Conn::Tls(s) => {
                let mut s = s.borrow_mut();
                s.conn.send_close_notify();
                let _ = s.flush();
            }
        }
    }

    /// Ends a TLS connection properly; a plain one just closes.
    /// Build 75 review (FIX-02): only writes the closing alert, for 2 s at most. `complete_io` also waited to
    /// read from the iPhone with no time limit, so after `close_write` (when the alert had already gone) a
    /// silent iPhone kept the tunnel thread and its socket forever.
    pub(crate) fn finish(&self) {
        if let Conn::Tls(s) = self {
            let mut s = s.borrow_mut();
            let StreamOwned { conn, sock } = &mut *s;
            let _ = sock.set_write_timeout(Some(FINISH_LIMIT));
            conn.send_close_notify();
            let started = std::time::Instant::now();
            while conn.wants_write() && started.elapsed() < FINISH_LIMIT {
                if conn.write_tls(sock).is_err() {
                    break;
                }
            }
            let _ = sock.flush();
        }
    }
}

impl Read for Conn {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        match self {
            Conn::Plain(s) => s.read(buf),
            Conn::Tls(s) => s.borrow_mut().read(buf),
        }
    }
}

impl Write for Conn {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        match self {
            Conn::Plain(s) => s.write(buf),
            Conn::Tls(s) => s.borrow_mut().write(buf),
        }
    }

    fn flush(&mut self) -> io::Result<()> {
        match self {
            Conn::Plain(s) => s.flush(),
            Conn::Tls(s) => s.borrow_mut().flush(),
        }
    }
}

#[cfg(test)]
mod b75r_tests {
    use super::*;
    use std::net::TcpListener;
    use std::time::{Duration, Instant};

    #[derive(Debug)]
    struct AnyCert(Arc<rustls::crypto::CryptoProvider>);

    impl rustls::client::danger::ServerCertVerifier for AnyCert {
        fn verify_server_cert(
            &self,
            _: &CertificateDer<'_>,
            _: &[CertificateDer<'_>],
            _: &rustls::pki_types::ServerName<'_>,
            _: &[u8],
            _: rustls::pki_types::UnixTime,
        ) -> Result<rustls::client::danger::ServerCertVerified, rustls::Error> {
            Ok(rustls::client::danger::ServerCertVerified::assertion())
        }
        fn verify_tls12_signature(
            &self,
            m: &[u8],
            c: &CertificateDer<'_>,
            d: &rustls::DigitallySignedStruct,
        ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls12_signature(m, c, d, &self.0.signature_verification_algorithms)
        }
        fn verify_tls13_signature(
            &self,
            m: &[u8],
            c: &CertificateDer<'_>,
            d: &rustls::DigitallySignedStruct,
        ) -> Result<rustls::client::danger::HandshakeSignatureValid, rustls::Error> {
            rustls::crypto::verify_tls13_signature(m, c, d, &self.0.signature_verification_algorithms)
        }
        fn supported_verify_schemes(&self) -> Vec<rustls::SignatureScheme> {
            self.0.signature_verification_algorithms.supported_schemes()
        }
    }

    /// FIX-02: after `close_write`, `finish` returns quickly even when the iPhone never answers.
    #[test]
    fn b75r_finish_after_close_write_never_waits_for_a_silent_peer() {
        let dir = std::env::temp_dir().join(crate::crypto::generate_hex_id().unwrap());
        let tls = CompanionTls::load_or_create(&dir).unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = listener.local_addr().unwrap();
        let (release, hold) = std::sync::mpsc::channel::<()>();
        let client = std::thread::spawn(move || {
            #[allow(deprecated)]
            let provider = Arc::new(rustls::crypto::ring::default_provider());
            let config = rustls::ClientConfig::builder_with_provider(provider.clone())
                .with_safe_default_protocol_versions()
                .unwrap()
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(AnyCert(provider)))
                .with_no_client_auth();
            let name = rustls::pki_types::ServerName::try_from("newexplorer-companion").unwrap();
            let conn = rustls::ClientConnection::new(Arc::new(config), name).unwrap();
            let sock = TcpStream::connect(addr).unwrap();
            let mut stream = rustls::StreamOwned::new(conn, sock);
            stream.write_all(b"x").unwrap();
            stream.flush().unwrap();
            // Silent from here: no reply and no closing alert, the socket stays open.
            let _ = hold.recv_timeout(Duration::from_secs(10));
        });
        let (done, finished) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            let (sock, _) = listener.accept().unwrap();
            let mut conn = tls.accept(sock).unwrap();
            let mut one = [0u8; 1];
            conn.read_exact(&mut one).unwrap();
            conn.with_socket(|s| s.set_read_timeout(None)).unwrap();
            conn.close_write();
            let started = Instant::now();
            conn.finish();
            let _ = done.send(started.elapsed());
        });
        let took = finished.recv_timeout(Duration::from_secs(8));
        let _ = release.send(());
        client.join().unwrap();
        let _ = fs::remove_dir_all(dir);
        let took = took.expect("finish() still waiting for the silent peer");
        assert!(took < Duration::from_millis(2500), "{took:?}");
    }
}
