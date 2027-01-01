//! Build 84: the way a connection came to this PC, as a stored fact, and the one check of what may be asked.
//!
//! The way is decided once, when a connection arrives, and goes along with it. Nothing works it out from an address
//! later. The Companion's own cable part proves itself with a first line that holds a secret, made new at every
//! start, handed over inside the program and never saved or logged.
//! No network code lives here, so everything can be tested alone.

use std::io::{self, Read};
use std::time::{Duration, Instant};

use crate::crypto::constant_time_eq;
use crate::rules::Level;
use crate::trust::Word;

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
    /// From outside the home network, through the door (`away/door.rs`).
    Away,
}

impl Road {
    /// As `GET /_nx/v1/caps` tells it.
    pub fn word(self) -> &'static str {
        match self {
            Road::Cable => "cable",
            Road::Network => "network",
            Road::ThisPc => "this_pc",
            Road::Away => "away",
        }
    }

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

/// Who sends a request, as `authorize` has found out.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Access {
    /// No password set, or a user name and password from the command line.
    Open,
    /// The shared password while "Allow other WebDAV apps (shared password)" is on.
    Shared,
    /// A paired iPhone's own grant.
    Grant,
    /// An iPhone on the cable that isn't paired, while the Companion window is unlocked with its PIN.
    CableSession,
    /// The shared password while that switch is off.
    PairingOnly,
}

/// The requests of one row of the table.
enum At {
    /// The shared files: every path outside `/_nx/v1/`.
    Files,
    /// Exactly this name under `/_nx/v1/`.
    Is(&'static str),
    /// This name and one more part, `copy/{id}`.
    OneUnder(&'static str),
    /// This name, one more part and this ending, `upload/{id}/status`.
    Between(&'static str, &'static str),
}

/// Who may send them.
enum Who {
    /// Everybody who got through `authorize`, also with "pairing only".
    Everybody,
    /// Everybody but "pairing only".
    Share,
    /// Neither "pairing only" nor the shared password.
    NoSharedPassword,
    /// As `Share`, and only over the cable.
    CableOnly,
    /// Build 85: a paired iPhone's own grant, nobody else.
    Paired,
    /// Build 85: as `Paired`, and only with this word.
    With(Word),
}

struct Row {
    methods: &'static [&'static str],
    at: At,
    who: Who,
    /// The word that opens the row for a paired iPhone from outside the home network. None: closed there.
    away: Option<Word>,
    /// Build 87: what the place of the request has to let through at least (`rules.rs`). Nothing: the row has to do with no folder. Where
    /// it depends on the request whether more is needed, `server.rs` asks again right before the change.
    needs: Level,
}

const fn row(methods: &'static [&'static str], at: At, who: Who, needs: Level) -> Row {
    Row { methods, at, who, away: None, needs }
}

/// Build 86: a row that is open from outside too, for an iPhone with the word `away`. Only what looks and copies is. What such a request
/// may do to files that are there already stands in `server.rs` (`only_looks_and_copies`).
const fn both(methods: &'static [&'static str], at: At, who: Who, needs: Level) -> Row {
    Row { methods, at, who, away: Some(Word::Away), needs }
}

pub const API: &str = "/_nx/v1/";

/// Every request that this Companion serves. What isn't here never reaches the code behind the check.
const TABLE: &[Row] = &[
    both(&["OPTIONS"], At::Files, Who::Everybody, Level::Nothing),
    both(&["GET"], At::Is("caps"), Who::Everybody, Level::Nothing),
    row(&["POST"], At::Is("phone-key"), Who::Everybody, Level::Nothing),
    row(&["GET", "POST"], At::Is("pairing"), Who::Everybody, Level::Nothing),
    row(&["POST"], At::Is("pairing/revoke"), Who::Everybody, Level::Nothing),
    row(&["POST"], At::Is("phone-tunnel"), Who::Everybody, Level::Nothing),
    both(&["PROPFIND", "GET", "HEAD"], At::Files, Who::Share, Level::Look),
    // Replace needs everything, and so do DELETE and MOVE, but for the app's own unfinished files: asked again in `server.rs`.
    both(&["PUT", "MKCOL", "DELETE", "MOVE"], At::Files, Who::Share, Level::Add),
    row(&["COPY"], At::Files, Who::Share, Level::Add),
    both(&["GET"], At::Is("list"), Who::Share, Level::Look),
    both(&["GET"], At::Is("stat"), Who::Share, Level::Look),
    both(&["GET"], At::Is("measure"), Who::Share, Level::Look),
    both(&["GET"], At::Is("search"), Who::Share, Level::Look),
    both(&["GET"], At::Is("thumb"), Who::Share, Level::Look),
    both(&["GET"], At::Is("preview"), Who::Share, Level::Look),
    row(&["GET"], At::Is("diagnostics"), Who::Share, Level::Nothing),
    both(&["POST"], At::Is("transfer/status"), Who::Share, Level::Nothing),
    both(&["POST"], At::Is("upload/init"), Who::Share, Level::Add),
    both(&["GET"], At::Between("upload/", "/status"), Who::Share, Level::Nothing),
    both(&["POST"], At::Between("upload/", "/commit"), Who::Share, Level::Add),
    both(&["PUT"], At::OneUnder("upload/"), Who::Share, Level::Add),
    // Stopping its own upload takes only its own unfinished file away.
    both(&["DELETE"], At::OneUnder("upload/"), Who::Share, Level::Nothing),
    both(&["POST"], At::Is("copy"), Who::Share, Level::Add),
    both(&["GET", "DELETE"], At::OneUnder("copy/"), Who::Share, Level::Nothing),
    row(&["POST"], At::Is("diagnostics/report"), Who::NoSharedPassword, Level::Nothing),
    row(&["POST"], At::Is("companion/update"), Who::CableOnly, Level::Nothing),
    both(&["GET"], At::Is("device"), Who::Paired, Level::Nothing),
    row(&["POST"], At::Is("clipboard"), Who::With(Word::Clipboard), Level::Nothing),
    // Build 86: how an iPhone gets its key for the way in from outside. Never from outside itself.
    row(&["GET", "POST", "DELETE"], At::Is("away-key"), Who::Paired, Level::Nothing),
    row(&["POST"], At::Is("away-key/done"), Who::Paired, Level::Nothing),
];

impl Row {
    fn takes(&self, method: &str, path: &str) -> bool {
        let sub = path.strip_prefix(API);
        self.methods.contains(&method)
            && match (&self.at, sub) {
                (At::Files, sub) => sub.is_none(),
                (_, None) => false,
                (At::Is(name), Some(sub)) => sub == *name,
                (At::OneUnder(name), Some(sub)) => sub.strip_prefix(name).is_some_and(|rest| !rest.contains('/')),
                (At::Between(name, end), Some(sub)) => sub.strip_prefix(name).and_then(|rest| rest.strip_suffix(end)).is_some_and(|id| !id.contains('/')),
            }
    }
}

/// The answer of the one check.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verdict {
    Yes,
    /// Build 87: only the place of the request doesn't let it through.
    NotInThisPlace,
    No,
}

/// The one check: may a request with this method and path be served, when it comes on this way from this sender, whose iPhone has these
/// words, in a place with this level? It changes nothing. A request without a row is refused on every way.
pub fn may(road: Road, access: Access, words: &[Word], level: Level, method: &str, path: &str) -> Verdict {
    match TABLE.iter().find(|row| row.takes(method, path)) {
        Some(row) if row.opens(road, access, words) => if level >= row.needs { Verdict::Yes } else { Verdict::NotInThisPlace },
        _ => Verdict::No,
    }
}

impl Row {
    /// For this sender on this way, whatever the place says.
    fn opens(&self, road: Road, access: Access, words: &[Word]) -> bool {
        if road == Road::Away {
            return access == Access::Grant && self.away.is_some_and(|word| words.contains(&word));
        }
        match self.who {
            Who::Everybody => true,
            Who::Share => access != Access::PairingOnly,
            Who::NoSharedPassword => !matches!(access, Access::PairingOnly | Access::Shared),
            Who::CableOnly => access != Access::PairingOnly && road == Road::Cable,
            Who::Paired => access == Access::Grant,
            Who::With(word) => access == Access::Grant && words.contains(&word),
        }
    }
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

    const ROADS: [Road; 4] = [Road::Cable, Road::Network, Road::ThisPc, Road::Away];
    const SENDERS: [Access; 5] = [Access::Open, Access::Shared, Access::Grant, Access::CableSession, Access::PairingOnly];
    const WORDS: [&[Word]; 4] = [&[], &[Word::Clipboard], &[Word::Away], &[Word::Clipboard, Word::Away]];

    /// Every request that exists, on every way, from every sender, with every word. The expected answers stand here
    /// once more, written down apart from the table in the code.
    #[test]
    fn b84_one_check_for_every_way_sender_word_and_request() {
        const EVERYBODY: &[(&str, &str)] = &[
            ("POST", "/_nx/v1/phone-key"),
            ("GET", "/_nx/v1/pairing"), ("POST", "/_nx/v1/pairing"), ("POST", "/_nx/v1/pairing/revoke"), ("POST", "/_nx/v1/phone-tunnel"),
        ];
        const SHARE: &[(&str, &str)] = &[
            ("PROPFIND", "/"), ("GET", "/a.txt"), ("HEAD", "/a.txt"), ("PUT", "/a.txt"), ("MKCOL", "/new"), ("DELETE", "/a.txt"),
            ("MOVE", "/a.txt"), ("GET", "/_nx/v2/list"), ("GET", "/_nx/v1"),
            ("GET", "/_nx/v1/list"), ("GET", "/_nx/v1/stat"), ("GET", "/_nx/v1/measure"), ("GET", "/_nx/v1/search"),
            ("GET", "/_nx/v1/thumb"), ("GET", "/_nx/v1/preview"),
            ("POST", "/_nx/v1/transfer/status"), ("POST", "/_nx/v1/upload/init"),
            ("GET", "/_nx/v1/upload/0123/status"), ("POST", "/_nx/v1/upload/0123/commit"), ("PUT", "/_nx/v1/upload/0123"),
            ("DELETE", "/_nx/v1/upload/0123"), ("POST", "/_nx/v1/copy"), ("GET", "/_nx/v1/copy/0123"), ("DELETE", "/_nx/v1/copy/0123"),
        ];
        /// Build 86: as `SHARE` at home, closed from outside.
        const HOME: &[(&str, &str)] = &[("COPY", "/a.txt"), ("GET", "/_nx/v1/diagnostics")];
        /// Build 86: open from outside too, with the word.
        const ANYWHERE: &[(&str, &str)] = &[("OPTIONS", "/"), ("OPTIONS", "/folder/file.txt"), ("GET", "/_nx/v1/caps")];
        const KEY: &[(&str, &str)] = &[("POST", "/_nx/v1/away-key"), ("GET", "/_nx/v1/away-key"), ("DELETE", "/_nx/v1/away-key"), ("POST", "/_nx/v1/away-key/done")];
        const REPORT: (&str, &str) = ("POST", "/_nx/v1/diagnostics/report");
        const UPDATE: (&str, &str) = ("POST", "/_nx/v1/companion/update");
        const DEVICE: (&str, &str) = ("GET", "/_nx/v1/device");
        const CLIPBOARD: (&str, &str) = ("POST", "/_nx/v1/clipboard");
        for road in ROADS {
            for access in SENDERS {
                for words in WORDS {
                    let asks = |(method, path): (&str, &str)| may(road, access, words, Level::All, method, path) == Verdict::Yes;
                    let home = road != Road::Away;
                    let share = home && access != Access::PairingOnly;
                    // From outside only a paired iPhone's own grant, and only with the word `away`.
                    let outside = !home && access == Access::Grant && words.contains(&Word::Away);
                    for (requests, open) in [(EVERYBODY, home), (ANYWHERE, home || outside), (SHARE, share || outside), (HOME, share),
                                             (KEY, home && access == Access::Grant)] {
                        for r in requests { assert_eq!(asks(*r), open, "{r:?} {road:?} {access:?} {words:?}"); }
                    }
                    assert_eq!(asks(REPORT), share && access != Access::Shared, "{road:?} {access:?}");
                    assert_eq!(asks(UPDATE), share && road == Road::Cable, "{road:?} {access:?}");
                    // Build 85: the PC's details for a paired iPhone, the clipboard for one that has the word too.
                    let paired = home && access == Access::Grant;
                    assert_eq!(asks(DEVICE), paired || outside, "{road:?} {access:?} {words:?}");
                    assert_eq!(asks(CLIPBOARD), paired && words.contains(&Word::Clipboard), "{road:?} {access:?} {words:?}");
                }
            }
        }
    }

    /// Build 87: every request that a folder lets through, with each level, on every way. What has to do with no folder goes without one.
    #[test]
    fn b87_every_request_with_every_level() {
        const LOOK: &[(&str, &str)] = &[("PROPFIND", "/"), ("GET", "/a.txt"), ("HEAD", "/a.txt"), ("GET", "/_nx/v1/list"), ("GET", "/_nx/v1/stat"),
            ("GET", "/_nx/v1/measure"), ("GET", "/_nx/v1/search"), ("GET", "/_nx/v1/thumb"), ("GET", "/_nx/v1/preview")];
        const ADD: &[(&str, &str)] = &[("PUT", "/a.txt"), ("MKCOL", "/new"), ("DELETE", "/a.txt"), ("MOVE", "/a.txt"), ("COPY", "/a.txt"),
            ("POST", "/_nx/v1/upload/init"), ("PUT", "/_nx/v1/upload/0123"), ("POST", "/_nx/v1/upload/0123/commit"), ("POST", "/_nx/v1/copy")];
        const NONE: &[(&str, &str)] = &[("OPTIONS", "/"), ("GET", "/_nx/v1/caps"), ("GET", "/_nx/v1/device"), ("POST", "/_nx/v1/transfer/status"),
            ("GET", "/_nx/v1/upload/0123/status"), ("DELETE", "/_nx/v1/upload/0123"), ("GET", "/_nx/v1/copy/0123"), ("DELETE", "/_nx/v1/copy/0123"),
            ("POST", "/_nx/v1/pairing"), ("POST", "/_nx/v1/phone-key"), ("POST", "/_nx/v1/phone-tunnel"), ("POST", "/_nx/v1/pairing/revoke"),
            ("POST", "/_nx/v1/away-key"), ("POST", "/_nx/v1/away-key/done"), ("GET", "/_nx/v1/diagnostics"), ("POST", "/_nx/v1/diagnostics/report"),
            ("POST", "/_nx/v1/companion/update"), ("POST", "/_nx/v1/clipboard")];
        let words = [Word::Clipboard, Word::Away];
        for road in ROADS {
            for level in [Level::Nothing, Level::Look, Level::Add, Level::All] {
                for (requests, needs) in [(LOOK, Level::Look), (ADD, Level::Add), (NONE, Level::Nothing)] {
                    for (method, path) in requests {
                        let open = may(road, Access::Grant, &words, Level::All, method, path);
                        assert_ne!(open, Verdict::NotInThisPlace);
                        let now = may(road, Access::Grant, &words, level, method, path);
                        let expected = if open == Verdict::Yes && level < needs { Verdict::NotInThisPlace } else { open };
                        assert_eq!(now, expected, "{method} {path} {road:?} {level:?}");
                        // Who isn't let through at all doesn't hear of a place.
                        assert_eq!(may(Road::Away, Access::Shared, &words, level, method, path), Verdict::No);
                    }
                }
            }
        }
        // Each row of the table stands in one of the three lists with one of its requests.
        for r in TABLE {
            let here = [(LOOK, Level::Look), (ADD, Level::Add), (NONE, Level::Nothing)];
            assert!(here.iter().any(|(all, needs)| *needs == r.needs && all.iter().any(|(m, p)| r.takes(m, p))), "a row without a request here: {:?}", r.methods);
        }
    }

    #[test]
    fn b84_a_request_without_a_row_is_refused_on_every_way() {
        for (method, path) in [
            ("GET", "/_nx/v1/"), ("GET", "/_nx/v1/unknown"), ("GET", "/_nx/v1/clipboard"), ("DELETE", "/_nx/v1/clipboard"), ("POST", "/_nx/v1/device"), ("GET", "/_nx/v1/device/more"), ("GET", "/_nx/v1/Caps"), ("GET", "/_nx/v1/caps/"),
            ("HEAD", "/_nx/v1/caps"), ("OPTIONS", "/_nx/v1/caps"), ("PUT", "/_nx/v1/caps"), ("POST", "/_nx/v1/list"),
            ("GET", "/_nx/v1/phone-key"), ("GET", "/_nx/v1/phone-tunnel"), ("GET", "/_nx/v1/pairing/revoke"), ("DELETE", "/_nx/v1/pairing"),
            ("GET", "/_nx/v1/diagnostics/report"), ("GET", "/_nx/v1/companion/update"), ("GET", "/_nx/v1/transfer/status"),
            ("GET", "/_nx/v1/upload/0123"), ("PUT", "/_nx/v1/upload/0123/more"), ("POST", "/_nx/v1/upload/0123/status"),
            ("GET", "/_nx/v1/upload/0123/more/status"), ("POST", "/_nx/v1/upload/0123/more/commit"), ("GET", "/_nx/v1/upload/0123/commit"),
            ("GET", "/_nx/v1/copy"), ("PUT", "/_nx/v1/away-key"), ("GET", "/_nx/v1/away-key/done"), ("POST", "/_nx/v1/away-key/more"), ("POST", "/_nx/v1/copy/0123"), ("GET", "/_nx/v1/copy/0123/more"),
            ("POST", "/a.txt"), ("PATCH", "/a.txt"), ("LOCK", "/a.txt"), ("PROPPATCH", "/a.txt"), ("get", "/a.txt"), ("", "/a.txt"),
        ] {
            for road in ROADS {
                for access in SENDERS {
                    for words in WORDS {
                        assert_eq!(may(road, access, words, Level::All, method, path), Verdict::No, "{method} {path} {road:?} {access:?} {words:?}");
                    }
                }
            }
        }
    }

    /// No request falls under two rows, so the order of the table decides nothing.
    #[test]
    fn b84_every_request_has_one_row() {
        let mut paths: Vec<String> = vec!["/".into(), "/a.txt".into()];
        for row in TABLE {
            match row.at {
                At::Files => {}
                At::Is(name) => paths.push(format!("{API}{name}")),
                At::OneUnder(name) => paths.push(format!("{API}{name}0123")),
                At::Between(name, end) => paths.push(format!("{API}{name}0123{end}")),
            }
        }
        for path in &paths {
            for method in ["OPTIONS", "PROPFIND", "GET", "HEAD", "PUT", "POST", "MKCOL", "DELETE", "MOVE", "COPY"] {
                assert!(TABLE.iter().filter(|r| r.takes(method, path)).count() <= 1, "{method} {path}");
            }
        }
        assert!(TABLE.iter().all(|r| r.away.is_none_or(|w| w == Word::Away)), "one word opens the way from outside");
    }
}
