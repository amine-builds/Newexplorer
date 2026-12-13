//! A small log file beside config.json (`companion.log`), so a failure on someone's PC shows its
//! cause afterwards: start-up, ports that couldn't be opened, PIN checks and the Wi-Fi link.
//! It never records a PIN, token or file name. It starts over at about 1 MB, keeping the old one
//! as `companion.old.log`.

use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::PathBuf;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

const MAX_BYTES: u64 = 1024 * 1024;

static LOCK: Mutex<()> = Mutex::new(());

/// Where the log goes: beside config.json.
pub fn path() -> PathBuf {
    crate::config::AppConfig::default_config_path().with_file_name("companion.log")
}

/// Adds one line, with the time in UTC. Errors are ignored: the log must never stop the engine.
pub fn log(line: &str) {
    let _guard = LOCK.lock().unwrap_or_else(|p| p.into_inner());
    let file = path();
    if let Some(dir) = file.parent() {
        let _ = fs::create_dir_all(dir);
    }
    if fs::metadata(&file).map(|m| m.len() > MAX_BYTES).unwrap_or(false) {
        let _ = fs::rename(&file, file.with_file_name("companion.old.log"));
    }
    if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&file) {
        let one_line = line.replace(['\r', '\n'], " ");
        let _ = writeln!(f, "{} [{}] {}", utc_now(), std::process::id(), one_line);
    }
}

fn utc_now() -> String {
    let secs = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
    let (days, rem) = (secs / 86_400, secs % 86_400);
    let (y, m, d) = civil_from_days(days as i64);
    format!("{y:04}-{m:02}-{d:02} {:02}:{:02}:{:02}Z", rem / 3600, rem % 3600 / 60, rem % 60)
}

/// Days since 1970-01-01 to a calendar date (Howard Hinnant's algorithm).
fn civil_from_days(z: i64) -> (i64, u32, u32) {
    let z = z + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z.rem_euclid(146_097);
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = (doy - (153 * mp + 2) / 5 + 1) as u32;
    let m = if mp < 10 { mp + 3 } else { mp - 9 } as u32;
    let y = yoe + era * 400 + if m <= 2 { 1 } else { 0 };
    (y, m, d)
}

#[cfg(test)]
mod tests {
    use super::civil_from_days;

    #[test]
    fn dates_come_out_right() {
        assert_eq!(civil_from_days(0), (1970, 1, 1));
        assert_eq!(civil_from_days(20_800), (2026, 12, 13));
        assert_eq!(civil_from_days(11_016), (2000, 2, 29));
    }
}
