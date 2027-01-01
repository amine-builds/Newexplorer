//! Build 87, the table of "Name already exists" for copies and moves on the PC: what lies in the folder at the end, by its contents, and what
//! a move has left behind. The number of files says nothing about that.

use super::tests::{head, tmpdir, wait};
use super::*;
use std::collections::BTreeMap;

/// Name and contents of each file under `dir`. On Windows capital letters make no other name.
fn files(dir: &Path) -> BTreeMap<String, String> {
    fn walk(dir: &Path, up: &str, out: &mut BTreeMap<String, String>) {
        for e in fs::read_dir(dir).unwrap().flatten() {
            let name = format!("{up}{}", e.file_name().to_string_lossy());
            if e.path().is_dir() { walk(&e.path(), &format!("{name}/"), out) } else { out.insert(name, fs::read_to_string(e.path()).unwrap()); }
        }
    }
    let mut out = BTreeMap::new();
    if dir.is_dir() { walk(dir, "", &mut out); }
    out
}

/// "a.txt=old, Trip/b.txt=new" as names and contents.
fn read(list: &str) -> BTreeMap<String, String> {
    list.split(", ").filter(|one| !one.is_empty()).map(|one| one.split_once('=').unwrap()).map(|(a, b)| (a.into(), b.into())).collect()
}

fn write(dir: &Path, list: &str) {
    for (name, text) in read(list) {
        let path = dir.join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }
}

/// One job: what is copied from where, what is there, and what another program saves there after the first answer.
#[derive(Clone, Copy)]
struct Case {
    name: &'static str,
    from: &'static str,
    sources: &'static [&'static str],
    there: &'static str,
    meanwhile: &'static str,
}

/// What was asked, what is there at the end, and what a move has left behind (a copy leaves everything).
type End<'a> = (&'a str, &'a str, &'a str);

/// The first question is answered with `choice`, for one or for all. When "for all" asks again, that one is kept beside.
fn run(op: &str, case: &Case, choice: &str, all: bool, pause: bool) -> (String, BTreeMap<String, String>, BTreeMap<String, String>) {
    let (jobs, d) = (new_jobs(), tmpdir("table"));
    let (from, dst) = (d.join("from"), d.join("Saved"));
    for dir in [&from, &dst] { fs::create_dir(dir).unwrap(); }
    write(&from, case.from);
    write(&dst, case.there);
    // "Saved/…" is a file of the folder itself, as a search can show it.
    let sources: Vec<PathBuf> = case.sources.iter().map(|s| if s.starts_with("Saved/") { d.join(s) } else { from.join(s) }).collect();
    let body = json!({ "op": op, "sources": sources, "dest": dst }).to_string();
    let r = route(&head("POST", "/_nx_ui/pc/transfer", &[]), body.as_bytes(), &jobs);
    let id = serde_json::from_slice::<Value>(&r.body).unwrap()["id"].as_str().unwrap().to_string();
    let control = |action: &str| jobs_route(&head("POST", "/_nx_ui/jobs/control", &[("id", &id), ("action", action)]), b"", &jobs).code;
    let mut asked: Vec<String> = Vec::new();
    loop {
        let j = wait(&jobs, &id);
        if j["state"] != "conflict" {
            assert_eq!(j["state"], "done", "{}: {op} {choice}: {j}", case.name);
            break;
        }
        assert!(asked.len() < 6, "{}: asked without end", case.name);
        asked.push(j["conflict"]["name"].as_str().unwrap().into());
        let first = asked.len() == 1;
        let (now, for_all) = if all && !first { ("keep", false) } else { (choice, all) };
        let stops = first && (pause || !case.meanwhile.is_empty());
        if stops { assert_eq!(control("pause"), 200); }
        let answer = json!({ "choice": now, "all": for_all }).to_string();
        assert_eq!(jobs_route(&head("POST", "/_nx_ui/jobs/answer", &[("id", &id)]), answer.as_bytes(), &jobs).code, 200);
        if stops {
            // It stops at the next safe point, or it is over before one comes.
            for _ in 0..1000 {
                if ["paused", "done"].iter().any(|s| jobs.json().contains(&format!("\"state\":\"{s}\""))) { break; }
                thread::sleep(Duration::from_millis(3));
            }
            write(&dst, case.meanwhile);
            control("resume");
        }
    }
    let out = (asked.join(", "), files(&dst), files(&from));
    fs::remove_dir_all(&d).unwrap();
    out
}

/// Each row: the answer, whether it is for all, and the end. The same for a copy and a move, apart from what a move leaves behind.
fn check(case: Case, rows: [(&str, bool, End); 6]) {
    for (choice, all, (asked, there, left)) in rows {
        for op in ["copy", "move"] {
            for pause in [false, true] {
                let what = format!("{}: {op}, {choice}{}{}", case.name, if all { " for all" } else { "" }, if pause { ", with a pause" } else { "" });
                let got = run(op, &case, choice, all, pause);
                let left = if op == "copy" { case.from } else { left };
                assert_eq!(got, (asked.to_string(), read(there), read(left)), "{what}");
            }
        }
    }
}

const TWICE: Case = Case {
    name: "the same name twice",
    from: "Jan/photo.jpg=Jan, Feb/photo.jpg=Feb",
    sources: &["Jan/photo.jpg", "Feb/photo.jpg"],
    there: "photo.jpg=old",
    meanwhile: "",
};

#[test]
fn b87_table_the_same_name_twice() {
    check(TWICE, [
        ("replace", false, ("photo.jpg, photo.jpg", "photo.jpg=Feb", "")),
        ("replace", true, ("photo.jpg", "photo.jpg=Jan, photo (2).jpg=Feb", "")),
        ("keep", false, ("photo.jpg, photo.jpg", "photo.jpg=old, photo (2).jpg=Jan, photo (3).jpg=Feb", "")),
        ("keep", true, ("photo.jpg", "photo.jpg=old, photo (2).jpg=Jan, photo (3).jpg=Feb", "")),
        ("skip", false, ("photo.jpg, photo.jpg", "photo.jpg=old", TWICE.from)),
        ("skip", true, ("photo.jpg", "photo.jpg=old", TWICE.from)),
    ]);
    // The name was free, so the question is about the file that this job has just put there.
    check(Case { name: "the same name twice, and it was free", there: "", ..TWICE }, [
        ("replace", false, ("photo.jpg", "photo.jpg=Feb", "")),
        ("replace", true, ("photo.jpg", "photo.jpg=Jan, photo (2).jpg=Feb", "")),
        ("keep", false, ("photo.jpg", "photo.jpg=Jan, photo (2).jpg=Feb", "")),
        ("keep", true, ("photo.jpg", "photo.jpg=Jan, photo (2).jpg=Feb", "")),
        ("skip", false, ("photo.jpg", "photo.jpg=Jan", "Feb/photo.jpg=Feb")),
        ("skip", true, ("photo.jpg", "photo.jpg=Jan", "Feb/photo.jpg=Feb")),
    ]);
}

#[test]
fn b87_table_folders_that_merge() {
    let both = "Jan/Trip/photo.jpg=Jan, Feb/Trip/photo.jpg=Feb";
    check(Case { name: "two folders into one that is there", from: both, sources: &["Jan/Trip", "Feb/Trip"], there: "Trip/photo.jpg=old", meanwhile: "" }, [
        ("replace", false, ("photo.jpg, photo.jpg", "Trip/photo.jpg=Feb", "")),
        ("replace", true, ("photo.jpg", "Trip/photo.jpg=Jan, Trip/photo (2).jpg=Feb", "")),
        ("keep", false, ("photo.jpg, photo.jpg", "Trip/photo.jpg=old, Trip/photo (2).jpg=Jan, Trip/photo (3).jpg=Feb", "")),
        ("keep", true, ("photo.jpg", "Trip/photo.jpg=old, Trip/photo (2).jpg=Jan, Trip/photo (3).jpg=Feb", "")),
        ("skip", false, ("photo.jpg, photo.jpg", "Trip/photo.jpg=old", both)),
        ("skip", true, ("photo.jpg", "Trip/photo.jpg=old", both)),
    ]);
    // The first folder goes there whole, with everything in it.
    let from = "a.txt=new a, Jan/Trip/photo.jpg=Jan, Feb/Trip/photo.jpg=Feb";
    check(Case { name: "two folders into a new one", from, sources: &["a.txt", "Jan/Trip", "Feb/Trip"], there: "a.txt=old a", meanwhile: "" }, [
        ("replace", false, ("a.txt, photo.jpg", "a.txt=new a, Trip/photo.jpg=Feb", "")),
        ("replace", true, ("a.txt", "a.txt=new a, Trip/photo.jpg=Jan, Trip/photo (2).jpg=Feb", "")),
        ("keep", false, ("a.txt, photo.jpg", "a.txt=old a, a (2).txt=new a, Trip/photo.jpg=Jan, Trip/photo (2).jpg=Feb", "")),
        ("keep", true, ("a.txt", "a.txt=old a, a (2).txt=new a, Trip/photo.jpg=Jan, Trip/photo (2).jpg=Feb", "")),
        ("skip", false, ("a.txt, photo.jpg", "a.txt=old a, Trip/photo.jpg=Jan", "a.txt=new a, Feb/Trip/photo.jpg=Feb")),
        ("skip", true, ("a.txt", "a.txt=old a, Trip/photo.jpg=Jan", "a.txt=new a, Feb/Trip/photo.jpg=Feb")),
    ]);
}

#[test]
fn b87_table_a_file_that_is_new_or_changed_meanwhile() {
    for (name, z, there, prefix, sources) in [
        ("a new file meanwhile", "z.txt", "a.txt=old a", "", &["a.txt", "z.txt"][..]),
        ("a changed file meanwhile", "z.txt", "a.txt=old a, z.txt=old z", "", &["a.txt", "z.txt"]),
        ("a new file in a folder that merges", "z.txt", "a.txt=old a, Trip/k.txt=k", "Trip/", &["a.txt", "Trip"]),
        ("a changed file in a folder that merges", "z.txt", "a.txt=old a, Trip/k.txt=k, Trip/z.txt=old z", "Trip/", &["a.txt", "Trip"]),
    ] {
        let keep = |s: String| -> &'static str { s.leak() };
        let from = keep(format!("a.txt=new a, {prefix}{z}=new z"));
        let k = if prefix.is_empty() { "" } else { ", Trip/k.txt=k" };
        let case = Case { name, from, sources, there, meanwhile: keep(format!("{prefix}z.txt=theirs")) };
        let end = |a: &str, z: &str| keep(format!("{a}, {}{k}", z.replace("z ", &format!("{prefix}z ")).replace("z.txt", &format!("{prefix}z.txt"))));
        check(case, [
            ("replace", false, ("a.txt, z.txt", end("a.txt=new a", "z.txt=new z"), "")),
            // Asked again for this one, and kept beside.
            ("replace", true, ("a.txt, z.txt", end("a.txt=new a", "z.txt=theirs, z (2).txt=new z"), "")),
            ("keep", false, ("a.txt, z.txt", end("a.txt=old a, a (2).txt=new a", "z.txt=theirs, z (2).txt=new z"), "")),
            ("keep", true, ("a.txt", end("a.txt=old a, a (2).txt=new a", "z.txt=theirs, z (2).txt=new z"), "")),
            ("skip", false, ("a.txt, z.txt", end("a.txt=old a", "z.txt=theirs"), from)),
            ("skip", true, ("a.txt", end("a.txt=old a", "z.txt=theirs"), from)),
        ]);
    }
    // The file whose copy is on its way.
    let case = Case { name: "changed during its own copy", from: "a.txt=new a", sources: &["a.txt"], there: "a.txt=old a", meanwhile: "a.txt=theirs" };
    check(case, [
        ("replace", false, ("a.txt, a.txt", "a.txt=new a", "")),
        ("replace", true, ("a.txt, a.txt", "a.txt=theirs, a (2).txt=new a", "")),
        ("keep", false, ("a.txt", "a.txt=theirs, a (2).txt=new a", "")),
        ("keep", true, ("a.txt", "a.txt=theirs, a (2).txt=new a", "")),
        ("skip", false, ("a.txt", "a.txt=theirs", "a.txt=new a")),
        ("skip", true, ("a.txt", "a.txt=theirs", "a.txt=new a")),
    ]);
}

/// Windows takes Photo.jpg and photo.JPG for the same name. Elsewhere they are two, and nothing is asked.
#[cfg(windows)]
#[test]
fn b87_table_names_that_differ_only_in_capital_letters() {
    let case = Case { name: "capital letters", from: "Jan/Photo.jpg=Jan, Feb/photo.JPG=Feb", sources: &["Jan/Photo.jpg", "Feb/photo.JPG"], ..TWICE };
    for op in ["copy", "move"] {
        for (choice, there) in [("replace", "photo.jpg=Jan, photo (2).jpg=Feb"), ("keep", "photo.jpg=old, photo (2).jpg=Jan, photo (3).jpg=Feb"), ("skip", "photo.jpg=old")] {
            let (asked, got, _) = run(op, &case, choice, true, false);
            let got: BTreeMap<String, String> = got.into_iter().map(|(name, text)| (name.to_lowercase(), text)).collect();
            assert_eq!((asked.as_str(), got), ("Photo.jpg", read(there)), "{op}, {choice}");
        }
    }
}

/// A search shows a file of the folder itself too. It is one of the chosen files, so "Replace" for all doesn't replace it with another one.
#[test]
fn b87_table_a_chosen_file_that_is_there_already() {
    for sources in [&["Jan/photo.jpg", "Saved/photo.jpg"][..], &["Saved/photo.jpg", "Jan/photo.jpg"]] {
        let case = Case { name: "one of them lies there already", from: "Jan/photo.jpg=Jan", sources, ..TWICE };
        for (op, count) in [("copy", 3), ("move", 2)] {
            let (asked, there, _) = run(op, &case, "replace", true, false);
            assert_eq!((asked.as_str(), there["photo.jpg"].as_str(), there.len()), ("photo.jpg", "old", count), "{op}: {there:?}");
            assert!(there.values().any(|text| text == "Jan"), "{op}: {there:?}");
        }
    }
}

/// The name that "Keep both" has chosen is taken before the copy is finished: the next number, and nothing is replaced.
#[test]
fn b87_table_the_number_of_keep_both_is_taken_meanwhile() {
    let case = Case { name: "a (2).txt", from: "a.txt=new a", sources: &["a.txt"], there: "a.txt=old a", meanwhile: "a (2).txt=theirs" };
    for all in [false, true] {
        assert_eq!(run("copy", &case, "keep", all, false).1, read("a.txt=old a, a (2).txt=theirs, a (3).txt=new a"));
    }
}
