//! The attacks of the plan (6.4), against the real door on 127.0.0.1, with made-up iPhones. Nothing here needs a network.
use super::super::tests::{folder, Pc};
use super::*;
use crate::AuthMode;
use crate::phone_tunnel::{PhoneInfo, SharedPhoneTunnels};
use crate::server::{CompanionServer, ServerConfig as House};
use ring::signature::KeyPair as _;
use rustls::client::danger::{ServerCertVerified, ServerCertVerifier};
use rustls::pki_types::ServerName;
use rustls::{ClientConfig, ClientConnection, StreamOwned, SupportedProtocolVersion};
use serde_json::{json, Value};
use std::fs;
use std::io::{Read, Write};
use std::path::PathBuf;
use std::sync::RwLock;

const NEW: &[&SupportedProtocolVersion] = &[&rustls::version::TLS13];
const OLD: &[&SupportedProtocolVersion] = &[&rustls::version::TLS12];

/// The iPhone's side: it takes only the door whose certificate it knows.
#[derive(Debug)]
struct Pin(String, Arc<CryptoProvider>);
impl ServerCertVerifier for Pin {
    fn verify_server_cert(&self, c: &CertificateDer<'_>, _: &[CertificateDer<'_>], _: &ServerName<'_>, _: &[u8], _: UnixTime) -> Result<ServerCertVerified, Error> {
        if certificate_hash(c) == self.0 { Ok(ServerCertVerified::assertion()) } else { Err(Error::General("another door".into())) }
    }
    fn verify_tls12_signature(&self, m: &[u8], c: &CertificateDer<'_>, d: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> { rustls::crypto::verify_tls12_signature(m, c, d, &self.1.signature_verification_algorithms) }
    fn verify_tls13_signature(&self, m: &[u8], c: &CertificateDer<'_>, d: &DigitallySignedStruct) -> Result<HandshakeSignatureValid, Error> { rustls::crypto::verify_tls13_signature(m, c, d, &self.1.signature_verification_algorithms) }
    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> { self.1.signature_verification_algorithms.supported_schemes() }
}

#[allow(deprecated)]
fn provider() -> Arc<CryptoProvider> { Arc::new(rustls::crypto::ring::default_provider()) }

/// A certificate and the private key that is shown with it.
type Id = (Vec<u8>, Vec<u8>);

fn client(pin: &str, versions: &[&'static SupportedProtocolVersion], id: Option<&Id>) -> Arc<ClientConfig> {
    let b = ClientConfig::builder_with_provider(provider()).with_protocol_versions(versions).unwrap()
        .dangerous().with_custom_certificate_verifier(Arc::new(Pin(pin.into(), provider())));
    /// Shows what it was given, also a certificate that doesn't belong to its key.
    #[derive(Debug)]
    struct Shows(Arc<rustls::sign::CertifiedKey>);
    impl rustls::client::ResolvesClientCert for Shows {
        fn resolve(&self, _: &[&[u8]], _: &[SignatureScheme]) -> Option<Arc<rustls::sign::CertifiedKey>> { Some(self.0.clone()) }
        fn has_certs(&self) -> bool { true }
    }
    Arc::new(match id {
        Some((c, k)) => {
            let key = provider().key_provider.load_private_key(PrivateKeyDer::Pkcs8(PrivatePkcs8KeyDer::from(k.clone()))).unwrap();
            b.with_client_cert_resolver(Arc::new(Shows(Arc::new(rustls::sign::CertifiedKey::new(vec![CertificateDer::from(c.clone())], key)))))
        }
        None => b.with_no_client_auth(),
    })
}

type Line = StreamOwned<ClientConnection, TcpStream>;

/// One answer: its status, its head and its body.
fn answer(t: &mut impl Read) -> io::Result<(u16, String, Vec<u8>)> {
    let (mut head, mut one) = (Vec::new(), [0u8; 1]);
    while !head.ends_with(b"\r\n\r\n") { if t.read(&mut one)? == 0 { return Err(io::Error::other("closed")); } head.push(one[0]); }
    let head = String::from_utf8(head).unwrap();
    let length = head.lines().find_map(|l| l.strip_prefix("Content-Length: ")).map_or(0, |n| n.trim().parse().unwrap());
    let mut body = vec![0u8; length];
    t.read_exact(&mut body)?;
    Ok((head.split(' ').nth(1).unwrap().parse().unwrap(), head, body))
}

fn head(method: &str, path: &str, grant: &str, more: &[(&str, &str)], length: usize) -> String {
    let mut h = format!("{method} {path} HTTP/1.1\r\nHost: x\r\nContent-Length: {length}\r\n");
    if !grant.is_empty() { h += &format!("Authorization: Bearer {grant}\r\n"); }
    for (k, v) in more { h += &format!("{k}: {v}\r\n"); }
    h + "\r\n"
}

fn ask(t: &mut (impl Read + Write), method: &str, path: &str, grant: &str, more: &[(&str, &str)], body: &[u8]) -> io::Result<(u16, String, Vec<u8>)> {
    t.write_all(head(method, path, grant, more, body.len()).as_bytes())?;
    t.write_all(body)?;
    t.flush()?;
    answer(t)
}

fn new_key() -> (Vec<u8>, Vec<u8>) {
    let (kind, random) = (&ring::signature::ECDSA_P256_SHA256_ASN1_SIGNING, ring::rand::SystemRandom::new());
    let private = ring::signature::EcdsaKeyPair::generate_pkcs8(kind, &random).unwrap().as_ref().to_vec();
    let public = ring::signature::EcdsaKeyPair::from_pkcs8(kind, &private, &random).unwrap().public_key().as_ref().to_vec();
    (private, public)
}

/// A PC with a shared folder, two iPhones that are trusted at home, and a door.
struct Home {
    pc: Arc<Pc>,
    away: Arc<Away>,
    phones: SharedPhoneTunnels,
    dir: PathBuf,
    root: PathBuf,
    /// Where the same Companion serves at home.
    at_home: std::net::SocketAddr,
    stop: Arc<AtomicBool>,
    port: u16,
    rooms: Rooms,
}

const A: &str = "pair-a-000000000000000000000001";
const B: &str = "pair-b-000000000000000000000001";
const LANPASS: &str = "LANPASS";

fn free_port() -> u16 { TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port() }

impl Home {
    fn new(name: &str) -> Home { Home::with(name, GREETING) }

    fn with(name: &str, greeting: Duration) -> Home {
        let dir = folder(&format!("door-{name}"));
        fs::create_dir_all(dir.join("shared/folder")).unwrap();
        fs::write(dir.join("shared/a.txt"), b"hello").unwrap();
        fs::write(dir.join("secret.txt"), b"SECRET").unwrap();
        Home::start(dir, Pc::new(), greeting)
    }

    fn start(dir: PathBuf, pc: Arc<Pc>, greeting: Duration) -> Home {
        let root = fs::canonicalize(dir.join("shared")).unwrap();
        let away = Arc::new(Away::with(Box::new(pc.clone())));
        let phones = SharedPhoneTunnels::default();
        phones.use_trust_with(&dir.join("settings"), Box::new(super::super::tests::Hidden(false)));
        let house = House {
            phone_transfers: Default::default(), root: Arc::new(RwLock::new(root.clone())), hostname: "My PC".into(), auth: AuthMode::Token(LANPASS.into()),
            fast_extensions: true, max_streams: 4, lan_enabled: Arc::new(AtomicBool::new(true)), thumbnails: false, self_update: None, tls: None,
            phone_tunnels: phones.clone(), away: away.clone(), peer_id: "AB".repeat(32), previews: None,
            // The shared password opens everything at home, so a refusal from outside isn't because of this switch.
            shared_password: Arc::new(AtomicBool::new(true)), gate: Default::default(), cable: None, road: Default::default(), visit: None, reach: Default::default(), shared: None,
        };
        let server = CompanionServer::bind("127.0.0.1:0", house).unwrap();
        let rooms = server.rooms();
        away.use_way(Arc::new(Door::for_tests(&away, rooms.clone(), greeting)));
        away.use_dir(&dir.join("settings"));
        let (at_home, stop) = (server.local_addr(), server.shutdown_handle());
        thread::spawn(move || server.serve());
        let mut home = Home { pc, away, phones, dir, root, at_home, stop, port: 0, rooms };
        home.port = home.away.window()["port"].as_u64().unwrap() as u16;
        home
    }

    /// Another free port for each test, then open.
    fn open(&mut self) -> &mut Self {
        self.port = free_port();
        self.away.set_port(self.port as u64).unwrap();
        self.away.open(12).unwrap();
        self
    }

    /// Trusted at home. Its own grant.
    fn trust(&self, pairing: &str) -> String {
        let key = format!("{pairing:k<43}");
        self.phones.offer_pairing(pairing, &PhoneInfo { id: format!("PHONE-{pairing}"), name: "My phone".into(), key: Some(key.clone()), ..Default::default() }).unwrap();
        self.phones.change_trust("approve", pairing).unwrap();
        self.phones.share_grant(pairing, &key).unwrap()
    }

    fn home(&self, method: &str, path: &str, grant: &str, more: &[(&str, &str)], body: &[u8]) -> (u16, String, Vec<u8>) {
        let mut s = TcpStream::connect(self.at_home).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(20))).unwrap();
        ask(&mut s, method, path, grant, more, body).unwrap()
    }

    /// One of the three steps, at home, as the iPhone sends it.
    fn step(&self, method: &str, path: &str, grant: &str, number: &str, key: &[u8]) -> (u16, Value) {
        let hex = crate::crypto::to_hex(key);
        let mut more = vec![("X-NX-Item", number)];
        if !key.is_empty() { more.push(("X-NX-Away-Key", hex.as_str())); }
        let (code, _, body) = self.home(method, path, grant, &more, b"");
        (code, serde_json::from_slice(&body).unwrap())
    }

    /// The whole exchange: asked on the iPhone, allowed in the window, taken by the iPhone.
    fn let_in(&self, pairing: &str) -> (String, Id) {
        self.sets_up(pairing, self.trust(pairing))
    }

    /// The same for a device that is trusted already.
    fn sets_up(&self, pairing: &str, grant: String) -> (String, Id) {
        let ((private, public), number) = (new_key(), "1".repeat(32));
        assert_eq!(self.step("POST", "/_nx/v1/away-key", &grant, &number, &public).1["state"], "waiting");
        self.away.answer(&self.phones, pairing, &number, true).unwrap();
        let (_, v) = self.step("GET", "/_nx/v1/away-key", &grant, &number, b"");
        assert_eq!((&v["state"], &v["away"]["door"]), (&json!("yes"), &json!(self.pin())));
        assert_eq!(self.step("POST", "/_nx/v1/away-key/done", &grant, &number, b"").1["state"], "done");
        (grant, (crate::crypto::base64_decode(v["certificate"].as_str().unwrap()).unwrap(), private))
    }

    fn pin(&self) -> String { self.away.own().unwrap().pin() }

    fn dial(&self, c: Arc<ClientConfig>) -> io::Result<Line> {
        let s = TcpStream::connect((Ipv4Addr::LOCALHOST, self.port))?;
        s.set_read_timeout(Some(Duration::from_secs(20)))?;
        s.set_write_timeout(Some(Duration::from_secs(20)))?;
        Ok(StreamOwned::new(ClientConnection::new(c, ServerName::try_from("door.invalid").unwrap()).unwrap(), s))
    }

    fn visit(&self, id: &Id) -> io::Result<Line> { self.dial(client(&self.pin(), NEW, Some(id))) }

    fn outside(&self, id: &Id, method: &str, path: &str, grant: &str, more: &[(&str, &str)], body: &[u8]) -> io::Result<(u16, String, Vec<u8>)> {
        ask(&mut self.visit(id)?, method, path, grant, more, body)
    }

    fn gets_in(&self, id: &Id, grant: &str) -> bool { self.outside(id, "GET", "/a.txt", grant, &[], b"").is_ok_and(|a| a.0 == 200 && a.2 == b"hello") }

    fn kept_out(&self) -> u64 { self.away.window()["kept_out"].as_u64().unwrap() }

    /// Every name in the shared folder, sorted.
    fn names(&self) -> Vec<String> {
        let mut n: Vec<String> = fs::read_dir(&self.root).unwrap().map(|e| e.unwrap().file_name().into_string().unwrap()).collect();
        n.sort();
        n
    }
}

impl Drop for Home {
    fn drop(&mut self) {
        let _ = self.away.close();
        self.stop.store(true, SeqCst);
        let _ = TcpStream::connect(self.at_home);
        let _ = fs::remove_dir_all(&self.dir);
    }
}

fn until(what: &str, ok: impl Fn() -> bool) {
    let t = Instant::now();
    while !ok() { assert!(t.elapsed() < Duration::from_secs(20), "{what}"); thread::sleep(Duration::from_millis(5)); }
}

/// How long until this line is dead, whatever still lies in it.
fn dies(line: &mut impl Read) -> Duration {
    let (t, mut buf) = (Instant::now(), vec![0u8; 256 * 1024]);
    while matches!(line.read(&mut buf), Ok(n) if n > 0) {}
    t.elapsed()
}

const SOON: Duration = Duration::from_secs(2);

/// 6.4, number 1 and 3: nobody without the right key gets to a line that reads a request.
#[test]
fn b86_only_the_key_of_an_allowed_iphone_opens_the_door() {
    let mut h = Home::new("lock");
    let (grant, mine) = h.let_in(A);
    let (_, taken_away) = h.let_in(B);
    h.phones.change_word("deny", B, "away").unwrap();
    h.phones.change_word("allow", B, "away").unwrap();
    h.open();
    let pin = h.pin();
    let own = rcgen::generate_simple_self_signed(vec!["x".to_string()]).unwrap();
    let stranger: Id = (own.cert.der().to_vec(), own.key_pair.serialize_der());
    // Made by this very door, and never allowed.
    let (private, public) = new_key();
    let never: Id = (h.away.own().unwrap().for_phone(&public).unwrap(), private);
    let get = head("GET", "/a.txt", &grant, &[], 0);
    for (what, c) in [
        ("no certificate", client(&pin, NEW, None)),
        ("one of their own", client(&pin, NEW, Some(&stranger))),
        ("of this door, but not on its list", client(&pin, NEW, Some(&never))),
        ("the word was taken away, and given again without a new key", client(&pin, NEW, Some(&taken_away))),
        ("the right certificate without its key", client(&pin, NEW, Some(&(mine.0.clone(), new_key().0)))),
        ("TLS 1.2", client(&pin, OLD, Some(&mine))),
    ] {
        let mut line = h.dial(c).unwrap();
        let said = line.write_all(get.as_bytes()).and_then(|()| line.flush()).and_then(|()| answer(&mut line));
        assert!(said.is_err(), "{what}: {said:?}");
    }
    // No encryption at all: not even a refusal in words.
    let mut plain = TcpStream::connect((Ipv4Addr::LOCALHOST, h.port)).unwrap();
    plain.write_all(get.as_bytes()).unwrap();
    let mut said = Vec::new();
    let _ = plain.read_to_end(&mut said);
    assert!(!said.windows(4).any(|w| w == b"HTTP" || w == b"hell"), "{said:?}");
    until("all seven are counted", || h.kept_out() == 7);
    assert_eq!(h.away.window()["last_use"], Value::Null, "and none of them counts as a visit");
    // The iPhone gets in, and a door with another certificate is not its door.
    assert!(h.gets_in(&mine, &grant));
    assert_eq!(h.away.window()["last_use"]["pairing"], A);
    let mut other = h.dial(client(&"0".repeat(64), NEW, Some(&mine))).unwrap();
    assert!(ask(&mut other, "GET", "/a.txt", &grant, &[], b"").is_err());
}

/// The app has words for it: "This PC doesn't let this iPhone in any more". So the no has to arrive, also when a request came with the key.
#[test]
fn b86_an_iphone_whose_key_was_taken_away_hears_the_no() {
    let mut h = Home::new("no");
    let (grant, mine) = h.let_in(A);
    h.phones.change_word("deny", A, "away").unwrap();
    h.open();
    for n in 0..40 {
        let mut line = h.visit(&mine).unwrap();
        // The greeting first, then the request behind it at once, as iOS does.
        while line.conn.is_handshaking() { line.conn.complete_io(&mut line.sock).unwrap(); }
        for _ in 0..n % 4 { let _ = line.write_all(head("GET", "/a.txt", &grant, &[], 0).as_bytes()); }
        let t = Instant::now();
        let no = answer(&mut line).unwrap_err();
        assert!(no.to_string().contains("AccessDenied"), "{n}: {no:?}");
        assert!(t.elapsed() < Duration::from_millis(900), "{n}: it doesn't wait for anything: {:?}", t.elapsed());
    }
}

/// The door gives nothing that a second visit could use without the key, and says nothing about who it is.
#[test]
fn b86_the_door_remembers_no_visit_and_names_nobody() {
    let mut h = Home::new("silent");
    let (grant, mine) = h.let_in(A);
    h.open();
    // The same client config keeps tickets, if it gets one.
    let config = client(&h.pin(), NEW, Some(&mine));
    for _ in 0..3 {
        let mut line = h.dial(config.clone()).unwrap();
        assert_eq!(ask(&mut line, "GET", "/a.txt", &grant, &[], b"").unwrap().0, 200);
        assert_eq!(line.conn.handshake_kind(), Some(rustls::HandshakeKind::Full));
        assert_eq!(line.conn.protocol_version(), Some(rustls::ProtocolVersion::TLSv1_3));
        assert_eq!(line.conn.peer_certificates().unwrap().len(), 1);
    }
    let own = h.away.own().unwrap();
    for name in ["NewExplorer", "Companion", "My PC", "My phone"] {
        for der in [&own.certificate, &mine.0] { assert!(!der.windows(name.len()).any(|w| w.eq_ignore_ascii_case(name.as_bytes())), "{name}"); }
    }
}

/// 6.4, number 2 and 4: the key alone is not enough, and some requests are never served from outside.
#[test]
fn b86_the_key_needs_the_grant_of_the_same_iphone() {
    let mut h = Home::new("grant");
    let ((grant_a, a), (grant_b, b)) = (h.let_in(A), h.let_in(B));
    h.phones.change_word("allow", A, "clipboard").unwrap();
    h.open();
    assert!(h.gets_in(&a, &grant_a) && h.gets_in(&b, &grant_b));
    for (what, grant) in [("another iPhone's", grant_b.as_str()), ("none", ""), ("the shared password, though it is on at home", LANPASS), ("wrong", "x")] {
        for (method, path) in [("GET", "/a.txt"), ("GET", "/_nx/v1/caps"), ("OPTIONS", "/"), ("PUT", "/new.txt")] {
            assert_eq!(h.outside(&a, method, path, grant, &[], b"").unwrap().0, 401, "{what}: {method} {path}");
        }
    }
    assert_eq!(h.home("GET", "/a.txt", LANPASS, &[], b"").0, 200);
    let (key, number) = ("k".repeat(43), "2".repeat(32));
    let pairing = [("X-NX-Pairing-Id", "pair-c-000000000000000000000001"), ("X-NX-Phone-Id", "PHONE-C"), ("X-NX-Phone-Name", "Mine"), ("X-NX-Phone-Key", key.as_str()), ("X-NX-Item", number.as_str())];
    for (method, path) in [
        ("POST", "/_nx/v1/phone-key"), ("GET", "/_nx/v1/pairing"), ("POST", "/_nx/v1/pairing"), ("POST", "/_nx/v1/pairing/revoke"), ("POST", "/_nx/v1/phone-tunnel"),
        ("POST", "/_nx/v1/companion/update"), ("POST", "/_nx/v1/clipboard"), ("GET", "/_nx/v1/diagnostics"), ("POST", "/_nx/v1/diagnostics/report"),
        ("POST", "/_nx/v1/away-key"), ("GET", "/_nx/v1/away-key"), ("DELETE", "/_nx/v1/away-key"), ("POST", "/_nx/v1/away-key/done"),
        ("GET", "/_nx/v1/unknown"), ("COPY", "/a.txt"), ("PROPPATCH", "/a.txt"), ("POST", "/a.txt"),
        // The window's own requests are no part of this server.
        ("GET", "/_nx/v1/_nx_ui/status"), ("POST", "/_nx_ui/away"),
    ] {
        let (code, head, _) = h.outside(&a, method, path, &grant_a, &pairing, b"").unwrap();
        assert_eq!((code, head.contains("X-NX-Refusal: away")), (403, true), "{method} {path}");
    }
    let (code, _, _) = h.outside(&a, "GET", "/_nx_ui/status", &grant_a, &[], b"").unwrap();
    assert_eq!(code, 404, "only a file that isn't there");
    assert_eq!(h.phones.trusted_devices().0.len(), 2, "nobody was added");
    assert!(h.away.question(&h.phones).is_none() && h.gets_in(&a, &grant_a), "and nothing was asked or changed");
}

/// 6.4, number 5.
#[test]
fn b86_no_path_leads_out_of_the_shared_folder_from_outside() {
    let mut h = Home::new("paths");
    let (grant, mine) = h.let_in(A);
    #[cfg(unix)]
    std::os::unix::fs::symlink(h.dir.join("secret.txt"), h.root.join("link.txt")).unwrap();
    h.open();
    let mut line = h.visit(&mine).unwrap();
    for path in ["/../secret.txt", "/%2e%2e/secret.txt", "/folder/../../secret.txt", "/..%5csecret.txt", "/%2e%2e%2fsecret.txt", "/link.txt", "/C:/Windows/win.ini", "//secret.txt", "/a.txt%00"] {
        let (code, _, body) = ask(&mut line, "GET", path, &grant, &[], b"").unwrap_or_else(|_| { line = h.visit(&mine).unwrap(); (400, String::new(), Vec::new()) });
        assert!((400..500).contains(&code) && !body.windows(6).any(|w| w == b"SECRET"), "{path}: {code}");
    }
    for query in ["/_nx/v1/list?path=/..", "/_nx/v1/stat?path=/../secret.txt&sha256=1", "/_nx/v1/search?path=/..&q=secret", "/_nx/v1/measure?path=/.."] {
        assert_ne!(h.outside(&mine, "GET", query, &grant, &[], b"").unwrap().0, 200, "{query}");
    }
    let out = json!({ "id": "0123456789abcdef0123456789abcdef", "from": "/../secret.txt", "to": "/got.txt" }).to_string();
    assert_ne!(h.outside(&mine, "POST", "/_nx/v1/copy", &grant, &[], out.as_bytes()).unwrap().0, 202);
    assert_ne!(h.outside(&mine, "PUT", "/../new.txt", &grant, &[], b"x").unwrap().0, 201);
    assert_ne!(h.outside(&mine, "MOVE", "/.NX-put-1", &grant, &[("Destination", "/../new.txt"), ("Overwrite", "F")], b"").unwrap().0, 201);
    assert!(!h.dir.join("new.txt").exists() && !h.root.join("got.txt").exists());
}

/// Until it is decided otherwise, an iPhone outside looks and copies. The PC refuses the rest itself.
#[test]
fn b86_from_outside_nothing_that_is_there_is_replaced_moved_or_deleted() {
    let mut h = Home::new("rights");
    let (grant, mine) = h.let_in(A);
    fs::create_dir(h.root.join(".NX-put-folder")).unwrap();
    fs::write(h.root.join(".NX-put-folder/x"), b"x").unwrap();
    h.open();
    let go = |method: &str, path: &str, more: &[(&str, &str)], body: &[u8]| h.outside(&mine, method, path, &grant, more, body).unwrap();
    let id = |v: &[u8]| serde_json::from_slice::<Value>(v).unwrap()["id"].as_str().unwrap().to_string();
    let revision = go("GET", "/a.txt", &[], b"").1.lines().find_map(|l| l.strip_prefix("X-NX-Revision: ").map(str::to_string)).unwrap();

    // What works: look, a new folder, a new file on each of the ways that the app uses, and a copy inside the PC.
    assert_eq!(go("PROPFIND", "/", &[("Depth", "1")], b"").0, 207);
    assert_eq!(go("GET", "/_nx/v1/list?path=/", &[], b"").0, 200);
    assert_eq!(go("GET", "/_nx/v1/stat?path=/a.txt&sha256=1", &[], b"").0, 200);
    let caps: Value = serde_json::from_slice(&go("GET", "/_nx/v1/caps", &[], b"").2).unwrap();
    assert_eq!((&caps["road"], &caps["allowed"], &caps["peer_id"]), (&json!("away"), &json!(["away"]), &json!("AB".repeat(32))));
    let device: Value = serde_json::from_slice(&go("GET", "/_nx/v1/device", &[], b"").2).unwrap();
    assert_eq!((&device["away"]["open"], &device["away"]["key"]), (&json!(true), &json!(true)));
    assert_eq!(go("MKCOL", "/new", &[], b"").0, 201);
    assert_eq!(go("PUT", "/.NX-put-1", &[], b"small").0, 201);
    assert_eq!(go("MOVE", "/.NX-put-1", &[("Destination", "/small.txt"), ("Overwrite", "F")], b"").0, 201);
    let (code, _, body) = go("POST", "/_nx/v1/upload/init", &[], br#"{"path":"/new/big.bin","size":6}"#);
    assert_eq!(code, 201);
    let up = id(&body);
    assert_eq!(go("PUT", &format!("/_nx/v1/upload/{up}?offset=0"), &[], b"pieces").0, 200);
    assert_eq!(go("POST", &format!("/_nx/v1/upload/{up}/commit"), &[], b"{}").0, 200);
    let copy = json!({ "id": "0123456789abcdef0123456789abcdef", "from": "/a.txt", "to": "/new/a.txt" }).to_string();
    assert!(matches!(go("POST", "/_nx/v1/copy", &[], copy.as_bytes()).0, 200 | 202));
    until("the copy inside the PC", || h.root.join("new/a.txt").exists());
    assert_eq!((fs::read(h.root.join("small.txt")).unwrap(), fs::read(h.root.join("new/big.bin")).unwrap()), (b"small".to_vec(), b"pieces".to_vec()));
    // An unfinished file of a copy that didn't work goes again.
    assert_eq!(go("PUT", "/.NX-put-2", &[], b"half").0, 201);
    assert_eq!(go("DELETE", "/.NX-put-2", &[], b"").0, 204);

    // What doesn't: everything that would change what is there.
    let (names, before) = (h.names(), fs::read(h.root.join("a.txt")).unwrap());
    assert_eq!(go("PUT", "/.NX-put-3", &[], b"other").0, 201);
    let refused = |what: &str, a: (u16, String, Vec<u8>)| {
        assert_eq!((a.0, a.1.contains("X-NX-Refusal: away")), (403, true), "{what}: {}", a.1);
        assert_eq!(String::from_utf8(a.2).unwrap(), "From outside, NewExplorer only looks and copies. At home it can do this too.", "{what}");
    };
    refused("delete a file", go("DELETE", "/a.txt", &[], b""));
    refused("delete a folder", go("DELETE", "/folder", &[], b""));
    refused("delete with its version", go("DELETE", "/a.txt", &[("X-NX-Revision", &revision)], b""));
    refused("a folder with that name", go("DELETE", "/.NX-put-folder", &[], b""));
    refused("a file in it", go("DELETE", "/.NX-put-folder/x", &[], b""));
    refused("a way round", go("DELETE", "/.NX-put-3/../a.txt", &[], b""));
    refused("rename", go("MOVE", "/a.txt", &[("Destination", "/b.txt"), ("Overwrite", "F")], b""));
    refused("move", go("MOVE", "/a.txt", &[("Destination", "/folder/a.txt"), ("Overwrite", "F")], b""));
    refused("into another folder", go("MOVE", "/.NX-put-3", &[("Destination", "/folder/a.txt"), ("Overwrite", "F")], b""));
    refused("over a file", go("MOVE", "/.NX-put-3", &[("Destination", "/a.txt"), ("Overwrite", "T")], b""));
    refused("over a file, without a word about it", go("MOVE", "/.NX-put-3", &[("Destination", "/a.txt")], b""));
    refused("over a file, with its version", go("MOVE", "/.NX-put-3", &[("Destination", "/a.txt"), ("X-NX-Dest-Revision", &revision)], b""));
    refused("no place named", go("MOVE", "/.NX-put-3", &[], b""));
    refused("COPY", go("COPY", "/a.txt", &[("Destination", "/b.txt")], b""));
    refused("PUT over a file", go("PUT", "/a.txt", &[], b"new"));
    refused("in pieces, over a file", go("POST", "/_nx/v1/upload/init", &[], br#"{"path":"/a.txt","size":3,"overwrite":true}"#));
    refused("in pieces, with its version", go("POST", "/_nx/v1/upload/init", &[], json!({ "path": "/a.txt", "size": 3, "overwrite": true, "revision": revision }).to_string().as_bytes()));
    refused("a copy inside the PC, over a file", go("POST", "/_nx/v1/copy", &[], json!({ "id": "1".repeat(32), "from": "/small.txt", "to": "/a.txt", "overwrite": true }).to_string().as_bytes()));
    // A name that is taken, without the wish to replace: the usual answer.
    assert_eq!(go("MOVE", "/.NX-put-3", &[("Destination", "/a.txt"), ("Overwrite", "F")], b"").0, 409);
    assert_eq!(go("POST", "/_nx/v1/upload/init", &[], br#"{"path":"/a.txt","size":3}"#).0, 409);
    assert_eq!(go("MKCOL", "/folder", &[], b"").0, 409);
    assert_eq!(go("DELETE", "/.NX-put-3", &[], b"").0, 204);
    assert_eq!((h.names(), fs::read(h.root.join("a.txt")).unwrap()), (names, before), "all is as it was");

    // "Replace" was chosen at home, and the copy goes on outside: its end waits for home.
    let (code, _, body) = h.home("POST", "/_nx/v1/upload/init", &grant, &[], br#"{"path":"/a.txt","size":3,"overwrite":true}"#);
    assert_eq!(code, 201);
    let up = id(&body);
    assert_eq!(go("PUT", &format!("/_nx/v1/upload/{up}?offset=0"), &[], b"new").0, 200);
    refused("the end of a Replace", go("POST", &format!("/_nx/v1/upload/{up}/commit"), &[], b"{}"));
    assert_eq!(fs::read(h.root.join("a.txt")).unwrap(), b"hello");
    assert_eq!(h.home("POST", &format!("/_nx/v1/upload/{up}/commit"), &grant, &[], b"{}").0, 200);
    assert_eq!(fs::read(h.root.join("a.txt")).unwrap(), b"new");
}

const BIG: usize = 64 * 1024 * 1024;

/// 6.4, number 7: whatever ends it, everybody is out within 2 seconds, and nothing half done gets its real name.
#[test]
fn b86_the_end_cuts_everybody_within_two_seconds() {
    type End = fn(&Home);
    let ends: [(&str, End, bool); 6] = [
        ("Close now", |h| h.away.close().unwrap(), true),
        ("its time is over", |h| { h.pc.pass(12 * 3600); }, true),
        ("the word is taken away", |h| h.phones.change_word("deny", A, "away").unwrap(), false),
        ("the pairing ends", |h| h.phones.change_trust("revoke", A).unwrap(), false),
        ("the iPhone is disconnected here", |h| h.phones.change_trust("disconnect", A).unwrap(), false),
        ("the Companion has no way in any more", |h| { h.away.way.get().unwrap().close(); }, true),
    ];
    for (n, (what, end, port_free)) in ends.into_iter().enumerate() {
        let mut h = Home::new(&format!("end{n}"));
        let (grant, mine) = h.let_in(A);
        let f = fs::File::create(h.root.join("big.bin")).unwrap();
        f.set_len(BIG as u64).unwrap();
        h.open();
        // A download that runs, one that nobody reads, and somebody who only holds the line.
        let get = head("GET", "/big.bin", &grant, &[], 0);
        let mut runs = h.visit(&mine).unwrap();
        runs.write_all(get.as_bytes()).unwrap();
        let mut some = vec![0u8; 512 * 1024];
        runs.read_exact(&mut some).unwrap();
        let mut stuck = h.visit(&mine).unwrap();
        stuck.write_all(get.as_bytes()).unwrap();
        stuck.read_exact(&mut some[..1024]).unwrap();
        let mut idle = h.visit(&mine).unwrap();
        assert_eq!(ask(&mut idle, "GET", "/a.txt", &grant, &[], b"").unwrap().0, 200);
        // An upload in one piece, and one in pieces, each with half of its bytes.
        let mut put = h.visit(&mine).unwrap();
        put.write_all(head("PUT", "/whole.bin", &grant, &[], 1_000_000).as_bytes()).unwrap();
        put.write_all(&vec![7u8; 500_000]).unwrap();
        let (_, _, body) = h.outside(&mine, "POST", "/_nx/v1/upload/init", &grant, &[], br#"{"path":"/pieces.bin","size":1000000}"#).unwrap();
        let up = serde_json::from_slice::<Value>(&body).unwrap()["id"].as_str().unwrap().to_string();
        let mut piece = h.visit(&mine).unwrap();
        piece.write_all(head("PUT", &format!("/_nx/v1/upload/{up}?offset=0"), &grant, &[], 1_000_000).as_bytes()).unwrap();
        piece.write_all(&vec![7u8; 500_000]).unwrap();
        // Somebody at the door, with nothing said.
        let mut at_the_door = TcpStream::connect((Ipv4Addr::LOCALHOST, h.port)).unwrap();
        thread::sleep(Duration::from_millis(50));

        let t = Instant::now();
        end(&h);
        // "Close now" comes back when everybody has gone, and it doesn't have to wait for that.
        assert!(t.elapsed() < Duration::from_secs(1), "{what} took {:?}", t.elapsed());
        for (who, line) in [("the download", &mut runs), ("the one that nobody reads", &mut stuck), ("the quiet one", &mut idle), ("the upload", &mut put), ("the piece", &mut piece)] {
            line.sock.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            dies(line);
            assert!(t.elapsed() < SOON, "{what}: {who} after {:?}", t.elapsed());
        }
        if port_free {
            dies(&mut at_the_door);
            assert!(t.elapsed() < SOON, "{what}: at the door");
            until("closed", || h.away.left() == 0 || n == 5);
            until("another program may have the port", || TcpListener::bind((Ipv4Addr::LOCALHOST, h.port)).is_ok());
            assert!(t.elapsed() < SOON, "{what}: the port after {:?}", t.elapsed());
            // Not timed: on Windows a call to a port that nobody has is tried again for 2 seconds before it fails.
            assert!(TcpStream::connect((Ipv4Addr::LOCALHOST, h.port)).is_err(), "{what}: the port answers nobody");
        }
        assert!(!h.gets_in(&mine, &grant), "{what}");
        until("no half file stays under a real name", || !h.root.join("whole.bin").exists() && !h.root.join("pieces.bin").exists());
        // The thread of an upload that was cut takes its file away when it notices, which takes a moment on a busy PC.
        until("no unfinished upload stays", || !h.names().iter().any(|n| n.starts_with(".NX-put-")));
        // What is in pieces stays unfinished, and can go on at home while the pairing holds.
        if n != 3 && n != 4 { assert_eq!(h.home("GET", &format!("/_nx/v1/upload/{up}/status"), &grant, &[], b"").0, 200, "{what}"); }
    }
}

/// What was begun from outside inside this PC ends with this opening, also when Away is opened again at once.
#[test]
fn b86_a_copy_inside_the_pc_that_was_started_from_outside_ends_too() {
    for (n, ends) in [(|h: &Home| h.away.close().unwrap()) as fn(&Home), |h| { h.away.close().unwrap(); h.away.open(12).unwrap(); }, |h| h.phones.change_word("deny", A, "away").unwrap()].into_iter().enumerate() {
        let mut h = Home::new(&format!("inside{n}"));
        let (grant, mine) = h.let_in(A);
        fs::write(h.root.join("big.bin"), vec![7u8; 4 * 1024 * 1024]).unwrap();
        // It stands still after its first piece until the door is closed.
        let go_on = Arc::new(AtomicBool::new(false));
        let waits = go_on.clone();
        h.rooms.copies().set_hooks(crate::server_copy::TestHooks {
            after_first_chunk: Some(Arc::new(move |_| until("the end", || waits.load(SeqCst)))), ..Default::default()
        });
        h.open();
        let ask = json!({ "id": "0123456789abcdef0123456789abcdef", "from": "/big.bin", "to": "/copied.bin" }).to_string();
        assert_eq!(h.outside(&mine, "POST", "/_nx/v1/copy", &grant, &[], ask.as_bytes()).unwrap().0, 202);
        ends(&h);
        let t = Instant::now();
        go_on.store(true, SeqCst);
        until("it stops", || serde_json::from_slice::<Value>(&h.home("GET", "/_nx/v1/copy/0123456789abcdef0123456789abcdef", &grant, &[], b"").2).is_ok_and(|v| v["state"] == "failed" || v["state"] == "cancelled"));
        assert!(t.elapsed() < SOON, "{n}: {:?}", t.elapsed());
        assert_eq!(h.names(), ["a.txt", "big.bin", "folder"], "{n}: nothing of it stays");
    }
}

/// Before the lock: whoever says nothing goes after its time, a crowd doesn't shut out the iPhone, and home isn't touched by it.
#[test]
fn b86_a_crowd_at_the_door_shuts_nobody_out() {
    let mut h = Home::with("crowd", Duration::from_millis(1500));
    let (grant, mine) = h.let_in(A);
    h.open();
    let t = Instant::now();
    let mut crowd: Vec<TcpStream> = (0..60).map(|_| TcpStream::connect((Ipv4Addr::LOCALHOST, h.port)).unwrap()).collect();
    for s in &crowd { s.set_read_timeout(Some(Duration::from_secs(10))).unwrap(); }
    until("the oldest of them went at once", || h.kept_out() >= 44);
    assert!(t.elapsed() < Duration::from_millis(1400), "before their time was over");
    assert!(h.gets_in(&mine, &grant), "the iPhone gets in between them");
    assert_eq!(h.home("GET", "/a.txt", &grant, &[], b"").0, 200);
    // One that sends a byte now and then doesn't get more time.
    let mut slow = TcpStream::connect((Ipv4Addr::LOCALHOST, h.port)).unwrap();
    let begun = Instant::now();
    slow.set_nonblocking(true).unwrap();
    let gone = loop {
        let _ = slow.write(&[0x16]);
        match slow.read(&mut [0u8; 64]) { Ok(0) => break true, Err(e) if e.kind() == io::ErrorKind::WouldBlock => {} , Err(_) => break true, Ok(_) => {} }
        if begun.elapsed() > Duration::from_secs(6) { break false; }
        thread::sleep(Duration::from_millis(100));
    };
    assert!(gone && begun.elapsed() < Duration::from_secs(4), "{:?}", begun.elapsed());
    for s in &mut crowd { dies(s); }
    assert!(t.elapsed() < Duration::from_secs(8));
}

/// 256 may wait at the door, 16 from one address. Whoever has waited enough goes first. Before that the address with the most places gives one,
/// if it has more than the eight of an iPhone, and else the oldest goes.
#[test]
fn b86_the_places_at_the_door() {
    let l = TcpListener::bind("127.0.0.1:0").unwrap();
    let now = Instant::now() + Duration::from_secs(60);
    let ip = |a: usize| IpAddr::from([203, 0, (a / 250) as u8, (a % 250) as u8]);
    // Nobody is cut here, so one socket does for all of them.
    let one = TcpStream::connect(l.local_addr().unwrap()).unwrap();
    let waits = |number: usize, from: usize, ms: u64| Waits { number, from: ip(from), socket: one.try_clone().unwrap(), since: now - Duration::from_millis(ms) };
    let goes = |w: &[Waits], from: usize| who_goes(w, ip(from), now).map(|i| w[i].number);
    const IPHONE: usize = 999;
    // One address has 16 places, and then its own oldest goes, also while there is room.
    let mut w: Vec<Waits> = (0..16).map(|n| waits(n, 1, 900)).collect();
    assert_eq!((goes(&w, 1), goes(&w, 2)), (Some(0), None));
    // The iPhone is in the middle of its greeting, with eight calls at once. Twenty strangers have all the other places and call again and again.
    w = (0..8).map(|n| waits(n, IPHONE, 300)).chain((8..256).map(|n| waits(n, n % 20, 100))).collect();
    assert_eq!((goes(&w, 400), goes(&w, 1), goes(&w, IPHONE)), (Some(8), Some(8), Some(8)), "the oldest of the address with the most places, never the iPhone");
    // Only one place less in all. Then nobody goes.
    let last = w.pop().unwrap();
    assert_eq!(goes(&w, 400), None);
    w.push(last);
    // Somebody who says nothing and has waited a second goes before all others, whoever has more places.
    w[0].since = now - Duration::from_secs(1);
    assert_eq!(goes(&w, 400), Some(0));
    w[0].since = now - Duration::from_millis(999);
    assert_eq!(goes(&w, 400), Some(8));
    // A big crowd with one place each. The iPhone has the most places, but no more than it needs, so the oldest goes and not the iPhone.
    w = (0..100).map(|n| waits(n, n, 300)).chain((100..108).map(|n| waits(n, IPHONE, 200))).chain((108..256).map(|n| waits(n, n, 100))).collect();
    assert_eq!((goes(&w, 400), goes(&w, IPHONE)), (Some(0), Some(0)), "the oldest, never the iPhone");
    // With one more than eight an address gives its own oldest.
    w[255].from = ip(IPHONE);
    assert_eq!(goes(&w, 400), Some(100));

    // The door does as it says: the new one always gets its place, and the one that goes is cut.
    let h = Home::new("places");
    let opening = Opening { away: Arc::downgrade(&h.away), rooms: h.rooms.clone(), greeting: GREETING, open: Arc::new(AtomicBool::new(true)), list: Default::default(), waiting: Default::default(), threads: AtomicUsize::new(0) };
    let who = |o: &Opening| lock(&o.waiting).iter().map(|x| x.number).collect::<Vec<_>>();
    let mut theirs = Vec::new();
    for n in 0..20 { theirs.push(TcpStream::connect(l.local_addr().unwrap()).unwrap()); opening.takes_a_place(n, ip(1), theirs[n].try_clone().unwrap()); }
    assert_eq!(who(&opening), (4..20).collect::<Vec<_>>(), "its own oldest goes");
    theirs[0].set_read_timeout(Some(SOON)).unwrap();
    assert!(dies(&mut theirs[0]) < SOON);
    opening.leaves_the_place(5);
    opening.leaves_the_place(99);
    assert_eq!(who(&opening), [4].into_iter().chain(6..20).collect::<Vec<_>>());
}

/// A call from any address of this computer itself (127.x.y.z), because one address gets only 16 places.
fn call_from(ip: [u8; 4], port: u16) -> io::Result<TcpStream> {
    #[repr(C)]
    struct Address { family: u16, port: u16, ip: [u8; 4], zero: [u8; 8] }
    let address = |ip: [u8; 4], port: u16| Address { family: 2, port: port.to_be(), ip, zero: [0; 8] };
    #[cfg(windows)]
    type Number = usize;
    #[cfg(not(windows))]
    type Number = i32;
    #[cfg_attr(windows, link(name = "ws2_32"))]
    extern "system" {
        fn socket(family: i32, kind: i32, protocol: i32) -> Number;
        fn bind(socket: Number, address: *const Address, length: i32) -> i32;
        fn connect(socket: Number, address: *const Address, length: i32) -> i32;
    }
    // SAFETY: the new socket belongs to `call` alone, and both addresses live until the calls have come back.
    unsafe {
        let new = socket(2, 1, 0);
        if new == !0 { return Err(io::Error::last_os_error()); }
        #[cfg(windows)]
        let call = <TcpStream as std::os::windows::io::FromRawSocket>::from_raw_socket(new as u64);
        #[cfg(not(windows))]
        let call = <TcpStream as std::os::fd::FromRawFd>::from_raw_fd(new);
        if bind(new, &address(ip, 0), 16) != 0 || connect(new, &address([127, 0, 0, 1], port), 16) != 0 { return Err(io::Error::last_os_error()); }
        Ok(call)
    }
}

/// This test alone has about 1,200 sockets open, and Linux often allows a program only 1,024.
fn many_sockets() {
    #[cfg(target_os = "linux")]
    {
        #[repr(C)]
        struct Limit { now: u64, most: u64 }
        extern "C" {
            fn getrlimit(what: i32, limit: *mut Limit) -> i32;
            fn setrlimit(what: i32, limit: *const Limit) -> i32;
        }
        let mut l = Limit { now: 0, most: 0 };
        // SAFETY: both only read or write `l`. 7: open files.
        unsafe { if getrlimit(7, &mut l) == 0 && l.now < 8192 { l.now = l.most.min(8192); setrlimit(7, &l); } }
    }
}

/// All 256 places before the lock are taken by 300 strangers with an address each, and the iPhone still gets its 24 places behind it. Then
/// everything is full, and "Close now" cuts all 280 within two seconds.
#[test]
fn b86_a_full_door_lets_the_iphone_in_and_closes_in_time() {
    many_sockets();
    // Long enough that no stranger goes by himself, also on a busy PC.
    let mut h = Home::with("full", Duration::from_secs(60));
    fs::File::create(h.root.join("big.bin")).unwrap().set_len(BIG as u64).unwrap();
    let (grant, mine) = h.let_in(A);
    h.open();
    let (mut crowd, mut inside): (Vec<TcpStream>, Vec<Line>) = Default::default();
    let port = h.port;
    let more = |n: usize, crowd: &mut Vec<TcpStream>| for _ in 0..n {
        let i = crowd.len();
        let mut c = call_from([127, 7, (i / 200) as u8, (i % 200) as u8 + 1], port).unwrap();
        // Some say nothing, and some begin like a greeting.
        if i % 3 == 0 { let _ = c.write_all(&[0x16, 3, 1, 2, 0, 1]); }
        c.set_nonblocking(true).unwrap();
        crowd.push(c);
    };
    let here = |crowd: &[TcpStream]| crowd.iter().filter(|c| matches!((&**c).read(&mut [0u8; 8]), Err(e) if e.kind() == io::ErrorKind::WouldBlock)).count();
    more(300, &mut crowd);
    until("the 44 oldest went", || h.kept_out() == 44);
    assert_eq!(here(&crowd), MOST_WAITING);
    for n in 0..MOST_INSIDE {
        let mut line = h.visit(&mine).unwrap();
        assert_eq!(ask(&mut line, "GET", "/a.txt", &grant, &[], b"").unwrap().0, 200, "{n}");
        // Every third one is in the middle of a download that nobody reads.
        if n % 3 == 0 { line.write_all(head("GET", "/big.bin", &grant, &[], 0).as_bytes()).unwrap(); }
        inside.push(line);
    }
    more(MOST_INSIDE, &mut crowd);
    until("their places are taken again", || here(&crowd) == MOST_WAITING);
    assert_eq!(h.home("GET", "/a.txt", &grant, &[], b"").0, 200);

    let t = Instant::now();
    h.away.close().unwrap();
    let closed = t.elapsed();
    for c in &mut crowd { c.set_nonblocking(false).unwrap(); c.set_read_timeout(Some(Duration::from_secs(5))).unwrap(); dies(c); }
    for line in &mut inside { line.sock.set_read_timeout(Some(Duration::from_secs(5))).unwrap(); dies(line); }
    let all = t.elapsed();
    assert!(closed < SOON && all < SOON, "closed after {closed:?}, the last one gone after {all:?}");
    until("another program may have the port", || TcpListener::bind((Ipv4Addr::LOCALHOST, h.port)).is_ok());
}

/// Behind the lock 24 at once, and they take no place of the ones at home.
#[test]
fn b86_twenty_four_inside_and_home_has_its_own_places() {
    let mut h = Home::new("inside");
    let (grant, mine) = h.let_in(A);
    h.open();
    let mut lines: Vec<Line> = (0..MOST_INSIDE).map(|_| { let mut l = h.visit(&mine).unwrap(); assert_eq!(ask(&mut l, "GET", "/a.txt", &grant, &[], b"").unwrap().0, 200); l }).collect();
    assert!(!h.gets_in(&mine, &grant), "one more doesn't fit");
    assert_eq!(h.home("GET", "/a.txt", &grant, &[], b"").0, 200);
    assert_eq!(ask(&mut lines[0], "GET", "/a.txt", &grant, &[], b"").unwrap().0, 200, "who is in stays");
    drop(lines.pop());
    until("a place is free again", || h.gets_in(&mine, &grant));
    assert_eq!(h.kept_out(), 0, "an iPhone that finds no place is no stranger");
}

/// The three steps, each one repeated, lost or in the wrong order.
#[test]
fn b86_the_exchange_of_the_key() {
    let mut h = Home::new("keys");
    let (grant, other) = (h.trust(A), h.trust(B));
    let (first, second) = ("1".repeat(32), "2".repeat(32));
    let (private, public) = new_key();
    h.open();
    let key = "/_nx/v1/away-key";
    let device = |h: &Home| serde_json::from_slice::<Value>(&h.home("GET", "/_nx/v1/device", &grant, &[], b"").2).unwrap()["away"].clone();
    assert_eq!(device(&h), json!({ "allowed": false }));

    // Not a key, no number, no grant, the shared password.
    assert_eq!(h.step("POST", key, &grant, &first, &public[..64]).0, 400);
    assert_eq!(h.step("POST", key, &grant, "x", &public).0, 400);
    assert_eq!(h.home("POST", key, "", &[], b"").0, 401);
    assert_eq!(h.home("POST", key, LANPASS, &[("X-NX-Item", &first), ("X-NX-Away-Key", &crate::crypto::to_hex(&public))], b"").0, 403);
    assert!(h.away.question(&h.phones).is_none());

    // Asked, and asked again: one question. The same number with another key isn't the same question.
    assert_eq!(h.step("GET", key, &grant, &first, b"").1["state"], "unknown");
    for _ in 0..2 { assert_eq!(h.step("POST", key, &grant, &first, &public), (200, json!({ "state": "waiting" }))); }
    assert_eq!(h.step("POST", key, &grant, &first, &new_key().1).0, 409);
    assert_eq!(h.away.question(&h.phones), Some((A.into(), first.clone())));
    assert_eq!(h.step("GET", key, &other, &first, b"").1["state"], "unknown", "another iPhone hears nothing of it");
    assert_eq!(h.step("POST", "/_nx/v1/away-key/done", &grant, &first, b"").1["state"], "unknown", "nothing to finish yet");
    assert_eq!(device(&h), json!({ "allowed": false }), "a question gives nothing");

    // "Don't allow". Then a new question, and "Allow" for the old one counts for nothing.
    h.away.answer(&h.phones, A, &first, false).unwrap();
    assert_eq!(h.step("GET", key, &grant, &first, b"").1["state"], "no");
    assert_eq!(h.step("POST", key, &grant, &first, &public).1["state"], "no", "asked again with the same number");
    assert_eq!(h.away.answer(&h.phones, A, &first, true), Err(super::super::AwayError::NoQuestion));
    assert_eq!(h.step("POST", key, &grant, &second, &public).1["state"], "waiting");
    assert_eq!(h.away.answer(&h.phones, A, &first, true), Err(super::super::AwayError::NoQuestion));
    assert_eq!(h.away.answer(&h.phones, B, &second, true), Err(super::super::AwayError::NoQuestion));

    // "Allow": the same answer as often as it is asked, and the certificate works at once, because the answer may get lost.
    h.away.answer(&h.phones, A, &second, true).unwrap();
    assert!(h.away.question(&h.phones).is_none());
    let yes = h.step("GET", key, &grant, &second, b"").1;
    assert_eq!((&yes["state"], &yes), (&json!("yes"), &h.step("GET", key, &grant, &second, b"").1));
    assert_eq!(yes, h.step("POST", key, &grant, &second, &public).1);
    let mine: Id = (crate::crypto::base64_decode(yes["certificate"].as_str().unwrap()).unwrap(), private);
    assert!(h.gets_in(&mine, &grant));
    for _ in 0..2 { assert_eq!(h.step("POST", "/_nx/v1/away-key/done", &grant, &second, b"").1["state"], "done"); }
    assert_eq!(h.step("GET", key, &grant, &second, b"").1["state"], "done");
    assert_eq!((&device(&h)["allowed"], &device(&h)["key"], &device(&h)["port"]), (&json!(true), &json!(true), &json!(h.port)));

    // Another key. Until it is finished both work. A stop before the end leaves the old one.
    let change = |h: &Home, number: &str| -> Id {
        let (private, public) = new_key();
        assert_eq!(h.step("POST", key, &grant, number, &public).1["state"], "waiting");
        h.away.answer(&h.phones, A, number, true).unwrap();
        (crate::crypto::base64_decode(h.step("GET", key, &grant, number, b"").1["certificate"].as_str().unwrap()).unwrap(), private)
    };
    let third = change(&h, &"3".repeat(32));
    assert!(h.gets_in(&mine, &grant));
    assert_eq!(h.step("DELETE", key, &grant, &"3".repeat(32), b"").1["state"], "cancelled");
    assert!(h.gets_in(&mine, &grant) && !h.gets_in(&third, &grant));
    // Finished: the old one is out. Its open lines are cut too.
    let fourth = change(&h, &"4".repeat(32));
    let mut line = h.visit(&mine).unwrap();
    assert_eq!(ask(&mut line, "GET", "/a.txt", &grant, &[], b"").unwrap().0, 200);
    h.step("POST", "/_nx/v1/away-key/done", &grant, &"4".repeat(32), b"");
    assert!(dies(&mut line) < SOON);
    assert!(!h.gets_in(&mine, &grant) && h.gets_in(&fourth, &grant));
    assert_eq!(h.step("POST", "/_nx/v1/away-key/done", &grant, &"3".repeat(32), b"").1["state"], "unknown", "a late word about another change");
    // "Done" got lost: the first visit with the new one ends the old one.
    let fifth = change(&h, &"5".repeat(32));
    assert!(h.gets_in(&fourth, &grant) && h.gets_in(&fifth, &grant) && !h.gets_in(&fourth, &grant));
    // It never comes: 10 minutes, then only the new one.
    let sixth = change(&h, &"6".repeat(32));
    h.pc.pass(9 * 60);
    assert!(h.gets_in(&fifth, &grant));
    h.pc.pass(2 * 60);
    assert!(!h.gets_in(&fifth, &grant) && h.gets_in(&sixth, &grant));

    // "Turn off Away on this iPhone", said at home.
    assert_eq!(h.step("DELETE", key, &grant, "", b"").1["state"], "off");
    assert!(!h.gets_in(&sixth, &grant));
    assert_eq!(device(&h), json!({ "allowed": false }));
    assert_eq!(h.home("GET", "/a.txt", &grant, &[], b"").0, 200, "at home all is as before");
}

/// A question that nobody answers goes after 10 minutes. One of an iPhone that isn't trusted any more isn't shown.
#[test]
fn b86_a_question_waits_ten_minutes_and_ends_with_its_iphone() {
    let h = Home::new("asks");
    let grant = h.trust(A);
    let (number, public) = ("1".repeat(32), new_key().1);
    let asks = || h.step("POST", "/_nx/v1/away-key", &grant, &number, &public).1["state"].clone();
    assert_eq!(asks(), "waiting");
    h.pc.pass(601);
    assert!(h.away.question(&h.phones).is_none());
    assert_eq!(h.away.answer(&h.phones, A, &number, true), Err(super::super::AwayError::NoQuestion));
    assert_eq!(asks(), "waiting");
    assert_eq!(h.step("DELETE", "/_nx/v1/away-key", &grant, &number, b"").1["state"], "cancelled");
    assert!(h.away.question(&h.phones).is_none());
    assert_eq!(asks(), "waiting");
    h.phones.change_trust("disconnect", A).unwrap();
    assert!(h.away.question(&h.phones).is_none());
    // The window takes it away for good (`/_nx_ui/trust`), so it isn't there again after "Connect".
    h.away.forget_question(A);
    h.phones.change_trust("connect", A).unwrap();
    assert!(h.away.question(&h.phones).is_none());
    assert_eq!(asks(), "waiting");
    h.phones.change_trust("revoke", A).unwrap();
    assert!(h.away.answer(&h.phones, A, &number, true).is_err(), "no key for somebody who isn't trusted");
    assert!(!h.phones.has_away_key(A));
    // The iPhone itself ends the trust, at home.
    let (b, key) = (h.trust(B), format!("{B:k<43}"));
    assert_eq!(h.step("POST", "/_nx/v1/away-key", &b, &number, &new_key().1).1["state"], "waiting");
    assert!(h.away.waits(B));
    assert_eq!(h.home("POST", "/_nx/v1/pairing/revoke", LANPASS, &[("X-NX-Pairing-Id", B), ("X-NX-Phone-Key", &key)], b"").0, 200);
    assert!(!h.away.waits(B));
}

/// 6.4, number 8: what is saved comes back, and what is damaged stays closed.
#[test]
fn b86_door_and_keys_after_a_restart() {
    let mut h = Home::new("restart");
    let (grant, mine) = h.let_in(A);
    h.open();
    let (pin, port, dir, pc) = (h.pin(), h.port, h.dir.clone(), h.pc.clone());
    let text = |f: &str| fs::read_to_string(dir.join("settings").join(f)).unwrap();
    let key = h.away.own().unwrap().key;
    for f in ["away.json", "trusted-devices.json"] { assert!(!text(f).contains(&crate::crypto::base64_encode(&key)), "the door's key never stands readable in {f}"); }
    // The Companion ends without closing, as when the PC is switched off. Nobody is left there, and the port is free.
    let ends = |h: Home| { h.away.way.get().unwrap().close(); h.stop.store(true, SeqCst); let _ = TcpStream::connect(h.at_home); std::mem::forget(h); };
    ends(h);
    let h = Home::start(dir.clone(), pc.clone(), GREETING);
    assert_eq!((h.pin(), h.port, h.away.left()), (pin.clone(), port, 12 * 3600), "the same door, for the rest of its time");
    assert!(h.gets_in(&mine, &grant));
    ends(h);
    // Another Windows account, or a file from another PC: its key can't be read. A new door, and never without a lock.
    let mut v: Value = serde_json::from_str(&text("away.json")).unwrap();
    v["door_key"] = json!(crate::crypto::base64_encode(b"nonsense"));
    v["door_until"] = json!(0);
    v["end"] = Value::Null;
    fs::write(dir.join("settings/away.json"), v.to_string()).unwrap();
    let mut h = Home::start(dir.clone(), pc.clone(), GREETING);
    assert_eq!(h.away.left(), 0);
    h.open();
    assert_ne!(h.pin(), pin);
    assert!(h.gets_in(&mine, &grant), "the iPhone's own key still counts, once it knows the new door");
    ends(h);
    // Damaged: closed.
    fs::write(dir.join("settings/away.json"), "{").unwrap();
    let h = Home::start(dir.clone(), pc, GREETING);
    assert_eq!(h.away.left(), 0);
    assert!(TcpStream::connect((Ipv4Addr::LOCALHOST, h.port)).is_err());
}

/// Everybody in the internet sees the door's certificate, and this code is public. So nothing in it may say which program it is.
#[test]
fn b86_the_doors_certificate_cant_be_recognized() {
    const DAY: u64 = 24 * 3600;
    let now = 1_800_000_000;
    let all: Vec<Own> = (0..8).map(|_| Own::new(now).unwrap()).collect();
    let has = |own: &Own, what: &[u8]| own.certificate.windows(what.len()).any(|w| w.eq_ignore_ascii_case(what));
    // What stands between two tags of its text: here the one name, twice, and the two dates.
    let parts = |own: &Own, tag: u8| -> Vec<Vec<u8>> {
        let c = &own.certificate;
        (0..c.len() - 2).filter(|&i| c[i] == tag && c.get(i + 2..i + 2 + c[i + 1] as usize).is_some_and(|t| t.len() >= 6 && t.iter().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'Z')))
            .map(|i| c[i + 2..i + 2 + c[i + 1] as usize].to_vec()).collect()
    };
    for own in &all {
        // ("door" alone can come out of six to fourteen random letters once in a while. The length below leaves it out as a name.)
        for word in ["invalid", "phone", "explorer", "companion", "rcgen", "localhost"] { assert!(!has(own, word.as_bytes()), "{word}"); }
        // No other names, no purpose, nothing that nobody asked for: the number of each of these begins with 2.5.29. Four bytes of it, because two
        // of them stand in a random key now and then.
        assert!(!own.certificate.windows(4).any(|w| w == [0x06, 0x03, 0x55, 0x1d]), "no extensions");
        let names = parts(own, 0x0c);
        assert_eq!((names.len(), &names[0]), (2, &names[1]), "it signs itself: {names:?}");
        assert!((6..=14).contains(&names[0].len()), "{names:?}");
        assert!((700 * DAY..=800 * DAY).contains(&(own.until - now)) && own.holds(now), "{}", own.until - now);
    }
    for (i, a) in all.iter().enumerate() { for b in &all[i + 1..] {
        assert_ne!(parts(a, 0x0c)[0], parts(b, 0x0c)[0]);
        assert_ne!(parts(a, 0x17), parts(b, 0x17), "another beginning and another end");
        assert_ne!(a.until, b.until);
    } }
}

/// One of the first ones, which had a name of its own. It goes as soon as Away is closed, never while an iPhone may be outside.
#[test]
fn b86_an_old_certificate_of_the_door_goes_when_it_is_closed() {
    let mut h = Home::new("old");
    let (grant, mine) = h.let_in(A);
    h.open();
    let (dir, pc) = (h.dir.clone(), h.pc.clone());
    let ends = |h: Home| { h.away.way.get().unwrap().close(); h.stop.store(true, SeqCst); let _ = TcpStream::connect(h.at_home); std::mem::forget(h); };
    ends(h);
    let old = rcgen::generate_simple_self_signed(vec!["door.invalid".to_string()]).unwrap();
    let file = dir.join("settings/away.json");
    let mut v: Value = serde_json::from_str(&fs::read_to_string(&file).unwrap()).unwrap();
    v["door_certificate"] = json!(crate::crypto::base64_encode(old.cert.der()));
    v["door_key"] = json!(crate::crypto::base64_encode(&crate::trust::Protector::protect(&super::super::tests::Hidden(false), &old.key_pair.serialize_der()).unwrap()));
    fs::write(&file, v.to_string()).unwrap();
    let h = Home::start(dir, pc, GREETING);
    let pin = certificate_hash(old.cert.der());
    assert!(h.away.left() > 0);
    assert_eq!(h.pin(), pin, "open again after the update: an iPhone outside knows only this one");
    assert!(h.gets_in(&mine, &grant));
    h.away.close().unwrap();
    assert_ne!(h.pin(), pin);
    h.away.open(12).unwrap();
    assert!(h.gets_in(&mine, &grant), "with the same key, once the iPhone knows the new door");
}

/// The door keeps its certificate for as long as it can, and never changes it while somebody may be inside.
#[test]
fn b86_the_doors_certificate_changes_only_while_it_is_closed() {
    let mut h = Home::new("own");
    let (pin, lasts) = (h.pin(), h.away.own().unwrap().until - h.away.date());
    h.pc.pass(lasts - 101 * 24 * 3600);
    assert_eq!(h.pin(), pin);
    h.open();
    h.pc.pass(2 * 3600);
    h.pc.date.fetch_add(3 * 24 * 3600, SeqCst);
    assert_eq!(h.pin(), pin, "open: the same");
    h.away.close().unwrap();
    assert_ne!(h.pin(), pin);
    // Two certificates never have the same number, or an iPhone would keep only one of them.
    let (own, public) = (h.away.own().unwrap(), new_key().1);
    let all: Vec<Vec<u8>> = (0..4).map(|_| own.for_phone(&public).unwrap()).collect();
    for (i, a) in all.iter().enumerate() { for b in &all[i + 1..] { assert_ne!(a[15..31], b[15..31]); } }
    assert!(all[0].windows(15).any(|w| w == b"99991231235959Z"), "without an end");
    assert_eq!(super::super::keys::clean_public_key(&crate::crypto::to_hex(&public)), Some(public));
    for no in ["", "04", &"05".repeat(65), &format!("04{}", "g".repeat(128)), &"04".repeat(66)] { assert_eq!(super::super::keys::clean_public_key(no), None, "{no}"); }
}

/// Always open: near its end the real door takes its next certificate at the same port. The iPhone's own key goes on, and it finds the door by
/// the certificate that the PC told it at home.
#[test]
fn b86_always_open_the_real_door_changes_its_certificate() {
    let mut h = Home::new("next");
    h.port = free_port();
    h.away.set_port(h.port as u64).unwrap();
    h.away.open_always().unwrap();
    let (grant, id) = h.let_in(A);
    let (first, end) = (h.pin(), h.away.own().unwrap().until);
    let on = |date: u64| {
        h.pc.pass(date - h.away.date());
        let opening = h.away.inner().opening;
        h.away.look(opening);
    };
    on(end - 99 * 24 * 3600);
    let told = h.away.for_phone(true, true).unwrap();
    let next = told["door_next"].as_str().unwrap().to_string();
    assert_eq!(told["door"], json!(first));
    let mut inside = h.visit(&id).unwrap();
    assert_eq!(ask(&mut inside, "GET", "/a.txt", &grant, &[], b"").unwrap().0, 200);
    on(end - 24 * 3600);
    until("another certificate", || h.pin() == next);
    assert!(dies(&mut inside) < SOON, "who was in comes again");
    let with = |pin: &str| h.dial(client(pin, NEW, Some(&id))).and_then(|mut line| ask(&mut line, "GET", "/a.txt", &grant, &[], b"")).map(|a| a.0);
    until("the next one answers", || with(&next).is_ok_and(|code| code == 200));
    assert!(with(&first).is_err(), "the old one is gone");
    assert_eq!(h.away.window()["always"], json!(true));
}

/// Build 87: the switch for outside, one for each device. It gives no more than the place has at home, and its end counts at once.
#[test]
fn b87_the_switch_for_outside_is_for_one_device_and_never_more_than_at_home() {
    use crate::rules::{Level, Rules};
    let mut h = Home::new("outside");
    let (a, b) = (h.let_in(A), h.let_in(B));
    h.open();
    let go = |who: &(String, Id), method: &str, path: &str, more: &[(&str, &str)], body: &[u8]| h.outside(&who.1, method, path, &who.0, more, body).unwrap();
    let why = |a: &(u16, String, Vec<u8>)| a.1.lines().find_map(|l| l.strip_prefix("X-NX-Refusal: ").map(str::to_string)).unwrap_or_default();
    let level = |who| serde_json::from_slice::<Value>(&go(who, "GET", "/_nx/v1/caps", &[], b"").2).unwrap()["level"].as_str().unwrap().to_string();
    let set = |places: Level, outside: bool| h.phones.change_rules(A, &h.root, |r| { *r = Rules { outside, ..Rules::shared(places) }; Ok(()) }).unwrap();
    let put = |name: &str| fs::write(h.root.join(name), b"hello").unwrap();

    // Off, as at first.
    assert_eq!((level(&a), level(&b)), ("add".into(), "add".into()));
    assert_eq!(why(&go(&a, "DELETE", "/a.txt", &[], b"")), "away");
    // On for A: replace, rename and delete. B is as before.
    set(Level::All, true);
    assert_eq!((level(&a), level(&b)), ("all".into(), "add".into()));
    assert_eq!(go(&a, "PUT", "/a.txt", &[], b"new").0, 204);
    assert_eq!(go(&a, "MOVE", "/a.txt", &[("Destination", "/b.txt"), ("Overwrite", "F")], b"").0, 201);
    assert_eq!(why(&go(&b, "DELETE", "/b.txt", &[], b"")), "away");
    assert_eq!(go(&a, "DELETE", "/b.txt", &[], b"").0, 204);
    // The switch gives nothing that the place doesn't have at home. The words say then that it isn't because of outside.
    for (place, code) in [(Level::Look, 403), (Level::Add, 201)] {
        set(place, true);
        put("a.txt");
        assert_eq!(level(&a), place.word());
        assert_eq!(go(&a, "PUT", "/free.txt", &[], b"new").0, code);
        for (method, body) in [("DELETE", &b""[..]), ("PUT", b"new")] {
            let no = go(&a, method, "/a.txt", &[], body);
            assert_eq!((no.0, why(&no).as_str()), (403, "level"), "{method} {place:?}");
        }
        let _ = fs::remove_file(h.root.join("free.txt"));
    }
    // Looking only, and off: no more than looking.
    set(Level::Look, false);
    assert_eq!((level(&a), go(&a, "PUT", "/free.txt", &[], b"new").0), ("look".into(), 403));
    // Off again while a line is open: it holds for the next request on it.
    set(Level::All, true);
    let mut line = h.visit(&a.1).unwrap();
    assert_eq!(ask(&mut line, "PUT", "/a.txt", &a.0, &[], b"one").unwrap().0, 204);
    set(Level::All, false);
    assert_eq!(why(&ask(&mut line, "PUT", "/a.txt", &a.0, &[], b"two").unwrap()), "away");
    assert_eq!(fs::read(h.root.join("a.txt")).unwrap(), b"one");
}

/// Build 87: Away is turned off for a device and set up again, by the window and by the iPhone. What is there already is safe until somebody
/// turns the switch on again.
#[test]
fn b87_away_that_is_set_up_again_changes_nothing_that_is_there() {
    use crate::rules::{Level, Rules};
    let mut h = Home::new("again");
    let mut a = h.let_in(A);
    h.open();
    let go = |who: &(String, Id), method: &str, body: &[u8]| h.outside(&who.1, method, "/a.txt", &who.0, &[], body).unwrap().0;
    for by_the_iphone in [false, true] {
        h.phones.change_rules(A, &h.root, |r| { *r = Rules { outside: true, ..Rules::shared(Level::All) }; Ok(()) }).unwrap();
        assert_eq!(go(&a, "PUT", b"new"), 204);
        fs::write(h.root.join("a.txt"), b"hello").unwrap();
        if by_the_iphone {
            assert_eq!(h.step("DELETE", "/_nx/v1/away-key", &a.0, "", b"").0, 200);
        } else {
            h.phones.change_word("deny", A, "away").unwrap();
        }
        assert!(!h.gets_in(&a.1, &a.0));
        a = h.sets_up(A, a.0);
        assert!(h.gets_in(&a.1, &a.0));
        for (method, body) in [("PUT", &b"new"[..]), ("DELETE", b"")] { assert_eq!(go(&a, method, body), 403, "{method} {by_the_iphone}"); }
        assert_eq!(fs::read(h.root.join("a.txt")).unwrap(), b"hello");
    }
}

/// The port is taken by another program: nothing opens, and the reason is said.
#[test]
fn b86_a_port_that_is_taken_stays_closed() {
    let h = Home::new("taken");
    let other = TcpListener::bind("127.0.0.1:0").unwrap();
    h.away.set_port(other.local_addr().unwrap().port() as u64).unwrap();
    assert_eq!(h.away.open(12), Err(super::super::AwayError::PortTaken));
    assert_eq!(h.away.left(), 0);
}
