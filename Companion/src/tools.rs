//! Build 62: two tools in the PC app's ⋯ menu.
//! - Compare folders: what is only on one side, and what differs (size or date), between the
//!   folders the two panes show, looking inside subfolders.
//! - Find duplicate files: files with the same contents in a folder and its subfolders, found by
//!   size first, then the first 64 KB, then the whole file (SHA-256). It runs as a job.

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::crypto::Sha256;
use crate::jobs::{Job, SharedJobs};
use crate::pc_files::{entry_hidden, is_temp, shown, Reply};

const MAX_ITEMS: usize = 300_000;
const LIST_MAX: usize = 3_000;

#[derive(Clone)]
struct Item {
    rel: String,
    path: PathBuf,
    dir: bool,
    size: u64,
    mtime: u64,
}

pub(crate) fn secs(m: &fs::Metadata) -> u64 {
    m.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_secs()).unwrap_or(0)
}

/// Everything below `root` (not following link folders), keyed by lower-case relative path.
/// Hidden and system items are left out, as the panes leave them out.
fn walk(root: &Path, deadline: Instant, stop: &dyn Fn() -> bool) -> (Vec<Item>, bool) {
    let mut out = Vec::new();
    let mut stack = vec![(root.to_path_buf(), String::new())];
    let mut cut = false;
    while let Some((dir, rel)) = stack.pop() {
        if Instant::now() > deadline || out.len() >= MAX_ITEMS || stop() {
            cut = true;
            break;
        }
        let Ok(rd) = fs::read_dir(&dir) else { continue };
        for e in rd.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            let path = e.path();
            let Ok(meta) = fs::metadata(&path) else { continue };
            if is_temp(&name) || entry_hidden(&path, &meta, &name) {
                continue;
            }
            let link = fs::symlink_metadata(&path).map(|m| m.file_type().is_symlink()).unwrap_or(false);
            let r = if rel.is_empty() { name.clone() } else { format!("{rel}\\{name}") };
            let dir = meta.is_dir();
            out.push(Item { rel: r.clone(), path: path.clone(), dir, size: if dir { 0 } else { meta.len() }, mtime: secs(&meta) });
            if dir && !link {
                stack.push((path, r));
            }
        }
    }
    (out, cut)
}

fn parent_key(rel: &str) -> Option<String> {
    rel.rsplit_once('\\').map(|(p, _)| p.to_lowercase())
}

/// Compares two folders, subfolders included.
pub fn compare(a: &Path, b: &Path, budget: Duration) -> Result<Value, Reply> {
    for p in [a, b] {
        if !p.is_dir() {
            return Err(Reply::err(404, format!("“{}” isn't a folder that's there now.", shown(p))));
        }
    }
    let deadline = Instant::now() + budget;
    let (la, ca) = walk(a, deadline, &|| false);
    let (lb, cb) = walk(b, deadline, &|| false);
    let ma: HashMap<String, &Item> = la.iter().map(|i| (i.rel.to_lowercase(), i)).collect();
    let mb: HashMap<String, &Item> = lb.iter().map(|i| (i.rel.to_lowercase(), i)).collect();
    // Only the topmost missing item is listed: a folder missing on the other side covers its contents.
    fn only<'a>(mine: &HashMap<String, &'a Item>, other: &HashMap<String, &'a Item>) -> Vec<&'a Item> {
        let mut v: Vec<&'a Item> = mine
            .iter()
            .filter(|(k, _)| !other.contains_key(*k))
            .filter(|(k, _)| parent_key(k).map(|p| other.contains_key(&p)).unwrap_or(true))
            .map(|(_, i)| *i)
            .collect();
        v.sort_by(|x, y| x.rel.to_lowercase().cmp(&y.rel.to_lowercase()));
        v
    }
    let oa = only(&ma, &mb);
    let ob = only(&mb, &ma);
    let mut differ = Vec::new();
    let mut same = 0usize;
    for (k, x) in &ma {
        let Some(y) = mb.get(k) else { continue };
        let why = if x.dir != y.dir {
            "kind"
        } else if x.dir {
            continue;
        } else if x.size != y.size {
            "size"
        } else if x.mtime.abs_diff(y.mtime) > 2 {
            "date"
        } else {
            same += 1;
            continue;
        };
        differ.push((x.rel.clone(), json!({ "rel": x.rel, "why": why, "dir": x.dir, "a_size": x.size, "b_size": y.size, "a_mtime": x.mtime, "b_mtime": y.mtime })));
    }
    differ.sort_by(|x, y| x.0.to_lowercase().cmp(&y.0.to_lowercase()));
    let item = |i: &&Item| json!({ "rel": i.rel, "dir": i.dir, "size": i.size, "mtime": i.mtime });
    Ok(json!({
        "a": shown(a),
        "b": shown(b),
        "only_a": oa.iter().take(LIST_MAX).map(item).collect::<Vec<_>>(),
        "only_b": ob.iter().take(LIST_MAX).map(item).collect::<Vec<_>>(),
        "differ": differ.into_iter().take(LIST_MAX).map(|d| d.1).collect::<Vec<_>>(),
        "counts": { "only_a": oa.len(), "only_b": ob.len(), "same": same },
        "truncated": ca || cb,
    }))
}

fn hash_file(path: &Path, limit: Option<u64>, job: Option<&Job>) -> io::Result<String> {
    let mut f = File::open(path)?;
    let mut h = Sha256::new();
    let mut buf = vec![0u8; 256 * 1024];
    let mut left = limit.unwrap_or(u64::MAX);
    while left > 0 {
        if let Some(j) = job {
            j.checkpoint().map_err(|_| crate::pc_files::stop_err())?;
        }
        let want = buf.len().min(left.min(usize::MAX as u64) as usize);
        let n = f.read(&mut buf[..want])?;
        if n == 0 {
            break;
        }
        h.update(&buf[..n]);
        left -= n as u64;
        if limit.is_none() {
            if let Some(j) = job {
                j.add_bytes(n as u64);
            }
        }
    }
    Ok(h.finalize_hex())
}

/// Groups of files with the same contents. `job` reports progress and can stop it.
pub fn find_duplicates(root: &Path, job: Option<&Job>) -> io::Result<Value> {
    let stop = || job.map(|j| j.checkpoint().is_err()).unwrap_or(false);
    let at = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let (all, cut) = walk(root, Instant::now() + Duration::from_secs(120), &stop);
    if stop() {
        return Err(crate::pc_files::stop_err());
    }
    let files: Vec<Item> = all.into_iter().filter(|i| !i.dir && i.size > 0).collect();
    let checked = files.len();
    let mut by_size: HashMap<u64, Vec<Item>> = HashMap::new();
    for f in files {
        by_size.entry(f.size).or_default().push(f);
    }
    let mut groups: Vec<Vec<Item>> = by_size.into_values().filter(|g| g.len() > 1).collect();
    // The first 64 KB rules out most look-alikes quickly.
    let mut next = Vec::new();
    for g in groups.drain(..) {
        let mut by_head: HashMap<String, Vec<Item>> = HashMap::new();
        for f in g {
            if let Some(j) = job {
                j.checkpoint().map_err(|_| crate::pc_files::stop_err())?;
            }
            if let Ok(h) = hash_file(&f.path, Some(64 * 1024), job) {
                by_head.entry(h).or_default().push(f);
            }
        }
        next.extend(by_head.into_values().filter(|g| g.len() > 1));
    }
    let count: usize = next.iter().map(Vec::len).sum();
    let total: u64 = next.iter().flatten().filter(|f| f.size > 64 * 1024).map(|f| f.size).sum();
    if let Some(j) = job {
        j.set_totals(count, total);
    }
    let mut done = 0usize;
    let mut out: Vec<Vec<Item>> = Vec::new();
    for g in next {
        if g[0].size <= 64 * 1024 {
            // The first 64 KB was the whole file.
            done += g.len();
            out.push(g);
            continue;
        }
        let mut by_full: HashMap<String, Vec<Item>> = HashMap::new();
        for f in g {
            done += 1;
            if let Some(j) = job {
                j.set_item(f.path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default().as_str(), done);
            }
            match hash_file(&f.path, None, job) {
                Ok(h) => by_full.entry(h).or_default().push(f),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => return Err(e),
                Err(_) => {}
            }
        }
        out.extend(by_full.into_values().filter(|g| g.len() > 1));
    }
    out.sort_by(|x, y| ((y.len() as u64 - 1) * y[0].size).cmp(&((x.len() as u64 - 1) * x[0].size)));
    let wasted: u64 = out.iter().map(|g| (g.len() as u64 - 1) * g[0].size).sum();
    let groups_json: Vec<Value> = out
        .iter()
        .take(1_000)
        .map(|g| {
            let mut g = g.clone();
            g.sort_by(|a, b| b.mtime.cmp(&a.mtime));
            json!({
                "size": g[0].size,
                "files": g.iter().map(|f| json!({
                    "path": shown(&f.path),
                    "name": f.path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default(),
                    "folder": f.path.parent().map(shown).unwrap_or_default(),
                    "mtime": f.mtime,
                })).collect::<Vec<_>>(),
            })
        })
        .collect();
    // Build 84: `at` is when the search began. A file from that moment can change again without a new date.
    Ok(json!({ "root": shown(root), "at": at, "groups": groups_json, "group_count": out.len(), "wasted": wasted, "checked": checked, "truncated": cut || out.len() > 1_000 }))
}

pub fn start_duplicates(jobs: &SharedJobs, root: PathBuf) -> Result<Value, Reply> {
    if !root.is_dir() {
        return Err(Reply::err(404, "That folder isn't there any more."));
    }
    let name = root.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_else(|| shown(&root));
    let job = jobs.start("dupes", &format!("Finding duplicates in “{name}”"));
    job.set_item("Looking at files…", 0);
    let id = job.id.clone();
    thread::spawn(move || match find_duplicates(&root, Some(&job)) {
        Ok(v) => job.finish_ok(v.to_string()),
        Err(_) if job.cancelled() => job.finish_cancelled(),
        Err(e) => job.finish_err(&format!("Couldn't finish: {e}")),
    });
    Ok(json!({ "id": id }))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tmp(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("nx-tools-{tag}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&d);
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn compare_lists_each_side_and_differences() {
        let d = tmp("cmp");
        let (a, b) = (d.join("a"), d.join("b"));
        fs::create_dir_all(a.join("only_here/sub")).unwrap();
        fs::create_dir_all(&b).unwrap();
        fs::write(a.join("only_here/sub/x.txt"), "x").unwrap();
        fs::write(a.join("same.txt"), "same").unwrap();
        fs::write(b.join("same.txt"), "same").unwrap();
        let t = fs::metadata(a.join("same.txt")).unwrap().modified().unwrap();
        File::options().write(true).open(b.join("same.txt")).unwrap().set_modified(t).unwrap();
        fs::write(a.join("changed.txt"), "one").unwrap();
        fs::write(b.join("changed.txt"), "three").unwrap();
        fs::write(b.join("new.txt"), "n").unwrap();
        let v = compare(&a, &b, Duration::from_secs(10)).unwrap();
        let rels = |k: &str| v[k].as_array().unwrap().iter().map(|x| x["rel"].as_str().unwrap().to_string()).collect::<Vec<_>>();
        assert_eq!(rels("only_a"), vec!["only_here"]);
        assert_eq!(rels("only_b"), vec!["new.txt"]);
        assert_eq!(rels("differ"), vec!["changed.txt"]);
        assert_eq!(v["differ"][0]["why"], "size");
        assert_eq!(v["counts"]["same"], 1);
    }

    #[test]
    fn duplicates_need_the_same_contents() {
        let d = tmp("dup");
        fs::create_dir_all(d.join("x")).unwrap();
        let big: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
        let mut other = big.clone();
        *other.last_mut().unwrap() ^= 1;
        fs::write(d.join("one.bin"), &big).unwrap();
        fs::write(d.join("x/two.bin"), &big).unwrap();
        fs::write(d.join("x/near.bin"), &other).unwrap();
        fs::write(d.join("a.txt"), "hi").unwrap();
        fs::write(d.join("x/b.txt"), "hi").unwrap();
        fs::write(d.join("c.txt"), "ho").unwrap();
        let v = find_duplicates(&d, None).unwrap();
        assert_eq!(v["group_count"], 2);
        let g0: Vec<&str> = v["groups"][0]["files"].as_array().unwrap().iter().map(|f| f["name"].as_str().unwrap()).collect();
        assert_eq!(g0.len(), 2);
        assert!(g0.contains(&"one.bin") && g0.contains(&"two.bin"));
        assert_eq!(v["wasted"], 200_000 + 2);
        assert!(v["at"].as_u64().unwrap() > 1_700_000_000);
    }
}
