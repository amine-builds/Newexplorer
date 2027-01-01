//! Build 87, the table of "Name already exists" for what the PC sends to the iPhone: what lies there at the end, by its contents. The same rules
//! as in `pc_files/name_table.rs`. Here two files with the same name in one job always stay beside each other.

use super::tests::ir_fixture;
use super::*;
use std::collections::BTreeMap;

/// A made-up iPhone with files. Each change of a file gives it a new mark, and nothing is saved over a mark that wasn't approved.
#[derive(Default)]
struct Phone {
    in_pieces: bool,
    files: Mutex<BTreeMap<String, (String, u32)>>,
    marks: AtomicU32,
    /// Another app saves this just before the first request of this kind is answered.
    just_before: Mutex<Option<(&'static str, &'static str)>>,
    /// The path, what was approved, and the bytes so far.
    uploads: Mutex<Vec<(String, Option<String>, Vec<u8>)>>,
}

/// "a.txt=old, Trip/b.txt=new" as paths and contents.
fn read(list: &str) -> BTreeMap<String, String> {
    list.split(", ").filter(|one| !one.is_empty()).map(|one| one.split_once('=').unwrap()).map(|(a, b)| (a.into(), b.into())).collect()
}

impl Phone {
    fn save(&self, list: &str) {
        for (name, text) in read(list) { self.put(&format!("/{name}"), text); }
    }

    fn put(&self, path: &str, text: String) {
        let mark = self.marks.fetch_add(1, Ordering::SeqCst) + 1;
        self.files.lock().unwrap().insert(path.into(), (text, mark));
    }

    fn mark(&self, path: &str) -> String { self.files.lock().unwrap().get(path).map(|f| format!("m{}", f.1)).unwrap_or_default() }

    fn there(&self) -> BTreeMap<String, String> { self.files.lock().unwrap().iter().map(|(p, f)| (p[1..].to_string(), f.0.clone())).collect() }

    /// What the iPhone does when the file is whole: it must still be what was approved.
    fn keep(&self, path: &str, approved: Option<&str>, body: &[u8]) -> (u16, String) {
        let now = self.mark(path);
        if now != approved.unwrap_or("") { return (412, "The destination changed. Nothing was replaced.".into()); }
        self.put(path, String::from_utf8(body.to_vec()).unwrap());
        (if now.is_empty() { 201 } else { 200 }, "{}".into())
    }

    fn answer(&self, head: &HttpRequestHead, body: Vec<u8>) -> (u16, String) {
        let (method, path, q) = (head.method.as_str(), head.path.as_str(), &head.query);
        let now = self.just_before.lock().unwrap().take_if(|(kind, _)| path.contains(*kind));
        if let Some((_, list)) = now { self.save(list); }
        let file = q.get("path").cloned().unwrap_or_default();
        let approved = (q.get("overwrite").map(String::as_str) == Some("1")).then(|| q["version"].clone());
        match path.strip_prefix("/_nx_usb/").unwrap() {
            "caps" | "ping" => (200, serde_json::json!({"app": "NewExplorer", "requires_pin": true, "features": if self.in_pieces { "upload-v2" } else { "" }}).to_string()),
            "files/mkdir" => (200, "{}".into()),
            "files/check" => {
                let size = self.files.lock().unwrap().get(&file).map_or(0, |f| f.0.len());
                (200, serde_json::json!({"version": self.mark(&file), "folder": false, "size": size, "level": "all"}).to_string())
            }
            "files/list" => {
                let up = if file == "/" { file } else { file + "/" };
                let names: Vec<String> = self.files.lock().unwrap().keys().filter_map(|p| p.strip_prefix(&up)).filter(|n| !n.contains('/')).map(Into::into).collect();
                let rows: Vec<_> = names.iter().map(|n| serde_json::json!({"name": n, "version": self.mark(&format!("{up}{n}"))})).collect();
                (200, serde_json::json!({"entries": rows}).to_string())
            }
            "files/upload" => self.keep(&file, approved.as_deref(), &body),
            "upload/init" => {
                if self.mark(&file) != approved.clone().unwrap_or_default() { return (412, "Destination file already exists.".into()); }
                let mut all = self.uploads.lock().unwrap();
                all.push((file, approved, vec![0; q["size"].parse().unwrap()]));
                (201, format!(r#"{{"id":"{}"}}"#, all.len() - 1))
            }
            rest => {
                let (id, act) = rest.strip_prefix("upload/").unwrap().split_once('/').unwrap_or((rest.strip_prefix("upload/").unwrap(), ""));
                let (to, approved, bytes) = self.uploads.lock().unwrap()[id.parse::<usize>().unwrap()].clone();
                match (method, act) {
                    ("PUT", "") => {
                        let at: usize = q["offset"].parse().unwrap();
                        self.uploads.lock().unwrap()[id.parse::<usize>().unwrap()].2[at..at + body.len()].copy_from_slice(&body);
                        (200, "{}".into())
                    }
                    ("GET", "status") => (200, serde_json::json!({"state": "open", "expected_size": bytes.len(), "received_ranges": [[0, bytes.len()]]}).to_string()),
                    ("POST", "commit") => self.keep(&to, approved.as_deref(), &bytes),
                    _ => (200, "{}".into()),
                }
            }
        }
    }

    fn serve(self: &Arc<Self>, listener: TcpListener) {
        let phone = self.clone();
        thread::spawn(move || {
            for mut conn in listener.incoming().flatten() {
                let phone = phone.clone();
                thread::spawn(move || {
                    let mut r = BufReader::new(conn.try_clone().unwrap());
                    let Ok(Some(head)) = read_request_head(&mut r) else { return };
                    let mut body = vec![0u8; head.header("content-length").and_then(|v| v.parse().ok()).unwrap_or(0)];
                    if r.read_exact(&mut body).is_err() { return; }
                    let (code, text) = phone.answer(&head, body);
                    let _ = write!(conn, "HTTP/1.1 {code} X\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{text}", text.len());
                });
            }
        });
    }
}

/// One job: what is sent, what is there, what another app saves there after the first answer, or just before a request.
#[derive(Clone, Copy, Default)]
struct Case {
    name: &'static str,
    from: &'static str,
    sources: &'static [&'static str],
    there: &'static str,
    meanwhile: &'static str,
    just_before: Option<(&'static str, &'static str)>,
}

/// The first question is answered with `choice`, for one or for all. When "for all" asks again, that one is kept beside.
fn run(case: &Case, choice: &str, all: bool, in_pieces: bool) -> (String, BTreeMap<String, String>) {
    let (cfg, st, _ui, _local, listener) = ir_fixture();
    let phone = Arc::new(Phone { in_pieces, just_before: Mutex::new(case.just_before), ..Default::default() });
    phone.save(case.there);
    phone.serve(listener);
    let d = std::env::temp_dir().join(format!("nx-b87-send-{}", crate::crypto::generate_hex_id().unwrap()));
    for (name, text) in read(case.from) {
        fs::create_dir_all(d.join(&name).parent().unwrap()).unwrap();
        fs::write(d.join(name), text).unwrap();
    }
    let jobs = crate::pc_files::new_jobs();
    let files: Vec<PathBuf> = case.sources.iter().map(|s| d.join(s)).collect();
    let body = serde_json::json!({ "root": "app_files", "folder": "/", "scope": "0".repeat(32), "files": files }).to_string();
    let reply = start_send_to_iphone(body.as_bytes(), &cfg, &st, "fixture".into(), &jobs);
    let id = serde_json::from_slice::<serde_json::Value>(&reply.body).unwrap()["id"].as_str().unwrap().to_string();
    let until = |words: &[&str]| -> serde_json::Value {
        let end = Instant::now() + Duration::from_secs(20);
        loop {
            let v: serde_json::Value = serde_json::from_str(&jobs.json()).unwrap();
            if words.contains(&v["jobs"][0]["state"].as_str().unwrap()) { return v["jobs"][0].clone(); }
            assert!(Instant::now() < end, "{}: never {words:?}: {v}", case.name);
            thread::sleep(Duration::from_millis(3));
        }
    };
    let mut asked: Vec<String> = Vec::new();
    loop {
        let j = until(&["conflict", "done", "failed", "cancelled"]);
        if j["state"] != "conflict" {
            assert_eq!(j["state"], "done", "{}: {choice}: {j}", case.name);
            assert_eq!(j["bytes"], j["total"], "{}: {choice}: what was sent twice counts once: {j}", case.name);
            break;
        }
        assert!(asked.len() < 6, "{}: asked without end", case.name);
        asked.push(j["conflict"]["name"].as_str().unwrap().into());
        let (now, for_all) = if all && asked.len() > 1 { ("keep", false) } else { (choice, all) };
        let now = match now { "replace" => crate::jobs::Choice::Replace, "keep" => crate::jobs::Choice::KeepBoth, _ => crate::jobs::Choice::Skip };
        let stops = asked.len() == 1 && !case.meanwhile.is_empty();
        if stops { assert!(jobs.control(&id, "pause")); }
        assert!(jobs.answer(&id, now, for_all));
        if stops {
            until(&["paused", "done", "conflict"]);
            phone.save(case.meanwhile);
            jobs.control(&id, "resume");
        }
    }
    fs::remove_dir_all(&d).unwrap();
    (asked.join(", "), phone.there())
}

/// Each row: the answer, whether it is for all, what was asked, and what is there at the end. For an iPhone that takes pieces.
fn check(case: Case, rows: [(&str, bool, &str, &str); 6]) {
    for (choice, all, asked, there) in rows {
        assert_eq!(run(&case, choice, all, true), (asked.to_string(), read(there)), "{}: {choice}, for all: {all}", case.name);
    }
}

#[test]
fn b87_send_table_the_same_name_twice() {
    let case = Case { name: "the same name twice", from: "Jan/photo.jpg=Jan, Feb/photo.jpg=Feb", sources: &["Jan/photo.jpg", "Feb/photo.jpg"], there: "photo.jpg=old", ..Default::default() };
    check(case, [
        ("replace", false, "photo.jpg", "photo.jpg=Jan, photo (2).jpg=Feb"),
        ("replace", true, "photo.jpg", "photo.jpg=Jan, photo (2).jpg=Feb"),
        ("keep", false, "photo.jpg, photo.jpg", "photo.jpg=old, photo (2).jpg=Jan, photo (3).jpg=Feb"),
        ("keep", true, "photo.jpg", "photo.jpg=old, photo (2).jpg=Jan, photo (3).jpg=Feb"),
        ("skip", false, "photo.jpg, photo.jpg", "photo.jpg=old"),
        ("skip", true, "photo.jpg", "photo.jpg=old"),
    ]);
}

#[test]
fn b87_send_table_a_file_that_is_new_or_changed_meanwhile() {
    for (name, prefix, there, sources, changed) in [
        ("as they were", "", "a.txt=old a, z.txt=old z", &["a.txt", "z.txt"][..], false),
        ("as they were, in a folder that merges", "Trip/", "a.txt=old a, Trip/z.txt=old z", &["a.txt", "Trip"], false),
        ("a new file", "", "a.txt=old a", &["a.txt", "z.txt"], true),
        ("a changed file", "", "a.txt=old a, z.txt=old z", &["a.txt", "z.txt"], true),
        ("a new file in a folder that merges", "Trip/", "a.txt=old a", &["a.txt", "Trip"], true),
        ("a changed file in a folder that merges", "Trip/", "a.txt=old a, Trip/z.txt=old z", &["a.txt", "Trip"], true),
    ] {
        let text = |s: String| -> &'static str { s.leak() };
        let now = if changed { "theirs" } else { "old z" };
        let case = Case { name, from: text(format!("a.txt=new a, {prefix}z.txt=new z")), sources, there, meanwhile: if changed { text(format!("{prefix}z.txt=theirs")) } else { "" }, just_before: None };
        let end = |a: &str, z: &str| text(format!("{a}, {}", z.replace("z.txt", &format!("{prefix}z.txt")).replace("z (2)", &format!("{prefix}z (2)"))));
        let beside = format!("z.txt={now}, z (2).txt=new z");
        check(case, [
            ("replace", false, "a.txt, z.txt", end("a.txt=new a", "z.txt=new z")),
            ("replace", true, if changed { "a.txt, z.txt" } else { "a.txt" }, if changed { end("a.txt=new a", &beside) } else { end("a.txt=new a", "z.txt=new z") }),
            ("keep", false, "a.txt, z.txt", end("a.txt=old a, a (2).txt=new a", &beside)),
            ("keep", true, "a.txt", end("a.txt=old a, a (2).txt=new a", &beside)),
            ("skip", false, "a.txt, z.txt", end("a.txt=old a", &format!("z.txt={now}"))),
            ("skip", true, "a.txt", end("a.txt=old a", &format!("z.txt={now}"))),
        ]);
    }
}

/// The iPhone refuses the file at the last moment, because another app has saved one with this name. Then it is asked, and nothing is lost.
#[test]
fn b87_send_table_the_name_changes_while_the_file_is_on_its_way() {
    for (in_pieces, kind) in [(true, "upload/init"), (true, "/commit"), (false, "files/upload")] {
        let case = Case { name: "changed on the way", from: "a.txt=new a", sources: &["a.txt"], there: "a.txt=old a", just_before: Some((kind, "a.txt=theirs")), ..Default::default() };
        assert_eq!(run(&case, "replace", true, in_pieces), ("a.txt, a.txt".into(), read("a.txt=theirs, a (2).txt=new a")), "{kind}");
        assert_eq!(run(&case, "replace", false, in_pieces), ("a.txt, a.txt".into(), read("a.txt=new a")), "{kind}: shown once more, and chosen again");
        let free = Case { name: "the name was free", there: "", ..case };
        assert_eq!(run(&free, "keep", false, in_pieces), ("a.txt".into(), read("a.txt=theirs, a (2).txt=new a")), "{kind}");
        assert_eq!(run(&free, "skip", false, in_pieces), ("a.txt".into(), read("a.txt=theirs")), "{kind}");
        let taken = Case { name: "the number of keep both", just_before: Some((kind, "a (2).txt=theirs")), ..case };
        assert_eq!(run(&taken, "keep", true, in_pieces), ("a.txt".into(), read("a.txt=old a, a (2).txt=theirs, a (3).txt=new a")), "{kind}");
    }
}
