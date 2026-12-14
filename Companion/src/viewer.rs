//! Build 62: the PC app's viewer reads files through `GET /_nx_ui/pc/file?path=…`. Files are sent
//! in pieces (HTTP Range), so videos can seek and big files don't fill memory. Nothing the window
//! loads this way can run as a page: only pictures, sound, video and PDF get their own type, and
//! everything else is sent as plain bytes for the window to read as text.

use std::fs::{self, File};
use std::io::{self, Read, Seek, SeekFrom, Write};
use std::path::Path;

use crate::protocol::HttpRequestHead;

/// The type a file is sent with.
pub fn mime(path: &Path) -> &'static str {
    let ext = path.extension().map(|e| e.to_string_lossy().to_ascii_lowercase()).unwrap_or_default();
    match ext.as_str() {
        "jpg" | "jpeg" | "jfif" => "image/jpeg",
        "png" => "image/png",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "bmp" => "image/bmp",
        "ico" => "image/x-icon",
        "avif" => "image/avif",
        "svg" => "image/svg+xml",
        "mp4" | "m4v" | "mov" => "video/mp4",
        "webm" => "video/webm",
        "mkv" => "video/x-matroska",
        "ogv" => "video/ogg",
        "mp3" => "audio/mpeg",
        "m4a" => "audio/mp4",
        "aac" => "audio/aac",
        "wav" => "audio/wav",
        "ogg" | "oga" | "opus" => "audio/ogg",
        "flac" => "audio/flac",
        "pdf" => "application/pdf",
        _ => "application/octet-stream",
    }
}

/// The byte range asked for, as (start, end inclusive). None means the whole file; Err means the
/// range can't be met.
pub fn parse_range(h: Option<&str>, len: u64) -> Result<Option<(u64, u64)>, ()> {
    let Some(h) = h else { return Ok(None) };
    let Some(spec) = h.trim().strip_prefix("bytes=") else { return Ok(None) };
    // Several ranges at once aren't needed by the window; the first one is served.
    let spec = spec.split(',').next().unwrap_or("").trim();
    let (a, b) = spec.split_once('-').ok_or(())?;
    if len == 0 {
        return Err(());
    }
    let (start, end) = if a.is_empty() {
        let n: u64 = b.parse().map_err(|_| ())?;
        if n == 0 {
            return Err(());
        }
        (len.saturating_sub(n), len - 1)
    } else {
        let s: u64 = a.parse().map_err(|_| ())?;
        let e: u64 = if b.is_empty() { len - 1 } else { b.parse::<u64>().map_err(|_| ())?.min(len - 1) };
        (s, e)
    };
    if start >= len || start > end {
        return Err(());
    }
    Ok(Some((start, end)))
}

fn plain<W: Write>(w: &mut W, code: u16, reason: &str, msg: &str, extra: &str) -> io::Result<()> {
    write!(w, "HTTP/1.1 {code} {reason}\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: {}\r\nConnection: close\r\nCache-Control: no-store\r\n{extra}\r\n{msg}", msg.len())?;
    w.flush()
}

/// Answers `GET` or `HEAD /_nx_ui/pc/file?path=…`.
pub fn serve_file<W: Write>(head: &HttpRequestHead, w: &mut W) -> io::Result<()> {
    let path = Path::new(head.query.get("path").map(|s| s.as_str()).unwrap_or(""));
    let meta = match fs::metadata(path) {
        Ok(m) if m.is_file() => m,
        _ => return plain(w, 404, "Not Found", "That file isn't there any more.", ""),
    };
    let mut f = match File::open(path) {
        Ok(f) => f,
        Err(e) => return plain(w, 403, "Forbidden", &format!("Windows won't open it: {e}"), ""),
    };
    let len = meta.len();
    let range = match parse_range(head.header("range"), len) {
        Ok(r) => r,
        Err(()) => return plain(w, 416, "Range Not Satisfiable", "", &format!("Content-Range: bytes */{len}\r\n")),
    };
    let ctype = mime(path);
    let (start, end) = range.unwrap_or((0, len.saturating_sub(1)));
    let count = if len == 0 { 0 } else { end - start + 1 };
    let mut hdr = String::new();
    if range.is_some() {
        hdr.push_str("HTTP/1.1 206 Partial Content\r\n");
        hdr.push_str(&format!("Content-Range: bytes {start}-{end}/{len}\r\n"));
    } else {
        hdr.push_str("HTTP/1.1 200 OK\r\n");
    }
    hdr.push_str(&format!("Content-Type: {ctype}\r\nContent-Length: {count}\r\nAccept-Ranges: bytes\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nContent-Disposition: inline\r\n"));
    // PDF opens in the window's own PDF reader, which needs a normal frame; anything else that is
    // opened on its own can't run scripts.
    if ctype != "application/pdf" {
        hdr.push_str("Content-Security-Policy: sandbox; default-src 'none'; img-src 'self' data:; media-src 'self'; style-src 'unsafe-inline'\r\n");
    }
    hdr.push_str("\r\n");
    w.write_all(hdr.as_bytes())?;
    if head.method == "HEAD" || count == 0 {
        return w.flush();
    }
    f.seek(SeekFrom::Start(start))?;
    let mut left = count;
    let mut buf = vec![0u8; 256 * 1024];
    while left > 0 {
        let want = buf.len().min(left as usize);
        let n = f.read(&mut buf[..want])?;
        if n == 0 {
            break;
        }
        w.write_all(&buf[..n])?;
        left -= n as u64;
    }
    w.flush()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn head(path: &str, range: Option<&str>) -> HttpRequestHead {
        let mut h = crate::pc_files::tests_head("GET", "/_nx_ui/pc/file", &[("path", path)]);
        if let Some(r) = range {
            h.headers.insert("range".into(), r.into());
        }
        h
    }

    #[test]
    fn ranges() {
        assert_eq!(parse_range(None, 10), Ok(None));
        assert_eq!(parse_range(Some("bytes=2-4"), 10), Ok(Some((2, 4))));
        assert_eq!(parse_range(Some("bytes=5-"), 10), Ok(Some((5, 9))));
        assert_eq!(parse_range(Some("bytes=-3"), 10), Ok(Some((7, 9))));
        assert_eq!(parse_range(Some("bytes=8-100"), 10), Ok(Some((8, 9))));
        assert_eq!(parse_range(Some("bytes=10-"), 10), Err(()));
        assert_eq!(parse_range(Some("bytes=4-2"), 10), Err(()));
    }

    #[test]
    fn serves_a_piece_and_keeps_pages_from_running() {
        let d = std::env::temp_dir().join(format!("nx-view-{}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        let f = d.join("page.html");
        fs::write(&f, "<script>alert(1)</script>").unwrap();
        let mut out = Vec::new();
        serve_file(&head(f.to_str().unwrap(), Some("bytes=0-7")), &mut out).unwrap();
        let s = String::from_utf8(out).unwrap();
        assert!(s.starts_with("HTTP/1.1 206"));
        assert!(s.contains("Content-Type: application/octet-stream"));
        assert!(s.contains("Content-Security-Policy: sandbox"));
        assert!(s.contains("nosniff"));
        assert!(s.ends_with("\r\n\r\n<script>"));
        let mut out = Vec::new();
        serve_file(&head(d.join("missing.mp4").to_str().unwrap(), None), &mut out).unwrap();
        assert!(String::from_utf8(out).unwrap().starts_with("HTTP/1.1 404"));
    }
}
