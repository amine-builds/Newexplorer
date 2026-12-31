//! Build 86: what Away asks this PC, and Windows, for.
use std::net::{IpAddr, Ipv4Addr, UdpSocket};

use super::World;
use crate::trust::Protector;

pub struct ThisPc;

impl World for ThisPc {
    fn running_ms(&self) -> u64 { clock::running_ms() }

    fn date(&self) -> u64 {
        std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_secs())
    }

    fn day(&self) -> u32 { clock::day(self.date()) }

    fn home(&self) -> Option<Ipv4Addr> {
        match crate::lan::now_in_network() { Some(IpAddr::V4(ip)) => Some(ip), _ => None }
    }

    /// A socket can only be bound to an address that this PC has. Nothing is sent, and nobody listens on it.
    fn has(&self, ip: Ipv4Addr) -> bool { UdpSocket::bind((ip, 0)).is_ok() }

    fn router(&self) -> Option<Ipv4Addr> { clock::router().filter(|ip| !ip.is_unspecified() && super::shared(*ip)) }

    fn plugged(&self) -> bool { crate::device::power().is_none_or(|p| p.plugged) }

    fn ask_dynu(&self, name: &str, password_hash: &str) -> Option<String> { super::dynu::ask(name, password_hash) }

    #[cfg(any(windows, not(test)))]
    fn protector(&self) -> &dyn Protector { &crate::trust::SystemProtector }

    /// Off Windows there is no protection, so there Away can't be opened. The tests have a stand-in.
    #[cfg(all(test, not(windows)))]
    fn protector(&self) -> &dyn Protector { &super::tests::Hidden(false) }
}

#[cfg(windows)]
mod clock {
    use std::net::Ipv4Addr;

    /// Since Windows started, with the time that the PC slept. So its end comes as early as it was said, also after a night.
    pub fn running_ms() -> u64 {
        #[link(name = "kernel32")]
        extern "system" { fn GetTickCount64() -> u64; }
        unsafe { GetTickCount64() }
    }

    pub fn day(_date: u64) -> u32 {
        #[link(name = "kernel32")]
        extern "system" { fn GetLocalTime(t: *mut [u16; 8]); }
        // Year, month, day of the week, day, and the time.
        let mut t = [0u16; 8];
        unsafe { GetLocalTime(&mut t) };
        t[0] as u32 * 10_000 + t[1] as u32 * 100 + t[3] as u32
    }

    /// The next stop on the way out of the home network.
    pub fn router() -> Option<Ipv4Addr> {
        #[link(name = "iphlpapi")]
        extern "system" { fn GetBestRoute(to: u32, from: u32, row: *mut [u32; 14]) -> u32; }
        let mut row = [0u32; 14];
        let found = unsafe { GetBestRoute(u32::from_ne_bytes([192, 0, 2, 1]), 0, &mut row) } == 0;
        found.then(|| Ipv4Addr::from(row[3].to_ne_bytes()))
    }
}

#[cfg(not(windows))]
mod clock {
    use std::net::Ipv4Addr;
    use std::sync::OnceLock;
    use std::time::Instant;

    pub fn running_ms() -> u64 {
        static START: OnceLock<Instant> = OnceLock::new();
        START.get_or_init(Instant::now).elapsed().as_millis() as u64
    }

    pub fn day(date: u64) -> u32 { (date / 86_400) as u32 }

    pub fn router() -> Option<Ipv4Addr> { None }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn b86_this_pc_answers() {
        let pc = ThisPc;
        let (a, day) = (pc.running_ms(), pc.day());
        std::thread::sleep(std::time::Duration::from_millis(60));
        assert!(pc.running_ms() > a);
        assert!(pc.date() > 1_700_000_000);
        assert!(day > 0);
        assert!(pc.has(Ipv4Addr::LOCALHOST), "every PC has it");
        assert!(!pc.has(Ipv4Addr::new(203, 0, 113, 7)), "nobody has this one");
        if let Some(home) = pc.home() { assert!(pc.has(home)); }
        // Whatever this PC is connected to: asking does no harm.
        let _ = (pc.router(), pc.plugged());
    }
}
