//! Companion self-update pushed by NewExplorer on iPhone (`POST /_nx/v1/companion/update`).
//!
//! The iPhone app carries the Windows Companion built in the same CI run. It may only push it over
//! the USB cable: those requests reach the Fast Companion server through the Companion's own cable part
//! (`Road::Cable`), and requests on every other way are refused. Before anything is
//! replaced the upload must be newer or another named build of this version, match its SHA-256, be a 64-bit Windows
//! executable and carry the `NewExplorerCompanion/<version>` marker of the version it claims.
//! The running `.exe` is renamed to `.exe.old` (Windows allows renaming a running program), the new
//! file takes its name, the new Companion starts and the old one quits. The new one waits for the old
//! process to end before it opens its ports, and deletes `.exe.old` once it is listening.

use std::ffi::OsString;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::Duration;

use crate::crypto::generate_hex_id;

/// Largest upload accepted as a Companion executable.
pub const MAX_UPDATE_BYTES: u64 = 64 * 1024 * 1024;
/// Every Companion binary embeds `NewExplorerCompanion/<version>` (its usbmuxd client name).
pub const MARKER_PREFIX: &str = "NewExplorerCompanion/";

#[derive(Debug, Clone)]
pub struct SelfUpdateTarget {
    /// The executable file the update replaces.
    pub exe_path: PathBuf,
    /// Start the new Companion and quit this one after a successful install.
    pub relaunch: bool,
    #[cfg(test)]
    pub test_build: Option<&'static str>,
}

impl SelfUpdateTarget {
    /// The running Companion on Windows. Other platforms don't take updates from the phone.
    pub fn production() -> Option<Self> {
        #[cfg(windows)]
        {
            std::env::current_exe().ok().map(|exe_path| Self {
                exe_path,
                relaunch: true,
                #[cfg(test)]
                test_build: None,
            })
        }
        #[cfg(not(windows))]
        {
            None
        }
    }

    pub fn running_build(&self) -> &'static str {
        #[cfg(test)]
        if let Some(name) = self.test_build { return name; }
        build_name()
    }

    pub fn different_build(&self, version: &str, name: &str) -> bool {
        let current = self.running_build();
        name != current && named_version(current) == Some(version) && named_version(name) == Some(version)
    }

    pub fn old_path(&self) -> PathBuf {
        with_suffix(&self.exe_path, ".old")
    }

    pub fn staging_path(&self) -> io::Result<PathBuf> {
        let id = generate_hex_id()?;
        Ok(with_suffix(&self.exe_path, &format!(".update-{id}.tmp")))
    }
}

fn with_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut raw: OsString = path.as_os_str().to_os_string();
    raw.push(suffix);
    PathBuf::from(raw)
}

/// An update refused with an HTTP status and a message for the person updating.
#[derive(Debug)]
pub enum UpdateError {
    Rejected(u16, String),
}

/// `major.minor.patch` with numeric parts only.
pub fn parse_version(raw: &str) -> Option<[u64; 3]> {
    let mut parts = raw.trim().split('.');
    let mut out = [0u64; 3];
    for slot in out.iter_mut() {
        let part = parts.next()?;
        if part.is_empty() || !part.bytes().all(|b| b.is_ascii_digit()) {
            return None;
        }
        *slot = part.parse().ok()?;
    }
    if parts.next().is_some() {
        return None;
    }
    Some(out)
}

/// True when `candidate` is a strictly newer version than `current`.
pub fn is_newer(candidate: &str, current: &str) -> bool {
    match (parse_version(candidate), parse_version(current)) {
        (Some(a), Some(b)) => a > b,
        _ => false,
    }
}

/// Keep the numeric compatibility marker separate. The phone reads this second marker from the EXE.
static BUILD: &str = concat!("NXCompanionBuild[", env!("NX_BUILD_NAME"), "]");

pub fn build_name() -> &'static str {
    let name = &BUILD["NXCompanionBuild[".len()..BUILD.len()-1];
    if named_version(name).is_some() { name } else { crate::server::COMPANION_VERSION }
}

/// Only the fixed build formats may be displayed or written to a report.
pub fn named_version(name: &str) -> Option<&str> {
    let (version, suffix) = name.rsplit_once('.')?;
    if version.trim() != version || version.len() > 20 || parse_version(version).is_none() { return None; }
    let (code, rest) = suffix.split_at_checked(7)?;
    if !code.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()) { return None; }
    if !rest.is_empty() {
        let count = rest.strip_prefix("-changed").unwrap_or(rest).strip_prefix("-laptop")?;
        if count.len() > 5 || !count.bytes().all(|c| c.is_ascii_digit()) { return None; }
    }
    Some(version)
}

/// Accept exactly one well-formed build marker. A prefix constant in the executable is not a marker.
pub fn embedded_build(bytes: &[u8]) -> Option<&str> {
    let mut result = None;
    let prefix = b"NXCompanionBuild[";
    let mut tail = bytes;
    while let Some(pos) = find(tail, prefix) {
        tail = &tail[pos + prefix.len()..];
        let sample = &tail[..tail.len().min(64)];
        if let Some(end) = sample.iter().position(|b| *b == b']') {
            if let Ok(name) = std::str::from_utf8(&sample[..end]) {
                if named_version(name).is_some() && result.replace(name).is_some() { return None; }
            }
        }
    }
    result
}

/// A 64-bit (x86-64) Windows PE executable.
pub fn is_windows_x64_exe(bytes: &[u8]) -> bool {
    if bytes.len() < 0x40 || &bytes[..2] != b"MZ" {
        return false;
    }
    let offset = u32::from_le_bytes([bytes[0x3C], bytes[0x3D], bytes[0x3E], bytes[0x3F]]) as usize;
    let Some(end) = offset.checked_add(6) else {
        return false;
    };
    if end > bytes.len() {
        return false;
    }
    &bytes[offset..offset + 4] == b"PE\0\0"
        && u16::from_le_bytes([bytes[offset + 4], bytes[offset + 5]]) == 0x8664
}

/// The binary names itself `NewExplorerCompanion/<version>` and that exact version (1.0.4 doesn't
/// match 1.0.41).
pub fn contains_marker(bytes: &[u8], version: &str) -> bool {
    let needle = format!("{MARKER_PREFIX}{version}");
    let needle = needle.as_bytes();
    if needle.len() > bytes.len() {
        return false;
    }
    let mut start = 0usize;
    while let Some(pos) = find(&bytes[start..], needle) {
        let at = start + pos;
        let next = bytes.get(at + needle.len()).copied();
        if !matches!(next, Some(b'0'..=b'9') | Some(b'.')) {
            return true;
        }
        start = at + 1;
    }
    false
}

fn find(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    if needle.is_empty() || needle.len() > haystack.len() {
        return None;
    }
    let first = needle[0];
    let last_start = haystack.len() - needle.len();
    let mut i = 0usize;
    while i <= last_start {
        if haystack[i] == first && &haystack[i..i + needle.len()] == needle {
            return Some(i);
        }
        i += 1;
    }
    None
}

/// Checks a fully received upload before it may replace the Companion.
pub fn validate_upload(
    bytes: &[u8],
    claimed_version: &str,
    expected_sha256: &str,
    actual_sha256: &str,
) -> Result<(), UpdateError> {
    if !actual_sha256.eq_ignore_ascii_case(expected_sha256.trim()) {
        return Err(UpdateError::Rejected(
            400,
            "The update didn't arrive intact (SHA-256 mismatch). Try again.".to_string(),
        ));
    }
    if !is_windows_x64_exe(bytes) {
        return Err(UpdateError::Rejected(
            400,
            "The update isn't a 64-bit Windows program.".to_string(),
        ));
    }
    if !contains_marker(bytes, claimed_version) {
        return Err(UpdateError::Rejected(
            400,
            format!("The update isn't NewExplorer Companion {claimed_version}."),
        ));
    }
    Ok(())
}

/// Put the staged file in place of the Companion executable, keeping the old one as `.exe.old`.
/// If the swap fails halfway, the old executable gets its name back.
pub fn install(target: &SelfUpdateTarget, staged: &Path) -> io::Result<()> {
    let mut old = target.old_path();
    if old.exists() && fs::remove_file(&old).is_err() {
        // A previous .old is still in use; keep it and park this one under a unique name.
        old = with_suffix(&old, &format!("-{}", generate_hex_id()?));
    }
    let had_exe = target.exe_path.exists();
    if had_exe {
        fs::rename(&target.exe_path, &old)?;
    }
    if let Err(e) = fs::rename(staged, &target.exe_path) {
        if had_exe {
            let _ = fs::rename(&old, &target.exe_path);
        }
        return Err(e);
    }
    Ok(())
}

/// Remove what an earlier update left: the previous executable and interrupted uploads.
pub fn cleanup_after_update(target: &SelfUpdateTarget) {
    let Some(dir) = target.exe_path.parent() else {
        return;
    };
    let Some(name) = target.exe_path.file_name().map(|n| n.to_string_lossy().into_owned()) else {
        return;
    };
    let Ok(entries) = fs::read_dir(dir) else {
        return;
    };
    for entry in entries.flatten() {
        let file = entry.file_name().to_string_lossy().into_owned();
        let leftover = file == format!("{name}.old")
            || file.starts_with(&format!("{name}.old-"))
            || (file.starts_with(&format!("{name}.update-")) && file.ends_with(".tmp"));
        if leftover {
            let _ = fs::remove_file(entry.path());
        }
    }
}

/// Wait until the Companion this one replaced has quit (it still holds the ports).
pub fn wait_for_process_exit(pid: u32, timeout: Duration) {
    #[cfg(windows)]
    {
        #[link(name = "kernel32")]
        extern "system" {
            fn OpenProcess(access: u32, inherit: i32, pid: u32) -> isize;
            fn WaitForSingleObject(handle: isize, millis: u32) -> u32;
            fn CloseHandle(handle: isize) -> i32;
        }
        const SYNCHRONIZE: u32 = 0x0010_0000;
        unsafe {
            let handle = OpenProcess(SYNCHRONIZE, 0, pid);
            if handle != 0 {
                WaitForSingleObject(handle, timeout.as_millis().min(u32::MAX as u128) as u32);
                CloseHandle(handle);
            }
        }
    }
    #[cfg(not(windows))]
    {
        let _ = pid;
        thread::sleep(timeout.min(Duration::from_millis(500)));
    }
}

/// Arguments for the new Companion: the same as this one, without a browser window, told which
/// process to wait for.
#[cfg_attr(not(windows), allow(dead_code))]
pub fn relaunch_arguments(current: &[String], pid: u32) -> Vec<String> {
    let mut args = Vec::with_capacity(current.len() + 3);
    let mut skip_next = false;
    for arg in current {
        if skip_next {
            skip_next = false;
            continue;
        }
        if arg == "--after-update" {
            skip_next = true;
            continue;
        }
        args.push(arg.clone());
    }
    if !args.iter().any(|a| a == "--no-browser" || a == "--background") {
        args.push("--no-browser".to_string());
    }
    args.push("--after-update".to_string());
    args.push(pid.to_string());
    args
}

/// After the response went out: start the new Companion, then quit this one. Build 84: a deletion of the window ends
/// first, because the new Companion waits only 20 seconds for this one.
pub fn schedule_restart(target: SelfUpdateTarget) {
    if !target.relaunch {
        return;
    }
    crate::window_delete::DELETIONS.close();
    thread::spawn(move || {
        thread::sleep(Duration::from_millis(700));
        if start_after_deletions(&crate::window_delete::DELETIONS, crate::window_delete::REST, || spawn_new_companion(&target)).is_ok() {
            crate::windows_tray::request_exit();
            thread::sleep(Duration::from_secs(4));
            crate::ending::says(crate::ending::Why::Update);
            std::process::exit(0);
        }
    });
}

/// `deletions` are closed already. They wait for the running ones and rest, and only then `start` comes. When it fails,
/// this Companion goes on, and so does its Delete.
fn start_after_deletions(deletions: &crate::window_delete::Deletions, rest: Duration, start: impl FnOnce() -> io::Result<()>) -> io::Result<()> {
    deletions.settle(rest);
    let started = start();
    if started.is_err() {
        deletions.open_again();
    }
    started
}

#[cfg(windows)]
fn spawn_new_companion(target: &SelfUpdateTarget) -> io::Result<()> {
    use std::os::windows::process::CommandExt;
    use std::process::{Command, Stdio};
    const DETACHED_PROCESS: u32 = 0x0000_0008;
    const CREATE_NEW_PROCESS_GROUP: u32 = 0x0000_0200;
    let current: Vec<String> = std::env::args().skip(1).collect();
    Command::new(&target.exe_path)
        .args(relaunch_arguments(&current, std::process::id()))
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(DETACHED_PROCESS | CREATE_NEW_PROCESS_GROUP)
        .spawn()
        .map(|_| ())
}

#[cfg(not(windows))]
fn spawn_new_companion(_target: &SelfUpdateTarget) -> io::Result<()> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "Restarting after an update is only supported on Windows.",
    ))
}

// ---------------------------------------------------------------------------------------------
// Build 57: the Companion installs in C:\Program Files, which the engine (running as the user)
// can't write. The update then waits in the user's settings folder while Windows asks for
// administrator rights; only the elevated helper swaps the file, and the engine that is already
// running as the user starts the new one, so the new Companion never runs as administrator.
// ---------------------------------------------------------------------------------------------

/// Runs this Companion as the elevated helper that swaps in an update:
/// `--apply-update "<staged file>" <version> <sha256>`.
pub const APPLY_UPDATE_ARG: &str = "--apply-update";
/// How long the PC waits for someone to answer the administrator prompt.
pub const ELEVATION_WAIT: Duration = Duration::from_secs(120);

/// What came of asking Windows for administrator rights to install an update.
#[derive(Debug, PartialEq, Eq)]
pub enum Elevation {
    Installed,
    /// No was clicked on the administrator prompt.
    #[cfg_attr(not(windows), allow(dead_code))]
    Declined,
    /// Nobody answered within [`ELEVATION_WAIT`].
    NoAnswer,
    Failed(String),
}

/// True when this user can't create files beside the Companion (an install in Program Files).
pub fn needs_elevation(target: &SelfUpdateTarget) -> bool {
    let Ok(probe) = target.staging_path() else {
        return false;
    };
    match fs::OpenOptions::new().write(true).create_new(true).open(&probe) {
        Ok(_) => {
            let _ = fs::remove_file(&probe);
            false
        }
        Err(e) => e.kind() == io::ErrorKind::PermissionDenied,
    }
}

/// Where an update waits for the administrator prompt: `%APPDATA%\NewExplorer\update`.
pub fn user_staging_path() -> io::Result<PathBuf> {
    let dir = crate::config::AppConfig::default_config_path().with_file_name("update");
    fs::create_dir_all(&dir)?;
    Ok(dir.join(format!("newexplorer-companion-{}.exe.tmp", generate_hex_id()?)))
}

/// The helper's command line (after the program name).
pub fn apply_update_arguments(staged: &Path, version: &str, sha256: &str) -> String {
    format!("{APPLY_UPDATE_ARG} \"{}\" {version} {sha256}", staged.display())
}

/// The elevated helper. Its exit code: 0 installed, 2 the staged file is gone (the PC stopped
/// waiting, so nothing may change), 1 refused or failed.
pub fn apply_update_main(args: &[String]) -> i32 {
    let (Some(staged), Some(version), Some(sha256)) = (args.first(), args.get(1), args.get(2)) else {
        return 1;
    };
    let Some(target) = SelfUpdateTarget::production() else {
        return 1;
    };
    let code = match apply_staged(&target, Path::new(staged), version, sha256, crate::server::COMPANION_VERSION) {
        Ok(()) => 0,
        Err(code) => code,
    };
    crate::nxlog::log(&format!("Update: administrator helper finished with code {code}"));
    code
}

/// Checks the staged update again, because it waited in a folder the user can write, then swaps
/// it in. The bytes are read once, so what was checked is what gets installed.
pub fn apply_staged(
    target: &SelfUpdateTarget,
    staged: &Path,
    version: &str,
    sha256: &str,
    current_version: &str,
) -> Result<(), i32> {
    let bytes = match fs::read(staged) {
        Ok(b) => b,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Err(2),
        Err(_) => return Err(1),
    };
    if bytes.len() as u64 > MAX_UPDATE_BYTES { return Err(1); }
    if !is_newer(version, current_version)
        && !(version == current_version && embedded_build(&bytes).is_some_and(|name| target.different_build(version, name))) {
        return Err(1);
    }
    let mut hasher = crate::crypto::Sha256::new();
    hasher.update(&bytes);
    if validate_upload(&bytes, version, sha256, &hasher.finalize_hex()).is_err() {
        return Err(1);
    }
    let beside = target.staging_path().map_err(|_| 1)?;
    if fs::write(&beside, &bytes).is_err() {
        let _ = fs::remove_file(&beside);
        return Err(1);
    }
    if install(target, &beside).is_err() {
        let _ = fs::remove_file(&beside);
        return Err(1);
    }
    let _ = fs::remove_file(staged);
    Ok(())
}

/// Saves the checked update in the user's folder, asks Windows for administrator rights and waits
/// up to `wait` for the helper. Unless it installed, the staged file is removed, so a late Yes on
/// the prompt changes nothing.
pub fn install_with_elevation(
    target: &SelfUpdateTarget,
    bytes: &[u8],
    version: &str,
    sha256: &str,
    wait: Duration,
) -> Elevation {
    let staged = match user_staging_path() {
        Ok(p) => p,
        Err(e) => return Elevation::Failed(format!("Couldn't stage the update: {e}")),
    };
    if let Err(e) = fs::write(&staged, bytes) {
        let _ = fs::remove_file(&staged);
        return Elevation::Failed(format!("Couldn't save the update: {e}"));
    }
    let params = apply_update_arguments(&staged, version, sha256);
    let exe = target.exe_path.clone();
    let (tx, rx) = std::sync::mpsc::channel();
    thread::spawn(move || {
        let _ = tx.send(run_elevated_and_wait(&exe, &params));
    });
    let outcome = rx.recv_timeout(wait).unwrap_or(Elevation::NoAnswer);
    if outcome != Elevation::Installed {
        let _ = fs::remove_file(&staged);
    }
    outcome
}

#[cfg(windows)]
fn run_elevated_and_wait(exe: &Path, params: &str) -> Elevation {
    use std::ffi::c_void;
    use std::os::windows::ffi::OsStrExt;
    use std::ptr;

    #[repr(C)]
    struct ShellExecuteInfoW {
        cb_size: u32,
        f_mask: u32,
        hwnd: isize,
        lp_verb: *const u16,
        lp_file: *const u16,
        lp_parameters: *const u16,
        lp_directory: *const u16,
        n_show: i32,
        h_inst_app: isize,
        lp_id_list: *mut c_void,
        lp_class: *const u16,
        hkey_class: isize,
        dw_hot_key: u32,
        h_icon_or_monitor: isize,
        h_process: isize,
    }
    #[link(name = "shell32")]
    extern "system" {
        fn ShellExecuteExW(info: *mut ShellExecuteInfoW) -> i32;
    }
    #[link(name = "ole32")]
    extern "system" {
        fn CoInitializeEx(reserved: *mut c_void, coinit: u32) -> i32;
    }
    #[link(name = "kernel32")]
    extern "system" {
        fn GetLastError() -> u32;
        fn WaitForSingleObject(handle: isize, millis: u32) -> u32;
        fn GetExitCodeProcess(handle: isize, code: *mut u32) -> i32;
        fn CloseHandle(handle: isize) -> i32;
    }
    const SEE_MASK_NOCLOSEPROCESS: u32 = 0x0000_0040;
    const SEE_MASK_NOASYNC: u32 = 0x0000_0100;
    const SEE_MASK_FLAG_NO_UI: u32 = 0x0000_0400;
    const COINIT_APARTMENTTHREADED: u32 = 0x2;
    const COINIT_DISABLE_OLE1DDE: u32 = 0x4;
    const ERROR_CANCELLED: u32 = 1223;
    const WAIT_OBJECT_0: u32 = 0;

    let wide = |s: &std::ffi::OsStr| s.encode_wide().chain(Some(0)).collect::<Vec<u16>>();
    let verb = wide(std::ffi::OsStr::new("runas"));
    let file = wide(exe.as_os_str());
    let args = wide(std::ffi::OsStr::new(params));
    let mut info = ShellExecuteInfoW {
        cb_size: std::mem::size_of::<ShellExecuteInfoW>() as u32,
        f_mask: SEE_MASK_NOCLOSEPROCESS | SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI,
        hwnd: 0,
        lp_verb: verb.as_ptr(),
        lp_file: file.as_ptr(),
        lp_parameters: args.as_ptr(),
        lp_directory: ptr::null(),
        n_show: 0, // SW_HIDE
        h_inst_app: 0,
        lp_id_list: ptr::null_mut(),
        lp_class: ptr::null(),
        hkey_class: 0,
        dw_hot_key: 0,
        h_icon_or_monitor: 0,
        h_process: 0,
    };
    unsafe {
        CoInitializeEx(ptr::null_mut(), COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE);
        if ShellExecuteExW(&mut info) == 0 {
            let err = GetLastError();
            return if err == ERROR_CANCELLED {
                Elevation::Declined
            } else {
                Elevation::Failed(format!("Windows couldn't start the administrator step (error {err})."))
            };
        }
        if info.h_process == 0 {
            return Elevation::Failed("Windows didn't report the administrator step.".to_string());
        }
        let waited = WaitForSingleObject(info.h_process, 60_000);
        let mut code = 1u32;
        let got = GetExitCodeProcess(info.h_process, &mut code);
        CloseHandle(info.h_process);
        if waited != WAIT_OBJECT_0 || got == 0 {
            return Elevation::Failed("The administrator step didn't finish.".to_string());
        }
        match code {
            0 => Elevation::Installed,
            2 => Elevation::NoAnswer,
            _ => Elevation::Failed("The administrator step couldn't replace the Companion.".to_string()),
        }
    }
}

#[cfg(not(windows))]
fn run_elevated_and_wait(_exe: &Path, _params: &str) -> Elevation {
    Elevation::Failed("Administrator rights are only asked for on Windows.".to_string())
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    /// A minimal 64-bit PE image carrying the Companion marker for `version`.
    pub(crate) fn fake_companion_exe(version: &str) -> Vec<u8> {
        let mut bytes = vec![0u8; 0x200];
        bytes[0] = b'M';
        bytes[1] = b'Z';
        bytes[0x3C..0x40].copy_from_slice(&0x80u32.to_le_bytes());
        bytes[0x80..0x84].copy_from_slice(b"PE\0\0");
        bytes[0x84..0x86].copy_from_slice(&0x8664u16.to_le_bytes());
        bytes.extend_from_slice(format!("<string>{MARKER_PREFIX}{version}</string>").as_bytes());
        bytes
    }

    #[test]
    fn versions_compare_numerically_and_reject_garbage() {
        assert_eq!(parse_version("1.0.41"), Some([1, 0, 41]));
        assert_eq!(parse_version(" 2.10.3 "), Some([2, 10, 3]));
        assert_eq!(parse_version("1.0"), None);
        assert_eq!(parse_version("1.0.41.2"), None);
        assert_eq!(parse_version("1.0.x"), None);
        assert_eq!(parse_version("1.-1.0"), None);
        assert!(is_newer("1.0.41", "1.0.40"));
        assert!(is_newer("1.1.0", "1.0.99"));
        assert!(is_newer("1.0.100", "1.0.99"));
        assert!(!is_newer("1.0.40", "1.0.40"));
        assert!(!is_newer("1.0.39", "1.0.40"));
        assert!(!is_newer("garbage", "1.0.40"));
    }

    #[test]
    fn executable_checks_require_pe_x64_and_exact_marker() {
        let exe = fake_companion_exe("1.0.41");
        assert!(is_windows_x64_exe(&exe));
        assert!(contains_marker(&exe, "1.0.41"));
        assert!(!contains_marker(&exe, "1.0.4"));
        assert!(!contains_marker(&exe, "1.0.42"));

        let mut arm = exe.clone();
        arm[0x84..0x86].copy_from_slice(&0xAA64u16.to_le_bytes());
        assert!(!is_windows_x64_exe(&arm));
        assert!(!is_windows_x64_exe(b"MZ"));
        assert!(!is_windows_x64_exe(&[0u8; 512]));
        let mut bad_offset = exe.clone();
        bad_offset[0x3C..0x40].copy_from_slice(&u32::MAX.to_le_bytes());
        assert!(!is_windows_x64_exe(&bad_offset));

        assert!(validate_upload(&exe, "1.0.41", "ABC", "abc").is_ok());
        assert!(matches!(validate_upload(&exe, "1.0.41", "abd", "abc"), Err(UpdateError::Rejected(400, _))));
        assert!(matches!(validate_upload(&exe, "1.0.42", "abc", "abc"), Err(UpdateError::Rejected(400, _))));
        assert!(matches!(validate_upload(b"plain text", "1.0.41", "abc", "abc"), Err(UpdateError::Rejected(400, _))));
    }

    #[test]
    fn install_swaps_files_keeps_old_and_cleanup_removes_leftovers() {
        let dir = std::env::temp_dir().join(format!("nx-update-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let target = SelfUpdateTarget {
            exe_path: dir.join("newexplorer-companion.exe"),
            relaunch: false,
            test_build: None,
        };
        fs::write(&target.exe_path, b"old build").unwrap();
        let staged = target.staging_path().unwrap();
        fs::write(&staged, b"new build").unwrap();
        install(&target, &staged).unwrap();
        assert_eq!(fs::read(&target.exe_path).unwrap(), b"new build");
        assert_eq!(fs::read(target.old_path()).unwrap(), b"old build");
        assert!(!staged.exists());

        // A failed swap gives the old executable its name back.
        let missing = dir.join("does-not-exist.tmp");
        assert!(install(&target, &missing).is_err());
        assert_eq!(fs::read(&target.exe_path).unwrap(), b"new build");

        let leftover = target.staging_path().unwrap();
        fs::write(&leftover, b"partial").unwrap();
        fs::write(dir.join("unrelated.txt"), b"keep").unwrap();
        cleanup_after_update(&target);
        assert!(!target.old_path().exists());
        assert!(!leftover.exists());
        assert!(target.exe_path.exists());
        assert!(dir.join("unrelated.txt").exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn b84_the_new_companion_starts_only_after_the_running_deletion() {
        use crate::window_delete::{delete, tests::TestBin, Deletions};
        use std::sync::{mpsc, Mutex};
        let d = std::env::temp_dir().join(format!("nx-upd84-{}", crate::crypto::generate_hex_id().unwrap()));
        fs::create_dir_all(&d).unwrap();
        let paths: Vec<String> = ["one", "two"].iter().map(|n| { fs::write(d.join(n), n).unwrap(); d.join(n).to_str().unwrap().to_string() }).collect();
        let deletions = Deletions::new();
        let order = Mutex::new(Vec::new());
        let (at, reached) = mpsc::sync_channel::<()>(0);
        let mut bin = TestBin::new(d.join("bin"));
        bin.during = Box::new(move |_| {
            at.send(()).unwrap();
            thread::sleep(Duration::from_millis(200));
        });
        thread::scope(|s| {
            let work = s.spawn(|| {
                let v = delete(&paths, false, None, &bin, &deletions);
                order.lock().unwrap().push("answered");
                v
            });
            reached.recv().unwrap();
            // The update begins in the middle of the first one.
            deletions.close();
            let failed = start_after_deletions(&deletions, Duration::from_millis(200), || {
                order.lock().unwrap().push("new Companion");
                Err(io::Error::other("it can't start"))
            });
            assert!(failed.is_err());
            let v = work.join().unwrap();
            assert_eq!(v["items"][0]["result"], "in_bin");
            assert_eq!(v["items"][1]["reason"], "closing");
        });
        assert_eq!(*order.lock().unwrap(), ["answered", "new Companion"]);
        // This Companion goes on, so its Delete does too.
        let bin = TestBin::new(d.join("bin"));
        assert_eq!(delete(&paths[1..], false, None, &bin, &deletions)["deleted"], 1);
        fs::remove_dir_all(&d).unwrap();
    }

    #[test]
    fn relaunch_arguments_keep_settings_and_point_at_old_process() {
        let args = relaunch_arguments(&["--root".to_string(), "D:\\Shared".to_string()], 42);
        assert_eq!(args, vec!["--root", "D:\\Shared", "--no-browser", "--after-update", "42"]);
        let again = relaunch_arguments(
            &["--background".to_string(), "--after-update".to_string(), "7".to_string()],
            99,
        );
        assert_eq!(again, vec!["--background", "--after-update", "99"]);
    }

    /// Build 57: the elevated helper checks the staged update again and installs only a newer,
    /// intact Companion. A staged file that is gone (the PC stopped waiting) changes nothing.
    #[test]
    fn elevated_helper_rechecks_and_swaps_in_the_staged_update() {
        let dir = std::env::temp_dir().join(format!("nx-elevate-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let target = SelfUpdateTarget { exe_path: dir.join("newexplorer-companion.exe"), relaunch: false, test_build: None };
        fs::write(&target.exe_path, b"old build").unwrap();
        let exe = fake_companion_exe("1.0.57");
        let sha = {
            let mut h = crate::crypto::Sha256::new();
            h.update(&exe);
            h.finalize_hex()
        };
        let staged = dir.join("staged.exe.tmp");

        // Gone: exit code 2, nothing changes.
        assert_eq!(apply_staged(&target, &staged, "1.0.57", &sha, "1.0.56"), Err(2));
        assert_eq!(fs::read(&target.exe_path).unwrap(), b"old build");

        // Changed after the engine checked it: refused.
        fs::write(&staged, fake_companion_exe("1.0.58")).unwrap();
        assert_eq!(apply_staged(&target, &staged, "1.0.57", &sha, "1.0.56"), Err(1));
        // Not newer than the running Companion: refused.
        fs::write(&staged, &exe).unwrap();
        assert_eq!(apply_staged(&target, &staged, "1.0.57", &sha, "1.0.57"), Err(1));
        assert_eq!(fs::read(&target.exe_path).unwrap(), b"old build");

        assert_eq!(apply_staged(&target, &staged, "1.0.57", &sha, "1.0.56"), Ok(()));
        assert_eq!(fs::read(&target.exe_path).unwrap(), exe);
        assert_eq!(fs::read(target.old_path()).unwrap(), b"old build");
        assert!(!staged.exists());
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn elevated_helper_arguments_quote_the_staged_path() {
        let args = apply_update_arguments(Path::new("C:\\Users\\A B\\update\\x.exe.tmp"), "1.0.57", "ab12");
        assert_eq!(args, "--apply-update \"C:\\Users\\A B\\update\\x.exe.tmp\" 1.0.57 ab12");
    }

    #[cfg(unix)]
    #[test]
    fn a_folder_the_user_cant_write_needs_elevation() {
        use std::os::unix::fs::PermissionsExt;
        let dir = std::env::temp_dir().join(format!("nx-ro-{}", generate_hex_id().unwrap()));
        fs::create_dir_all(&dir).unwrap();
        let target = SelfUpdateTarget { exe_path: dir.join("newexplorer-companion.exe"), relaunch: false, test_build: None };
        assert!(!needs_elevation(&target));
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 0, "the probe file is removed");
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o555)).unwrap();
        // Root can write anywhere, so only check when the folder really is read-only.
        if fs::write(dir.join("w"), b"x").is_err() {
            assert!(needs_elevation(&target));
        }
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        let _ = fs::remove_dir_all(&dir);
    }
}
