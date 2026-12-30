//! Build 84: the way a connection came to this PC, as a stored fact.
//!
//! It is decided once, when a connection arrives, and goes along with it. Nothing works it out from an address
//! later. The Companion's own cable part proves itself with a first line that holds a secret, made new at every
//! start, handed over inside the program and never saved or logged.
//! No network code lives here, so everything can be tested alone.

use std::io::{self, Read};
use std::time::{Duration, Instant};

use crate::crypto::constant_time_eq;

/// The way of a connection.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Road {
    /// Opened by the Companion's own cable part, for an iPhone on the USB cable.
    Cable,
    /// From another device in the network.
    #[default]
    Network,
    /// Everything else that starts on this PC.
    ThisPc,
    /// From outside the home network. No connection can get this way yet.
    #[allow(dead_code)]
    Away,
}

impl Road {
    /// The bytes never leave this PC and its cable, so a request may come without encryption.
    pub fn stays_on_this_pc(self) -> bool {
        matches!(self, Road::Cable | Road::ThisPc)
    }
}

/// The cable's first line is `NX-CABLE `, 64 hex digits in lower case and one line feed. Nothing else.
const CABLE_WORD: &[u8] = b"NX-CABLE ";
pub const CABLE_LINE_LEN: usize = CABLE_WORD.len() + 64 + 1;
/// How long the whole line may take.
pub const CABLE_LINE_TIME: Duration = Duration::from_secs(2);

/// The secret in the cable's first line, new at every start of the Companion. It has no `Debug` output on purpose.
#[derive(Clone)]
pub struct CableSecret([u8; 64]);

impl CableSecret {
    pub fn new() -> io::Result<Self> {
        let mut raw = [0u8; 32];
        crate::crypto::fill_random(&mut raw)?;
        let mut hex = [0u8; 64];
        for (i, byte) in raw.iter().enumerate() {
            hex[2 * i] = b"0123456789abcdef"[(byte >> 4) as usize];
            hex[2 * i + 1] = b"0123456789abcdef"[(byte & 15) as usize];
        }
        Ok(Self(hex))
    }

    /// The whole line, as the cable part sends it before the first byte of the iPhone.
    pub fn line(&self) -> [u8; CABLE_LINE_LEN] {
        let mut line = [b'\n'; CABLE_LINE_LEN];
        line[..CABLE_WORD.len()].copy_from_slice(CABLE_WORD);
        line[CABLE_WORD.len()..CABLE_LINE_LEN - 1].copy_from_slice(&self.0);
        line
    }
}

/// What a connection that starts on this PC begins with. The first byte decides.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Opening {
    /// The cable's line.
    CableLine,
    /// TLS or a plain request.
    Other,
}

impl Opening {
    /// No request and no TLS greeting begins with this byte.
    pub fn of(first: Option<u8>) -> Self {
        if first == Some(CABLE_WORD[0]) { Opening::CableLine } else { Opening::Other }
    }
}

/// Reads the cable's line byte by byte, so nothing behind it is swallowed: at most `CABLE_LINE_LEN` bytes and
/// `time` in all. `may_wait` tells the source how long the next byte may take. True only for exactly this secret;
/// a Companion that runs without the cable part has none, and then every such line is refused.
pub fn read_cable_line<S: Read>(
    source: &mut S,
    secret: Option<&CableSecret>,
    time: Duration,
    may_wait: impl Fn(&S, Duration) -> io::Result<()>,
) -> bool {
    let until = Instant::now() + time;
    let mut line = [0u8; CABLE_LINE_LEN];
    for at in 0..CABLE_LINE_LEN {
        let left = until.saturating_duration_since(Instant::now());
        if left.is_zero() || may_wait(source, left).is_err() {
            return false;
        }
        match source.read(&mut line[at..at + 1]) {
            Ok(1) => {}
            _ => return false,
        }
        // Too short is as wrong as another secret.
        if line[at] == b'\n' && at + 1 != CABLE_LINE_LEN {
            return false;
        }
    }
    secret.is_some_and(|s| constant_time_eq(&line, &s.line()))
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The line, how much of the rest is still there, and whether it was taken.
    fn read(bytes: &[u8], secret: Option<&CableSecret>) -> (bool, usize) {
        let mut source = bytes;
        let ok = read_cable_line(&mut source, secret, CABLE_LINE_TIME, |_, _| Ok(()));
        (ok, source.len())
    }

    #[test]
    fn b84_the_cables_line_has_exactly_one_form() {
        let secret = CableSecret::new().unwrap();
        let line = secret.line();
        assert_eq!(line.len(), 74);
        assert!(line.starts_with(b"NX-CABLE ") && line.ends_with(b"\n"));
        assert!(line[9..73].iter().all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(b)));
        assert!(CableSecret::new().unwrap().line() != line, "new at every start");

        // Right, with a request behind it: not one byte of the request is swallowed.
        let mut both = line.to_vec();
        both.extend_from_slice(b"GET / HTTP/1.1\r\n\r\n");
        assert_eq!(read(&both, Some(&secret)), (true, 18));
        // The same line where there is no cable part.
        assert!(!read(&line, None).0);
        // Another secret, capital letters, a carriage return, a space more, one digit too many or too few.
        assert!(!read(&CableSecret::new().unwrap().line(), Some(&secret)).0);
        let text = String::from_utf8(line.to_vec()).unwrap();
        let hex = text.trim_end().strip_prefix("NX-CABLE ").unwrap();
        let capital = CableSecret(*b"abcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcdefabcd");
        for wrong in [
            format!("NX-CABLE {}\n", String::from_utf8_lossy(&capital.0).to_uppercase()),
            format!("NX-CABLE {hex}\r\n"),
            format!("NX-CABLE  {hex}\n"),
            format!("NX-CABLE {hex}0\n"),
            format!("NX-CABLE {}\n", &hex[1..]),
            format!("nx-cable {hex}\n"),
            format!("NX-CABLE {hex} "),
            "NOTIFY / HTTP/1.1\r\nHost: x\r\n\r\n".to_string(),
            "N".to_string(),
            String::new(),
        ] {
            assert!(!read(wrong.as_bytes(), Some(&secret)).0, "{wrong:?}");
            assert!(!read(wrong.as_bytes(), Some(&capital)).0, "{wrong:?}");
        }
        // Too long: the 74th byte isn't the line feed, and no more than 74 are read.
        let long = format!("NX-CABLE {hex}{hex}\n");
        assert_eq!(read(long.as_bytes(), Some(&secret)), (false, long.len() - 74));
        // Cut anywhere in the middle.
        for cut in 0..line.len() {
            assert_eq!(read(&line[..cut], Some(&secret)), (false, 0), "cut after {cut}");
        }
    }

    /// Two seconds count for the whole line, not for each byte, so nobody can keep a connection by sending slowly.
    #[test]
    fn b84_a_slow_line_ends_after_its_time() {
        struct Slow([u8; CABLE_LINE_LEN], usize);
        impl Read for Slow {
            fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
                std::thread::sleep(Duration::from_millis(5));
                self.1 += 1;
                buf[0] = self.0[self.1 - 1];
                Ok(1)
            }
        }
        let secret = CableSecret::new().unwrap();
        let mut slow = Slow(secret.line(), 0);
        let begun = Instant::now();
        assert!(!read_cable_line(&mut slow, Some(&secret), Duration::from_millis(60), |_, left| {
            assert!(left <= Duration::from_millis(60));
            Ok(())
        }));
        assert!(begun.elapsed() < Duration::from_millis(300) && slow.1 < CABLE_LINE_LEN);
        let mut in_time = Slow(secret.line(), 0);
        assert!(read_cable_line(&mut in_time, Some(&secret), Duration::from_secs(30), |_, _| Ok(())));
    }

    #[test]
    fn b84_the_first_byte_decides() {
        assert_eq!(Opening::of(Some(b'N')), Opening::CableLine);
        assert_eq!(Opening::of(Some(0x16)), Opening::Other, "TLS");
        for method in ["OPTIONS", "PROPFIND", "GET", "HEAD", "PUT", "MKCOL", "DELETE", "MOVE", "COPY", "POST"] {
            assert_eq!(Opening::of(method.bytes().next()), Opening::Other, "{method}");
        }
        assert_eq!(Opening::of(None), Opening::Other);
    }
}
