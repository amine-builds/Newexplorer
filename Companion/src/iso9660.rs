//! Build 67: ISO files open inside the app, like a ZIP. This reads the ISO 9660 file system and its
//! Joliet names (the long Windows names most discs carry). Discs that only hold their files in UDF
//! (Windows install discs, for one: their ISO 9660 part is a single README) are left to Windows,
//! which mounts them without a drive letter, so no Explorer window opens (see archive.rs).

use std::collections::HashSet;
use std::fs::File;
use std::io::{self, Read, Seek, SeekFrom};
use std::path::Path;

const SECTOR: u64 = 2048;
/// The most items read from one disc, as for other archives.
const MAX_ITEMS: usize = 500_000;
/// The most bytes one folder's list may take (a normal folder takes a few sectors).
const MAX_DIR_BYTES: u64 = 64 * 1024 * 1024;
const MAX_DEPTH: usize = 64;

#[derive(Debug, Clone, PartialEq)]
pub struct IsoItem {
    /// The path on the disc, with "/" between folders.
    pub name: String,
    pub dir: bool,
    pub size: u64,
    pub mtime: Option<u64>,
    /// Where the file's bytes are: (offset in the ISO, length). Large files can have more than one.
    pub extents: Vec<(u64, u64)>,
}

#[derive(Debug)]
pub enum IsoError {
    /// Not an ISO 9660 or UDF disc image.
    NotIso,
    /// The files are only in UDF, which this reader doesn't read.
    UdfOnly,
    Bad(String),
    Io(io::Error),
}

impl From<io::Error> for IsoError {
    fn from(e: io::Error) -> Self {
        IsoError::Io(e)
    }
}

impl std::fmt::Display for IsoError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            IsoError::NotIso => f.write_str("This file isn't a disc image the app can read."),
            IsoError::UdfOnly => f.write_str("This disc keeps its files in UDF."),
            IsoError::Bad(m) => write!(f, "This disc image looks damaged: {m}"),
            IsoError::Io(e) => write!(f, "Couldn't read the disc image: {e}"),
        }
    }
}

struct Probe {
    /// The volume descriptor to read: Joliet when there is one, else the plain ISO 9660 one.
    desc: Option<Vec<u8>>,
    joliet: bool,
    udf: bool,
}

fn read_at(f: &mut File, off: u64, buf: &mut [u8]) -> io::Result<usize> {
    f.seek(SeekFrom::Start(off))?;
    let mut got = 0;
    while got < buf.len() {
        let n = f.read(&mut buf[got..])?;
        if n == 0 {
            break;
        }
        got += n;
    }
    Ok(got)
}

fn le32(b: &[u8]) -> u64 {
    u32::from_le_bytes([b[0], b[1], b[2], b[3]]) as u64
}

/// Looks at the volume descriptors, which start at sector 16.
fn probe(f: &mut File) -> io::Result<Probe> {
    let mut p = Probe { desc: None, joliet: false, udf: false };
    let mut pvd = None;
    let mut buf = vec![0u8; SECTOR as usize];
    for s in 16..16 + 64u64 {
        if read_at(f, s * SECTOR, &mut buf)? < SECTOR as usize {
            break;
        }
        match &buf[1..6] {
            b"CD001" => match buf[0] {
                1 if pvd.is_none() => pvd = Some(buf.clone()),
                // A supplementary descriptor with the UCS-2 escape sequences is Joliet.
                2 if !p.joliet && [&b"%/@"[..], b"%/C", b"%/E"].iter().any(|e| buf[88..120].windows(3).any(|w| w == *e)) => {
                    p.desc = Some(buf.clone());
                    p.joliet = true;
                }
                _ => {}
            },
            b"NSR02" | b"NSR03" => p.udf = true,
            b"BEA01" | b"TEA01" | b"BOOT2" | b"CDW02" => {}
            _ => {
                // Past the descriptors: stop once both kinds have had their chance.
                if buf.iter().all(|&b| b == 0) && s > 20 {
                    break;
                }
            }
        }
    }
    if p.desc.is_none() {
        p.desc = pvd;
    }
    Ok(p)
}

/// Days since 1970-01-01 for a calendar date.
fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let doy = (153 * (m + if m > 2 { -3 } else { 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// The 7-byte date of a folder entry, in seconds since 1970.
fn record_time(b: &[u8]) -> Option<u64> {
    let (y, mo, d, h, mi, s) = (1900 + b[0] as i64, b[1] as i64, b[2] as i64, b[3] as i64, b[4] as i64, b[5] as i64);
    if !(1..=12).contains(&mo) || !(1..=31).contains(&d) || h > 23 || mi > 59 || s > 60 {
        return None;
    }
    let off = (b[6] as i8) as i64 * 15 * 60;
    let t = days_from_civil(y, mo, d) * 86_400 + h * 3600 + mi * 60 + s - off;
    u64::try_from(t).ok()
}

fn decode_name(raw: &[u8], joliet: bool) -> String {
    let mut n = if joliet {
        let units: Vec<u16> = raw.chunks_exact(2).map(|c| u16::from_be_bytes([c[0], c[1]])).collect();
        String::from_utf16_lossy(&units)
    } else {
        raw.iter().map(|&b| b as char).collect()
    };
    // "NAME.TXT;1": the version number is not part of the name.
    if let Some(i) = n.rfind(';') {
        if n[i + 1..].chars().all(|c| c.is_ascii_digit()) {
            n.truncate(i);
        }
    }
    if !joliet && n.ends_with('.') {
        n.pop();
    }
    n.replace(['/', '\\', '\0'], "_")
}

/// Reads every folder and file on the disc.
pub fn list(path: &Path) -> Result<Vec<IsoItem>, IsoError> {
    let mut f = File::open(path)?;
    let p = probe(&mut f)?;
    let Some(desc) = p.desc else {
        return Err(if p.udf { IsoError::UdfOnly } else { IsoError::NotIso });
    };
    let root = &desc[156..190];
    let (root_lba, root_len) = (le32(&root[2..6]), le32(&root[10..14]));
    let file_len = f.metadata()?.len();
    let mut out: Vec<IsoItem> = Vec::new();
    let mut seen = HashSet::new();
    let mut todo = vec![(String::new(), root_lba, root_len, 0usize)];
    while let Some((prefix, lba, len, depth)) = todo.pop() {
        if !seen.insert(lba) || depth > MAX_DEPTH {
            continue;
        }
        if lba * SECTOR + len.min(MAX_DIR_BYTES) > file_len {
            return Err(IsoError::Bad("a folder points past the end of the file".into()));
        }
        let mut data = vec![0u8; len.min(MAX_DIR_BYTES) as usize];
        let got = read_at(&mut f, lba * SECTOR, &mut data)?;
        data.truncate(got);
        // A file bigger than 4 GB is split over several entries with the same name.
        let mut more_of: Option<usize> = None;
        let mut pos = 0usize;
        while pos < data.len() {
            let l = data[pos] as usize;
            if l == 0 {
                // Entries never cross a sector; the rest of this one is empty.
                pos = (pos / SECTOR as usize + 1) * SECTOR as usize;
                continue;
            }
            if l < 34 || pos + l > data.len() {
                break;
            }
            let r = &data[pos..pos + l];
            pos += l;
            let nlen = r[32] as usize;
            if 33 + nlen > r.len() {
                continue;
            }
            let raw = &r[33..33 + nlen];
            if nlen == 1 && (raw[0] == 0 || raw[0] == 1) {
                continue; // "." and ".."
            }
            let flags = r[25];
            let (elba, elen) = (le32(&r[2..6]), le32(&r[10..14]));
            let dir = flags & 2 != 0;
            let name = decode_name(raw, p.joliet);
            if name.is_empty() {
                continue;
            }
            let full = if prefix.is_empty() { name } else { format!("{prefix}/{name}") };
            if let Some(i) = more_of.take() {
                if out[i].name == full && !dir {
                    out[i].extents.push((elba * SECTOR, elen));
                    out[i].size += elen;
                    if flags & 0x80 != 0 {
                        more_of = Some(i);
                    }
                    continue;
                }
            }
            if out.len() >= MAX_ITEMS {
                break;
            }
            if dir {
                todo.push((full.clone(), elba, elen, depth + 1));
                out.push(IsoItem { name: full, dir: true, size: 0, mtime: record_time(&r[18..25]), extents: Vec::new() });
            } else {
                if elba * SECTOR + elen > file_len {
                    return Err(IsoError::Bad(format!("“{full}” points past the end of the file")));
                }
                out.push(IsoItem { name: full, dir: false, size: elen, mtime: record_time(&r[18..25]), extents: vec![(elba * SECTOR, elen)] });
                if flags & 0x80 != 0 {
                    more_of = Some(out.len() - 1);
                }
            }
        }
    }
    // A disc with UDF whose ISO 9660 side only holds a README is a UDF disc with a note for old readers.
    if p.udf && out.len() <= 2 && out.iter().all(|e| !e.dir && e.name.to_ascii_lowercase().starts_with("readme")) {
        return Err(IsoError::UdfOnly);
    }
    Ok(out)
}

/// Reads one file's bytes from the ISO.
pub struct ItemReader {
    f: File,
    extents: Vec<(u64, u64)>,
    next: usize,
    left: u64,
}

pub fn open_item(path: &Path, item: &IsoItem) -> io::Result<ItemReader> {
    Ok(ItemReader { f: File::open(path)?, extents: item.extents.clone(), next: 0, left: 0 })
}

impl Read for ItemReader {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        while self.left == 0 {
            let Some(&(off, len)) = self.extents.get(self.next) else { return Ok(0) };
            self.next += 1;
            self.f.seek(SeekFrom::Start(off))?;
            self.left = len;
        }
        let want = buf.len().min(self.left as usize);
        let n = self.f.read(&mut buf[..want])?;
        if n == 0 {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "the disc image ends early"));
        }
        self.left -= n as u64;
        Ok(n)
    }
}

#[cfg(test)]
pub mod test_image {
    //! Writes small ISO images for the tests: ISO 9660 with or without Joliet, and UDF-only.

    use super::SECTOR;

    pub struct Node {
        pub name: &'static str,
        pub data: Option<&'static [u8]>,
        pub kids: Vec<Node>,
    }

    pub fn file(name: &'static str, data: &'static [u8]) -> Node {
        Node { name, data: Some(data), kids: Vec::new() }
    }
    pub fn folder(name: &'static str, kids: Vec<Node>) -> Node {
        Node { name, data: None, kids }
    }

    fn record(lba: u64, len: u64, dir: bool, name: &[u8]) -> Vec<u8> {
        let mut r = vec![0u8; 33];
        r[2..6].copy_from_slice(&(lba as u32).to_le_bytes());
        r[6..10].copy_from_slice(&(lba as u32).to_be_bytes());
        r[10..14].copy_from_slice(&(len as u32).to_le_bytes());
        r[14..18].copy_from_slice(&(len as u32).to_be_bytes());
        r[18..25].copy_from_slice(&[124, 6, 15, 12, 30, 0, 4]); // 2024-06-15 12:30:00 +01:00
        r[25] = if dir { 2 } else { 0 };
        r[28] = 1;
        r[32] = name.len() as u8;
        r.extend_from_slice(name);
        if r.len() % 2 == 1 {
            r.push(0);
        }
        r[0] = r.len() as u8;
        r
    }

    fn enc(name: &str, joliet: bool, dir: bool) -> Vec<u8> {
        if joliet {
            let mut s = name.to_string();
            if !dir {
                s.push_str(";1");
            }
            s.encode_utf16().flat_map(|u| u.to_be_bytes()).collect()
        } else {
            let mut s = name.to_ascii_uppercase();
            if !dir {
                if !s.contains('.') {
                    s.push('.');
                }
                s.push_str(";1");
            }
            s.into_bytes()
        }
    }

    /// Lays out each tree's folders, then the file data (shared by both trees).
    pub fn build(root: &[Node], joliet: bool, udf: bool, plain_root: Option<&[Node]>) -> Vec<u8> {
        let mut img = vec![0u8; (SECTOR * 40) as usize];
        let mut next = 40u64;
        let mut files: Vec<(u64, &'static [u8])> = Vec::new();
        fn place(nodes: &[Node], next: &mut u64, files: &mut Vec<(u64, &'static [u8])>, joliet: bool, out: &mut Vec<(u64, Vec<u8>)>) -> u64 {
            let me = *next;
            *next += 1;
            let mut body = record(me, SECTOR, true, &[0]);
            body.extend(record(me, SECTOR, true, &[1]));
            for n in nodes {
                if let Some(d) = n.data {
                    let lba = *next;
                    *next += (d.len() as u64).div_ceil(SECTOR).max(1);
                    files.push((lba, d));
                    body.extend(record(lba, d.len() as u64, false, &enc(n.name, joliet, false)));
                } else {
                    let lba = place(&n.kids, next, files, joliet, out);
                    body.extend(record(lba, SECTOR, true, &enc(n.name, joliet, true)));
                }
            }
            out.push((me, body));
            me
        }
        let mut dirs = Vec::new();
        let mut descs: Vec<(u8, u64, bool)> = Vec::new();
        if let Some(plain) = plain_root {
            let r = place(plain, &mut next, &mut files, false, &mut dirs);
            descs.push((1, r, false));
        }
        if !root.is_empty() || plain_root.is_none() {
            let r = place(root, &mut next, &mut files, joliet, &mut dirs);
            if plain_root.is_none() && !(root.is_empty() && udf) {
                descs.push((1, r, false));
            }
            if joliet {
                descs.push((2, r, true));
            }
        }
        img.resize((next * SECTOR) as usize, 0);
        let mut s = 16u64;
        for (ty, r, j) in &descs {
            let o = (s * SECTOR) as usize;
            img[o] = *ty;
            img[o + 1..o + 6].copy_from_slice(b"CD001");
            img[o + 6] = 1;
            if *j {
                img[o + 88..o + 91].copy_from_slice(b"%/E");
            }
            let rr = record(*r, SECTOR, true, &[0]);
            img[o + 156..o + 156 + 34].copy_from_slice(&rr[..34]);
            s += 1;
        }
        let o = (s * SECTOR) as usize;
        if !descs.is_empty() {
            img[o] = 255;
            img[o + 1..o + 6].copy_from_slice(b"CD001");
            s += 1;
        }
        if udf {
            for id in [&b"BEA01"[..], b"NSR02", b"TEA01"] {
                let o = (s * SECTOR) as usize;
                img[o + 1..o + 6].copy_from_slice(id);
                s += 1;
            }
        }
        for (lba, body) in dirs {
            let o = (lba * SECTOR) as usize;
            img[o..o + body.len()].copy_from_slice(&body);
        }
        for (lba, d) in files {
            let o = (lba * SECTOR) as usize;
            img[o..o + d.len()].copy_from_slice(d);
        }
        img
    }
}

#[cfg(test)]
mod tests {
    use super::test_image::*;
    use super::*;

    fn write(tag: &str, img: &[u8]) -> std::path::PathBuf {
        let p = std::env::temp_dir().join(format!("nx-iso-{tag}-{}.iso", std::process::id()));
        std::fs::write(&p, img).unwrap();
        p
    }

    fn tree() -> Vec<Node> {
        vec![file("Read me.txt", b"hello from the disc"), folder("Setup Files", vec![file("big data.bin", &[7u8; 5000]), folder("Deep", vec![file("note.md", b"# Note")])])]
    }

    #[test]
    fn reads_joliet_names_and_files() {
        let p = write("joliet", &build(&tree(), true, false, None));
        let items = list(&p).unwrap();
        let names: Vec<&str> = items.iter().map(|e| e.name.as_str()).collect();
        for n in ["Read me.txt", "Setup Files", "Setup Files/big data.bin", "Setup Files/Deep", "Setup Files/Deep/note.md"] {
            assert!(names.contains(&n), "{n} missing from {names:?}");
        }
        let big = items.iter().find(|e| e.name == "Setup Files/big data.bin").unwrap();
        assert_eq!(big.size, 5000);
        let mut got = Vec::new();
        open_item(&p, big).unwrap().read_to_end(&mut got).unwrap();
        assert_eq!(got, vec![7u8; 5000]);
        let readme = items.iter().find(|e| e.name == "Read me.txt").unwrap();
        let mut s = String::new();
        open_item(&p, readme).unwrap().read_to_string(&mut s).unwrap();
        assert_eq!(s, "hello from the disc");
        // 2024-06-15 12:30 at +01:00 is 11:30 UTC.
        assert_eq!(readme.mtime, Some(1_718_451_000));
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn reads_plain_iso9660_names() {
        let p = write("plain", &build(&[file("readme.txt", b"x"), folder("docs", vec![file("a.txt", b"a")])], false, false, None));
        let names: Vec<String> = list(&p).unwrap().into_iter().map(|e| e.name).collect();
        assert!(names.contains(&"README.TXT".to_string()) && names.contains(&"DOCS/A.TXT".to_string()), "{names:?}");
        let _ = std::fs::remove_file(p);
    }

    #[test]
    fn udf_discs_are_left_to_windows() {
        // Only UDF.
        let p = write("udf", &build(&[], false, true, None));
        assert!(matches!(list(&p), Err(IsoError::UdfOnly)));
        // UDF with an ISO 9660 side that only holds a README, like Windows install discs.
        let p2 = write("bridge", &build(&[], false, true, Some(&[file("README.TXT", b"This disc contains a UDF file system")])));
        assert!(matches!(list(&p2), Err(IsoError::UdfOnly)));
        // UDF and a full ISO 9660 side: read here.
        let p3 = write("both", &build(&tree(), true, true, None));
        assert_eq!(list(&p3).unwrap().len(), 5);
        // Not a disc at all.
        let p4 = write("none", &vec![0u8; 64 * 1024]);
        assert!(matches!(list(&p4), Err(IsoError::NotIso)));
        for x in [p, p2, p3, p4] {
            let _ = std::fs::remove_file(x);
        }
    }
}
