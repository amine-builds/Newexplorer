//! Text in pictures (build 61): the PC app's search can also find words that are written inside
//! pictures. Windows' own text recognition (Windows.Media.Ocr) reads each picture once; what it
//! read is kept in `%APPDATA%\NewExplorer\ocr-cache.json`, keyed by path, size and modified time,
//! so a second search is instant and a changed picture is read again.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use serde_json::{Map, Value};

/// Pictures larger than this are skipped: decoding them takes too long for a search.
pub const MAX_BYTES: u64 = 50 * 1024 * 1024;
/// How long one search may spend reading pictures. Pictures left over are read on the next search.
pub const BUDGET: Duration = Duration::from_secs(45);
const MAX_ENTRIES: usize = 50_000;
const MAX_TEXT: usize = 4_000;

const EXTS: &[&str] = &["png", "jpg", "jpeg", "jfif", "bmp", "gif", "tif", "tiff", "heic", "heif", "webp"];

/// True for the picture types that are read for text.
pub fn is_picture(name: &str) -> bool {
    match name.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() => EXTS.contains(&ext.to_ascii_lowercase().as_str()),
        _ => false,
    }
}

#[derive(Debug)]
pub enum OcrError {
    /// Text recognition can't run on this PC (no OCR language installed, or not Windows).
    Unavailable(String),
    /// This one picture couldn't be decoded or read; it is remembered as having no text.
    #[cfg_attr(not(windows), allow(dead_code))]
    Unreadable,
}

/// The text read from pictures, kept between searches.
pub struct Cache {
    map: HashMap<String, String>,
    file: Option<PathBuf>,
    dirty: bool,
}

impl Cache {
    #[cfg(test)]
    pub fn in_memory() -> Self {
        Cache { map: HashMap::new(), file: None, dirty: false }
    }

    fn load(file: PathBuf) -> Self {
        let mut map = HashMap::new();
        if let Ok(bytes) = fs::read(&file) {
            if let Ok(Value::Object(obj)) = serde_json::from_slice::<Value>(&bytes) {
                for (k, v) in obj {
                    if let Value::String(s) = v {
                        map.insert(k, s);
                    }
                }
            }
        }
        Cache { map, file: Some(file), dirty: false }
    }

    pub fn save(&mut self) {
        if !self.dirty {
            return;
        }
        self.dirty = false;
        let Some(file) = &self.file else { return };
        let obj: Map<String, Value> = self.map.iter().map(|(k, v)| (k.clone(), Value::String(v.clone()))).collect();
        if let Some(dir) = file.parent() {
            let _ = fs::create_dir_all(dir);
        }
        let tmp = file.with_extension("json.tmp");
        if fs::write(&tmp, Value::Object(obj).to_string()).is_ok() {
            let _ = fs::rename(&tmp, file);
        }
    }

    fn get(&self, key: &str) -> Option<&String> {
        self.map.get(key)
    }

    fn put(&mut self, key: String, text: String) {
        if self.map.len() >= MAX_ENTRIES {
            self.map.clear();
        }
        self.map.insert(key, text);
        self.dirty = true;
    }
}

/// The cache shared by all searches in this engine.
pub fn shared_cache() -> &'static Mutex<Cache> {
    static CACHE: OnceLock<Mutex<Cache>> = OnceLock::new();
    CACHE.get_or_init(|| {
        let file = crate::config::AppConfig::default_config_path().with_file_name("ocr-cache.json");
        Mutex::new(Cache::load(file))
    })
}

fn key(path: &Path, meta: &fs::Metadata) -> String {
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs())
        .unwrap_or(0);
    format!("{}|{}|{}", path.display(), meta.len(), mtime)
}

fn tidy(text: &str) -> String {
    let mut out = text.split_whitespace().collect::<Vec<_>>().join(" ");
    if out.len() > MAX_TEXT {
        let mut end = MAX_TEXT;
        while !out.is_char_boundary(end) {
            end -= 1;
        }
        out.truncate(end);
    }
    out
}

/// One search's pass over pictures.
pub struct Pass<'a> {
    read: &'a dyn Fn(&Path) -> Result<String, OcrError>,
    cache: &'a Mutex<Cache>,
    deadline: Instant,
    /// Pictures that weren't read because the time ran out.
    pub unread: usize,
    /// Why text recognition can't run here, when it can't.
    pub unavailable: Option<String>,
}

impl<'a> Pass<'a> {
    pub fn new(read: &'a dyn Fn(&Path) -> Result<String, OcrError>, cache: &'a Mutex<Cache>, budget: Duration) -> Self {
        Pass { read, cache, deadline: Instant::now() + budget, unread: 0, unavailable: None }
    }

    /// True when the picture's text contains `needle` (already lower-cased).
    pub fn matches(&mut self, path: &Path, meta: &fs::Metadata, needle: &str) -> bool {
        if meta.len() == 0 || meta.len() > MAX_BYTES {
            return false;
        }
        let key = key(path, meta);
        if let Ok(cache) = self.cache.lock() {
            if let Some(text) = cache.get(&key) {
                return text.to_lowercase().contains(needle);
            }
        }
        if self.unavailable.is_some() {
            return false;
        }
        if Instant::now() >= self.deadline {
            self.unread += 1;
            return false;
        }
        let text = match (self.read)(path) {
            Ok(t) => tidy(&t),
            Err(OcrError::Unreadable) => String::new(),
            Err(OcrError::Unavailable(why)) => {
                self.unavailable = Some(why);
                return false;
            }
        };
        let hit = text.to_lowercase().contains(needle);
        if let Ok(mut cache) = self.cache.lock() {
            cache.put(key, text);
        }
        hit
    }

    pub fn finish(&self) {
        if let Ok(mut cache) = self.cache.lock() {
            cache.save();
        }
    }
}

/// Reads the text in one picture with Windows' text recognition.
#[cfg(windows)]
pub fn read_text(path: &Path) -> Result<String, OcrError> {
    win::read_text(path)
}

#[cfg(not(windows))]
pub fn read_text(_path: &Path) -> Result<String, OcrError> {
    Err(OcrError::Unavailable("Text in pictures needs Windows.".into()))
}

#[cfg(windows)]
mod win {
    use super::OcrError;
    use std::path::Path;
    use windows::core::HSTRING;
    use windows::Graphics::Imaging::{
        BitmapAlphaMode, BitmapDecoder, BitmapPixelFormat, BitmapTransform, ColorManagementMode,
        ExifOrientationMode,
    };
    use windows::Media::Ocr::OcrEngine;
    use windows::Storage::{FileAccessMode, StorageFile};
    use windows::Win32::System::WinRT::{RoInitialize, RO_INIT_MULTITHREADED};

    pub fn read_text(path: &Path) -> Result<String, OcrError> {
        // Each engine thread joins the Windows Runtime once; a second call just says it already has.
        unsafe {
            let _ = RoInitialize(RO_INIT_MULTITHREADED);
        }
        let engine = OcrEngine::TryCreateFromUserProfileLanguages().map_err(|_| {
            OcrError::Unavailable("Windows text recognition isn't installed for your language.".into())
        })?;
        let max = OcrEngine::MaxImageDimension().unwrap_or(2600).max(1);
        let bad = |_| OcrError::Unreadable;
        let file = StorageFile::GetFileFromPathAsync(&HSTRING::from(path.as_os_str()))
            .and_then(|op| op.get())
            .map_err(bad)?;
        let stream = file.OpenAsync(FileAccessMode::Read).and_then(|op| op.get()).map_err(bad)?;
        let decoder = BitmapDecoder::CreateAsync(&stream).and_then(|op| op.get()).map_err(bad)?;
        let (w, h) = (
            decoder.OrientedPixelWidth().map_err(bad)?,
            decoder.OrientedPixelHeight().map_err(bad)?,
        );
        if w < 16 || h < 16 {
            return Err(OcrError::Unreadable);
        }
        let transform = BitmapTransform::new().map_err(bad)?;
        let longest = w.max(h);
        if longest > max {
            let scale = max as f64 / longest as f64;
            transform.SetScaledWidth(((w as f64 * scale) as u32).max(1)).map_err(bad)?;
            transform.SetScaledHeight(((h as f64 * scale) as u32).max(1)).map_err(bad)?;
        }
        let bitmap = decoder
            .GetSoftwareBitmapTransformedAsync(
                BitmapPixelFormat::Bgra8,
                BitmapAlphaMode::Premultiplied,
                &transform,
                ExifOrientationMode::RespectExifOrientation,
                ColorManagementMode::DoNotColorManage,
            )
            .and_then(|op| op.get())
            .map_err(bad)?;
        let result = engine.RecognizeAsync(&bitmap).and_then(|op| op.get()).map_err(bad)?;
        let text = result.Text().map_err(bad)?;
        Ok(text.to_string_lossy())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn picture_types() {
        assert!(is_picture("Scan.PNG"));
        assert!(is_picture("a.jpeg"));
        assert!(is_picture("b.heic"));
        assert!(!is_picture("notes.txt"));
        assert!(!is_picture(".png"));
        assert!(!is_picture("png"));
    }

    #[test]
    fn reads_once_and_matches_ignoring_case() {
        let dir = std::env::temp_dir().join(format!("nx-ocr-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let pic = dir.join("receipt.png");
        fs::write(&pic, b"fake picture").unwrap();
        let meta = fs::metadata(&pic).unwrap();
        let calls = Cell::new(0);
        let read = |_: &Path| -> Result<String, OcrError> {
            calls.set(calls.get() + 1);
            Ok("TOTAL   Invoice\n42 EUR".into())
        };
        let cache = Mutex::new(Cache::in_memory());
        let mut pass = Pass::new(&read, &cache, BUDGET);
        assert!(pass.matches(&pic, &meta, "invoice 42"));
        assert!(!pass.matches(&pic, &meta, "dinar"));
        assert!(pass.matches(&pic, &meta, "total"));
        assert_eq!(calls.get(), 1, "a picture is read once, then the cache answers");
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn stops_reading_when_unavailable_or_out_of_time() {
        let dir = std::env::temp_dir().join(format!("nx-ocr2-{}", std::process::id()));
        let _ = fs::create_dir_all(&dir);
        let a = dir.join("a.png");
        let b = dir.join("b.png");
        fs::write(&a, b"a").unwrap();
        fs::write(&b, b"bb").unwrap();
        let calls = Cell::new(0);
        let none = |_: &Path| -> Result<String, OcrError> {
            calls.set(calls.get() + 1);
            Err(OcrError::Unavailable("no".into()))
        };
        let cache = Mutex::new(Cache::in_memory());
        let mut pass = Pass::new(&none, &cache, BUDGET);
        assert!(!pass.matches(&a, &fs::metadata(&a).unwrap(), "x"));
        assert!(!pass.matches(&b, &fs::metadata(&b).unwrap(), "x"));
        assert_eq!(calls.get(), 1);
        assert!(pass.unavailable.is_some());

        let ok = |_: &Path| -> Result<String, OcrError> { Ok("x".into()) };
        let mut late = Pass::new(&ok, &cache, Duration::ZERO);
        assert!(!late.matches(&a, &fs::metadata(&a).unwrap(), "x"));
        assert_eq!(late.unread, 1);
        let _ = fs::remove_dir_all(&dir);
    }
}
