//! Build 86: a name at Dynu that always leads to this PC. Only while Away is open, and only over HTTPS: when it opens, after a
//! change of the network, and every 10 minutes. Dynu takes the address that the call comes from, so none is sent.
//! What it answers: dynu.com/DynamicDNS/IP-Update-Protocol
use std::net::Ipv4Addr;

const EVERY_MS: u64 = 10 * 60 * 1000;

/// SHA-256 of the update password. Dynu takes it in place of the password, so the password itself is kept nowhere.
pub fn hash(password: &str) -> String {
    let mut h = crate::crypto::Sha256::new();
    h.update(password.as_bytes());
    h.finalize_hex()
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Said {
    Good,
    BadLogin,
    NoSuchName,
    /// It takes nothing more for this name or from this line.
    Blocked,
    /// "Come back later": not before 10 minutes, whatever happens.
    Later,
    NoAnswer,
}

impl Said {
    pub fn word(self) -> &'static str {
        match self {
            Said::Good => "good",
            Said::BadLogin => "bad_login",
            Said::NoSuchName => "no_such_name",
            Said::Blocked => "blocked",
            Said::Later => "later",
            Said::NoAnswer => "no_answer",
        }
    }

    /// The same question would get the same answer, so it isn't asked again until something is typed anew.
    fn is_final(self) -> bool { matches!(self, Said::BadLogin | Said::NoSuchName | Said::Blocked) }
}

pub fn read(answer: &str) -> Said {
    match answer.split_whitespace().next().unwrap_or("") {
        "good" | "nochg" => Said::Good,
        "badauth" => Said::BadLogin,
        "nohost" | "notfqdn" | "numhost" | "unknown" => Said::NoSuchName,
        "abuse" | "!donator" => Said::Blocked,
        // "911", "dnserr", "servererror", and everything else.
        _ => Said::Later,
    }
}

/// When Dynu is asked next, and what it said last.
#[derive(Debug, Default)]
pub struct Plan {
    home: Option<Ipv4Addr>,
    last: Option<Said>,
    /// On the running clock. None: at once.
    next_ms: Option<u64>,
    /// Goes up with each question and each change, so a late answer is known as one.
    number: u64,
}

impl Plan {
    /// For a name that was just typed: at once.
    pub fn new(home: Option<Ipv4Addr>) -> Plan {
        static NUMBER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(1);
        Plan { home, number: NUMBER.fetch_add(1, std::sync::atomic::Ordering::Relaxed), ..Default::default() }
    }

    /// Away was opened with the same name as before: at once. But what Dynu has said about waiting still counts, and the same question
    /// isn't asked again after a final no.
    pub fn opened(&self, home: Option<Ipv4Addr>) -> Plan {
        match self.last {
            Some(Said::Later) => Plan { last: self.last, next_ms: self.next_ms, ..Plan::new(home) },
            Some(said) if said.is_final() => Plan { last: self.last, ..Plan::new(home) },
            _ => Plan::new(home),
        }
    }

    /// Milliseconds until the next question. None: there is none, because this PC is in no network, or the last answer was final.
    pub fn due(&self, now: u64) -> Option<u64> {
        if self.home.is_none() || self.last.is_some_and(Said::is_final) { return None; }
        Some(self.next_ms.map_or(0, |t| t.saturating_sub(now)))
    }

    pub fn number(&self) -> u64 { self.number }

    /// Notes an answer. False: the question belonged to an earlier plan.
    pub fn said(&mut self, number: u64, said: Said, now: u64) -> bool {
        if number != self.number { return false; }
        self.last = Some(said);
        self.next_ms = Some(now + EVERY_MS);
        true
    }

    /// The network of this PC now. True when Dynu is asked at once because of it. After "come back later" it waits its 10
    /// minutes all the same.
    pub fn network(&mut self, home: Option<Ipv4Addr>) -> bool {
        if home == self.home { return false; }
        self.home = home;
        if home.is_none() || !matches!(self.last, None | Some(Said::Good | Said::NoAnswer)) { return false; }
        self.next_ms = None;
        true
    }

    /// For the card: "asking" until the first answer.
    pub fn word(&self) -> &'static str { self.last.map_or("asking", Said::word) }
}

pub const HOST: &str = "api.dynu.com";

/// What is asked. `myipv6=no`: the way in is for IPv4 alone, so no other address may stand under the name.
pub fn question(name: &str, password_hash: &str) -> String {
    format!("/nic/update?hostname={name}&myipv6=no&password={password_hash}")
}

/// One question. None: no answer, or not a safe one.
#[cfg(windows)]
pub fn ask(name: &str, password_hash: &str) -> Option<String> {
    https::get(HOST, 443, &question(name, password_hash))
}

#[cfg(not(windows))]
pub fn ask(name: &str, password_hash: &str) -> Option<String> {
    let _ = (HOST, question(name, password_hash));
    None
}

/// Windows' own HTTPS, with the certificates that Windows trusts. No library of ours, and nothing that lets a wrong
/// certificate pass.
#[cfg(windows)]
mod https {
    use std::ffi::c_void;
    use std::net::{IpAddr, ToSocketAddrs};
    use windows::core::{w, HSTRING, PCWSTR};
    use windows::Win32::Networking::WinHttp::*;

    const WAIT_MS: i32 = 10_000;
    const LONGEST: usize = 1024;

    struct Handle(*mut c_void);

    impl Handle {
        fn of(raw: *mut c_void) -> Option<Handle> { (!raw.is_null()).then_some(Handle(raw)) }
        fn number(&self, option: u32, value: u32) -> bool {
            unsafe { WinHttpSetOption(Some(self.0), option, Some(&value.to_ne_bytes())) }.is_ok()
        }
    }

    impl Drop for Handle {
        fn drop(&mut self) { let _ = unsafe { WinHttpCloseHandle(self.0) }; }
    }

    pub fn get(host: &str, port: u16, path: &str) -> Option<String> {
        // Dynu notes the address that the call comes from. Over IPv6 it would be the wrong one, so the call goes to one of
        // Dynu's IPv4 addresses. The name stays the one that the certificate has to carry.
        let ip = (host, port).to_socket_addrs().ok()?.map(|a| a.ip()).find(IpAddr::is_ipv4)?;
        unsafe {
            // No proxy: Dynu would note the proxy's address.
            let session = Handle::of(WinHttpOpen(w!("NewExplorer Companion"), WINHTTP_ACCESS_TYPE_NO_PROXY, PCWSTR::null(), PCWSTR::null(), 0))?;
            WinHttpSetTimeouts(session.0, WAIT_MS, WAIT_MS, WAIT_MS, WAIT_MS).ok()?;
            // Windows 10 before 20H1 doesn't know TLS 1.3.
            if !session.number(WINHTTP_OPTION_SECURE_PROTOCOLS, WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_2 | WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_3)
                && !session.number(WINHTTP_OPTION_SECURE_PROTOCOLS, WINHTTP_FLAG_SECURE_PROTOCOL_TLS1_2) { return None; }
            let connection = Handle::of(WinHttpConnect(session.0, &HSTRING::from(host), port, 0))?;
            let request = Handle::of(WinHttpOpenRequest(connection.0, w!("GET"), &HSTRING::from(path), PCWSTR::null(), PCWSTR::null(), std::ptr::null(), WINHTTP_FLAG_SECURE))?;
            if !request.number(WINHTTP_OPTION_REDIRECT_POLICY, WINHTTP_OPTION_REDIRECT_POLICY_NEVER)
                || !request.number(WINHTTP_OPTION_DISABLE_FEATURE, WINHTTP_DISABLE_COOKIES | WINHTTP_DISABLE_AUTHENTICATION) { return None; }
            // Windows 10 before 21H1 doesn't have this one and chooses by itself.
            let wide: Vec<u8> = ip.to_string().encode_utf16().chain([0]).flat_map(u16::to_ne_bytes).collect();
            let _ = WinHttpSetOption(Some(request.0), WINHTTP_OPTION_RESOLUTION_HOSTNAME, Some(&wide));
            WinHttpSendRequest(request.0, None, None, 0, 0, 0).ok()?;
            WinHttpReceiveResponse(request.0, std::ptr::null_mut()).ok()?;
            let (mut body, mut part) = (Vec::new(), [0u8; 256]);
            while body.len() < LONGEST {
                let mut n = 0;
                WinHttpReadData(request.0, part.as_mut_ptr().cast(), part.len() as u32, &mut n).ok()?;
                if n == 0 { break; }
                body.extend_from_slice(&part[..n as usize]);
            }
            Some(String::from_utf8_lossy(&body).into_owned())
        }
    }

    /// A server with a certificate that Windows doesn't trust gets no question, so it never sees the password's hash.
    #[test]
    fn b86_a_server_with_a_wrong_certificate_gets_nothing() {
        use std::io::Read;
        use std::sync::Arc;
        let made = rcgen::generate_simple_self_signed(vec!["localhost".to_string()]).unwrap();
        let key = rustls::pki_types::PrivateKeyDer::try_from(made.key_pair.serialize_der()).unwrap();
        #[allow(deprecated)]
        let provider = Arc::new(rustls::crypto::ring::default_provider());
        let config = Arc::new(rustls::ServerConfig::builder_with_provider(provider)
            .with_safe_default_protocol_versions().unwrap().with_no_client_auth().with_single_cert(vec![made.cert.der().clone()], key).unwrap());
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let heard = std::thread::spawn(move || {
            let (socket, _) = listener.accept().unwrap();
            let mut tls = rustls::StreamOwned::new(rustls::ServerConnection::new(config).unwrap(), socket);
            let mut got = [0u8; 64];
            tls.read(&mut got).unwrap_or(0)
        });
        assert_eq!(get("localhost", port, "/nic/update?password=secret"), None);
        assert_eq!(heard.join().unwrap(), 0, "it heard something");
    }
}
