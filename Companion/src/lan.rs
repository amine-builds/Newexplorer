//! Build 85: this PC's address in its network, for the QR code, the window and the start text. Until then it was looked up
//! once, when the Companion started. After a change of the Wi-Fi it was the old one, and before the first Wi-Fi it was 127.0.0.1.
use std::net::{IpAddr, SocketAddr, UdpSocket};
use std::sync::Arc;

#[derive(Clone)]
pub struct LanAddress {
    https: bool,
    bound: SocketAddr,
    /// This PC's address in the network now. None: it isn't in one.
    look: Arc<dyn Fn() -> Option<IpAddr> + Send + Sync>,
}

impl LanAddress {
    /// `bound` is what the Wi-Fi server listens on.
    pub fn new(bound: SocketAddr, https: bool) -> Self {
        Self::looking(bound, https, now_in_network)
    }

    pub fn looking(bound: SocketAddr, https: bool, look: impl Fn() -> Option<IpAddr> + Send + Sync + 'static) -> Self {
        LanAddress { https, bound, look: Arc::new(look) }
    }

    /// Made new each time it is asked for. None while this PC is in no network.
    pub fn url(&self) -> Option<String> {
        let ip = if self.bound.ip().is_unspecified() { (self.look)()? } else { self.bound.ip() };
        Some(format!("{}://{}", if self.https { "https" } else { "http" }, SocketAddr::new(ip, self.bound.port())))
    }

    /// Without HTTPS the server listens for this PC alone, so there is no Wi-Fi to share.
    pub fn only_this_pc(&self) -> bool {
        !self.https && self.bound.ip().is_loopback()
    }
}

/// Asks the system which of this PC's addresses a packet to another network would leave from. Nothing is sent.
pub(crate) fn now_in_network() -> Option<IpAddr> {
    let sock = UdpSocket::bind("0.0.0.0:0").ok()?;
    sock.connect("192.0.2.1:80").ok()?;
    usable(sock.local_addr().ok()?.ip())
}

/// No address that another device can't reach. 169.254 is what Windows takes until the network gives it one.
fn usable(ip: IpAddr) -> Option<IpAddr> {
    match ip {
        IpAddr::V4(v4) if !v4.is_loopback() && !v4.is_unspecified() && !v4.is_link_local() => Some(ip),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    #[test]
    fn b85_the_address_is_looked_up_each_time_it_is_shown() {
        let now: Arc<Mutex<Option<IpAddr>>> = Default::default();
        let seen = now.clone();
        let lan = LanAddress::looking("0.0.0.0:8443".parse().unwrap(), true, move || *seen.lock().unwrap());
        assert_eq!(lan.url(), None, "started before there is a network: no 127.0.0.1");
        *now.lock().unwrap() = Some("192.0.2.10".parse().unwrap());
        assert_eq!(lan.url().as_deref(), Some("https://192.0.2.10:8443"));
        *now.lock().unwrap() = Some("198.51.100.7".parse().unwrap());
        assert_eq!(lan.url().as_deref(), Some("https://198.51.100.7:8443"), "after a change of the Wi-Fi");
        *now.lock().unwrap() = None;
        assert_eq!(lan.url(), None);
    }

    #[test]
    fn b85_a_chosen_address_stays_and_only_a_server_without_https_is_for_this_pc_alone() {
        let nobody = || -> Option<IpAddr> { panic!("a chosen address is not looked up") };
        let at = |bound: &str, https| LanAddress::looking(bound.parse().unwrap(), https, nobody);
        assert_eq!(at("192.0.2.10:8443", true).url().as_deref(), Some("https://192.0.2.10:8443"));
        assert_eq!(at("[2001:db8::1]:8443", true).url().as_deref(), Some("https://[2001:db8::1]:8443"));
        assert_eq!(at("127.0.0.1:8088", false).url().as_deref(), Some("http://127.0.0.1:8088"));
        assert!(at("127.0.0.1:8088", false).only_this_pc());
        assert!(!at("0.0.0.0:8443", true).only_this_pc());
        assert!(!at("127.0.0.1:8443", true).only_this_pc());
    }

    #[test]
    fn b85_an_address_that_nobody_else_can_reach_is_none() {
        for ip in ["127.0.0.1", "0.0.0.0", "169.254.12.7", "::1", "fe80::1"] { assert_eq!(usable(ip.parse().unwrap()), None, "{ip}"); }
        for ip in ["192.168.1.20", "10.0.0.5", "172.20.10.2", "100.64.0.1"] { assert_eq!(usable(ip.parse().unwrap()), ip.parse().ok(), "{ip}"); }
    }
}
