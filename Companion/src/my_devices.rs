//! Build 85: what the window's page "My devices" knows about each trusted phone beside its trust: when and how it was
//! here last, and the last details it gave. Kept beside the settings, so an iPhone that isn't here still has its page.
//! Only numbers and versions: no file or folder name, no address, no serial number. Revoking or removing an iPhone takes
//! its page along.

use std::collections::BTreeMap;
use std::path::PathBuf;

use serde_json::{json, Map, Value};

/// The most bytes of a phone's answer.
pub const MAX_ANSWER: u64 = 16 * 1024;
const FILE_NAME: &str = "my-devices.json";
/// While a phone stays connected, its time is saved this often, so little is lost when the PC loses power.
const SAVE_EVERY: u64 = 10 * 60;

/// The places that an iPhone can share, by their fixed words. A folder of its own is only counted.
const PLACES: [&str; 4] = ["photos", "app_files", "on_my_iphone", "icloud_drive"];

#[derive(Clone, Debug, Default, PartialEq)]
struct Page {
    /// Seconds since 1970, and "usb" or "wifi".
    seen: u64,
    way: String,
    /// The version of its app.
    app: String,
    /// The last details, with their own time in `at`.
    last: Map<String, Value>,
    here: bool,
}

/// One phone that is connected now.
pub struct Here<'a> {
    pub pairing: &'a str,
    pub way: &'static str,
    pub app: Option<String>,
}

#[derive(Default)]
pub struct Book {
    path: Option<PathBuf>,
    pages: BTreeMap<String, Page>,
    saved_at: u64,
}

pub fn now() -> u64 {
    std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0)
}

/// A version or a name of a model: letters, digits, `.` `,` `-` `_` and single spaces.
fn token(v: &Value) -> Option<String> {
    let t = v.as_str()?.trim();
    let ok = !t.is_empty() && t.len() <= 40 && t.chars().all(|c| c.is_ascii_alphanumeric() || ".,-_ ()".contains(c));
    ok.then(|| t.to_string())
}

/// The details as they are kept: only the fields that this list names, each of its own kind. Everything else that a phone
/// may send is dropped.
pub fn clean(answer: &Value, at: u64) -> Option<Map<String, Value>> {
    let o = answer.as_object()?;
    let mut out = Map::new();
    out.insert("at".into(), json!(at));
    for key in ["system", "maker", "model", "os", "app"] {
        if let Some(t) = o.get(key).and_then(token) { out.insert(key.into(), json!(t)); }
    }
    for key in ["free", "total", "memory"] {
        if let Some(n) = o.get(key).and_then(Value::as_u64).filter(|n| *n > 0 && *n < 1 << 50) { out.insert(key.into(), json!(n)); }
    }
    if let Some(p) = o.get("battery").and_then(Value::as_u64).filter(|p| *p <= 100) {
        out.insert("battery".into(), json!(p));
        out.insert("charging".into(), json!(o.get("charging").and_then(Value::as_bool).unwrap_or(false)));
    }
    if o.get("hot").and_then(Value::as_bool) == Some(true) { out.insert("hot".into(), json!(true)); }
    if let Some(list) = o.get("shares").and_then(Value::as_array) {
        let places: Vec<&str> = PLACES.into_iter().filter(|p| list.iter().any(|v| v.as_str() == Some(p))).collect();
        out.insert("shares".into(), json!(places));
        out.insert("folders".into(), json!(o.get("folders").and_then(Value::as_u64).unwrap_or(0).min(999)));
    }
    Some(out)
}

impl Book {
    pub fn load(path: Option<PathBuf>) -> Book {
        let mut book = Book { path, ..Book::default() };
        let saved = book.path.as_ref().and_then(|p| std::fs::read(p).ok()).and_then(|b| serde_json::from_slice::<Value>(&b).ok());
        for (pairing, v) in saved.as_ref().and_then(|v| v["devices"].as_object()).into_iter().flatten().take(crate::trust::MAX_DEVICES) {
            let last = v["last"]["at"].as_u64().and_then(|at| clean(&v["last"], at)).unwrap_or_default();
            book.pages.insert(pairing.clone(), Page {
                seen: v["seen"].as_u64().unwrap_or(0),
                way: match v["way"].as_str() { Some("usb") => "usb".into(), Some("wifi") => "wifi".into(), _ => String::new() },
                app: token(&v["app"]).unwrap_or_default(),
                last,
                here: false,
            });
        }
        book
    }

    /// The file for the settings file that is in use.
    pub fn beside(settings: Option<&PathBuf>) -> Option<PathBuf> {
        settings.and_then(|p| p.parent()).map(|d| d.join(FILE_NAME))
    }

    /// Who is here now. Pages of phones that are no longer trusted go. Writes only when something is worth it.
    pub fn tick(&mut self, trusted: &[String], here: &[Here], now: u64) {
        let count = self.pages.len();
        self.pages.retain(|p, _| trusted.contains(p));
        let mut save = self.pages.len() != count;
        for (pairing, page) in self.pages.iter_mut() {
            if page.here && !here.iter().any(|h| h.pairing == pairing) {
                page.here = false;
                save = true;
            }
        }
        for h in here.iter().filter(|h| trusted.iter().any(|t| t == h.pairing)) {
            let page = self.pages.entry(h.pairing.to_string()).or_default();
            save |= !page.here || page.way != h.way;
            page.here = true;
            page.seen = now;
            page.way = h.way.into();
            if let Some(app) = h.app.as_ref().and_then(|a| token(&json!(a))) { page.app = app; }
        }
        if save || (self.pages.values().any(|p| p.here) && now.saturating_sub(self.saved_at) >= SAVE_EVERY) {
            self.save(now);
        }
    }

    /// The answer of a phone that is trusted and here.
    pub fn details(&mut self, pairing: &str, answer: &Value, now: u64) -> bool {
        let Some(last) = clean(answer, now) else { return false };
        let page = self.pages.entry(pairing.to_string()).or_default();
        if let Some(app) = last.get("app").and_then(token) { page.app = app; }
        page.last = last;
        self.save(now);
        true
    }

    fn save(&mut self, now: u64) {
        self.saved_at = now;
        let Some(path) = &self.path else { return };
        let devices: Map<String, Value> = self.pages.iter().map(|(pairing, p)| {
            (pairing.clone(), json!({ "seen": p.seen, "way": p.way, "app": p.app, "last": p.last }))
        }).collect();
        let tmp = path.with_extension("json.tmp");
        if std::fs::write(&tmp, json!({ "version": 1, "devices": devices }).to_string()).is_ok() && std::fs::rename(&tmp, path).is_err() {
            let _ = std::fs::remove_file(&tmp);
        }
    }

    /// What the window shows of this phone beside its trust. `system` is the one the trust keeps.
    pub fn row(&self, pairing: &str, system: &str) -> Value {
        let page = self.pages.get(pairing).cloned().unwrap_or_default();
        let last = &page.last;
        let system = last.get("system").and_then(Value::as_str).unwrap_or(system);
        let model = last.get("model").and_then(Value::as_str).unwrap_or("");
        let (title, shape) = crate::phone_model::known(system, model);
        let total = last.get("total").and_then(Value::as_u64).unwrap_or(0);
        let memory = last.get("memory").and_then(Value::as_u64).unwrap_or(0);
        json!({
            "seen": page.seen, "last_way": page.way, "app": page.app, "system": system,
            "title": title, "shape": shape.word(), "last": last,
            "box_gb": crate::phone_model::box_size_gb(total),
            "memory_gb": (memory > 0).then(|| memory.div_ceil(1 << 30)),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn answer() -> Value {
        json!({ "system": "ios", "maker": "Apple", "model": "iPhone18,2", "os": "27.2.1", "app": "2.0.85", "free": 112_000_000_000u64,
                "total": 255_983_177_728u64, "memory": 11_800_000_000u64, "battery": 76, "charging": true, "hot": false,
                "shares": ["photos", "app_files", "on_my_iphone", "Holiday 2026"], "folders": 2,
                "name": "Someone's iPhone", "address": "192.168.7.21", "serial": "XYZ123", "folder": "Secret" })
    }

    #[test]
    fn b85_the_page_of_an_iphone_that_is_gone_keeps_the_last_values_and_their_time() {
        let dir = std::env::temp_dir().join(format!("nx85-book-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join(FILE_NAME);
        let trusted = vec!["one".to_string(), "two".to_string()];
        let mut b = Book::load(Some(path.clone()));
        b.tick(&trusted, &[Here { pairing: "one", way: "wifi", app: Some("2.0.85".into()) }], 1000);
        assert!(b.details("one", &answer(), 1010));
        b.tick(&trusted, &[], 1100);

        let row = Book::load(Some(path.clone())).row("one", "ios");
        assert_eq!((row["title"].as_str(), row["shape"].as_str(), row["last_way"].as_str()), (Some("iPhone 17 Pro Max"), Some("island"), Some("wifi")));
        assert_eq!((row["seen"].as_u64(), row["last"]["at"].as_u64(), row["box_gb"].as_u64(), row["memory_gb"].as_u64()), (Some(1000), Some(1010), Some(256), Some(11)));
        assert_eq!((row["last"]["battery"].as_u64(), row["last"]["shares"].clone(), row["last"]["folders"].as_u64()),
                   (Some(76), json!(["photos", "app_files", "on_my_iphone"]), Some(2)));
        // Nothing else that the phone sent is on the disk or in the window's answer.
        let disk = std::fs::read_to_string(&path).unwrap();
        for private in ["Someone", "192.168", "XYZ123", "Secret", "Holiday", "address", "serial"] {
            assert!(!disk.contains(private) && !row.to_string().contains(private), "{private}");
        }
        // One without a page yet, and a trust that ended.
        let none = b.row("two", "ios");
        assert_eq!((none["title"].as_str(), none["shape"].as_str(), none["seen"].as_u64()), (Some("iPhone"), Some("plain"), Some(0)));
        b.tick(&["two".to_string()], &[], 1200);
        assert!(!std::fs::read_to_string(&path).unwrap().contains("\"one\""));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn b85_details_are_cleaned_field_by_field() {
        assert!(clean(&json!([1]), 1).is_none());
        let odd = clean(&json!({ "system": "ios", "model": "<script>", "os": 27, "free": -5, "total": 1u64 << 60, "battery": 250, "charging": "yes", "hot": "very", "shares": "all" }), 7).unwrap();
        assert_eq!(Value::Object(odd), json!({ "at": 7, "system": "ios" }));
        // A phone of another kind keeps its own words.
        let mut b = Book::default();
        b.details("a", &json!({ "system": "android", "maker": "Example", "model": "Example One (2027)", "os": "18" }), 5);
        let row = b.row("a", "ios");
        assert_eq!((row["title"].as_str(), row["system"].as_str(), row["shape"].as_str()), (Some("Example One (2027)"), Some("android"), Some("plain")));
    }

    /// The disk is written when a phone comes, goes or changes its way, and else only now and then.
    #[test]
    fn b85_the_book_is_written_seldom() {
        let mut b = Book::default();
        let t = vec!["a".to_string()];
        let here = |way| [Here { pairing: "a", way, app: None }];
        b.tick(&t, &here("usb"), 100);
        assert_eq!(b.saved_at, 100);
        for now in 101..200 { b.tick(&t, &here("usb"), now); }
        assert_eq!((b.saved_at, b.pages["a"].seen), (100, 199));
        b.tick(&t, &here("wifi"), 200);
        assert_eq!(b.saved_at, 200);
        b.tick(&t, &here("wifi"), 200 + SAVE_EVERY);
        assert_eq!(b.saved_at, 200 + SAVE_EVERY);
        b.tick(&t, &[], 900);
        assert_eq!(b.saved_at, 900);
        b.tick(&t, &[Here { pairing: "stranger", way: "usb", app: None }], 901);
        assert_eq!((b.pages.len(), b.saved_at), (1, 900));
    }
}
