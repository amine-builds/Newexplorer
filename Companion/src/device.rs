//! Build 85: what this PC tells a paired iPhone about itself (`GET /_nx/v1/device`): maker and model, Windows, processor,
//! memory, the space on each drive, battery, and how the iPhone is connected. All of it is read without administrator
//! rights. Never a user name, a serial number, the name of a drive or of a network, or an address. Nothing of it goes into
//! the log. What can't be read is left out, and the iPhone then shows no line for it. Build 87: also the keys of Windows' own
//! SSH server, which it shows to everybody who connects, so that the iPhone knows an SFTP server as this PC.

use std::path::Path;

use serde_json::{json, Map, Value};

use crate::road::Road;

/// The word in the capabilities.
pub const FEATURE: &str = "device-v1";

/// What Windows says, before anything is left out or made readable.
#[derive(Clone, Debug, Default)]
pub struct Read {
    pub maker: String,
    pub product: String,
    /// Lenovo keeps the name people know here, and a type number in `product`.
    pub family: String,
    pub build: u32,
    /// "25H2"
    pub release: String,
    /// "Professional"
    pub edition: String,
    pub processor: String,
    /// What is built in, in KB. 0: Windows doesn't say.
    pub installed_kb: u64,
    /// What Windows can use, in bytes.
    pub usable: u64,
    pub drives: Vec<Drive>,
    pub power: Option<Power>,
    /// The letters of the drive with Windows and of the one with the shared folder.
    pub windows_drive: Option<char>,
    pub shared_drive: Option<char>,
    /// As `ssh-keygen -l` writes them.
    pub ssh_keys: Vec<String>,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Drive {
    pub letter: char,
    pub free: u64,
    pub total: u64,
    /// It lies on a partition of a disk. A drive that a program only pretends, such as Google Drive's, doesn't.
    pub on_disk: bool,
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct Power {
    pub percent: u8,
    pub charging: bool,
    pub plugged: bool,
}

/// The answer, from what was read. Pure, so every kind of PC can be tested.
pub fn answer(r: &Read, name: &str, link: (&str, Option<u64>), companion: &str, away: Option<Value>) -> Value {
    let mut out = Map::new();
    out.insert("system".into(), json!("windows"));
    // A battery makes it a laptop: the iPhone draws it that way.
    out.insert("kind".into(), json!(if r.power.is_some() { "laptop" } else { "desktop" }));
    out.insert("name".into(), json!(name));
    let maker = maker(&r.maker);
    let model = model(&r.maker, &r.product, &r.family);
    if let Some(m) = maker { out.insert("maker".into(), json!(m)); }
    if let Some(m) = model { out.insert("model".into(), json!(m)); }
    if let Some(w) = windows(r.build, &r.edition) { out.insert("os".into(), json!(w)); }
    if let Some(v) = plain(&r.release, 8) { out.insert("os_version".into(), json!(v)); }
    if let Some(p) = processor(&r.processor) { out.insert("processor".into(), json!(p)); }
    if let Some(gb) = built_in_gb(r.installed_kb, r.usable) { out.insert("memory_gb".into(), json!(gb)); }
    let drives: Vec<Value> = r.drives.iter().filter(|d| d.on_disk && d.total > 0).map(|d| {
        json!({ "letter": d.letter.to_string(), "free": d.free.min(d.total), "total": d.total,
                "windows": r.windows_drive == Some(d.letter), "shared": r.shared_drive == Some(d.letter) })
    }).collect();
    out.insert("drives".into(), json!(drives));
    if let Some(p) = r.power {
        out.insert("battery".into(), json!({ "percent": p.percent, "charging": p.charging, "plugged": p.plugged }));
    }
    let mut way = Map::new();
    way.insert("kind".into(), json!(link.0));
    if let Some(mbps) = link.1 { way.insert("mbps".into(), json!(mbps)); }
    out.insert("link".into(), Value::Object(way));
    out.insert("companion".into(), json!(companion));
    if !r.ssh_keys.is_empty() { out.insert("ssh_keys".into(), json!(r.ssh_keys)); }
    // Build 86: how Away stands, for this one iPhone. Left out by a Companion without a way in from outside.
    if let Some(a) = away { out.insert("away".into(), a); }
    Value::Object(out)
}

/// Printable, one space at most between words, at most `max` characters. None when nothing is left, or when it is one of
/// the texts that a board maker forgot to fill in.
fn plain(raw: &str, max: usize) -> Option<String> {
    let text: String = raw.chars().map(|c| if c.is_whitespace() { ' ' } else { c }).filter(|c| !c.is_control()).collect();
    let text: String = text.split(' ').filter(|w| !w.is_empty()).collect::<Vec<_>>().join(" ").chars().take(max).collect();
    let low = text.to_ascii_lowercase();
    let bare: String = low.chars().filter(char::is_ascii_alphanumeric).collect();
    const EMPTY: [&str; 17] = ["", "tobefilledbyoem", "oem", "defaultstring", "systemmanufacturer", "systemproductname", "systemversion",
        "notapplicable", "notavailable", "notspecified", "none", "na", "unknown", "invalid", "allseries", "undefined", "xxxx"];
    let zeros = !bare.is_empty() && bare.chars().all(|c| c == '0');
    (!zeros && !EMPTY.contains(&bare.as_str()) && !bare.starts_with("tobefilled")).then_some(text)
}

/// The maker as people know it, without "Inc." and the like.
fn maker(raw: &str) -> Option<String> {
    let text = plain(raw, 60)?;
    let low = text.to_ascii_lowercase();
    for (begins, name) in [("micro-star", "MSI"), ("asustek", "ASUS"), ("hewlett", "HP"), ("hp", "HP"), ("lenovo", "Lenovo"),
                           ("dell", "Dell"), ("microsoft", "Microsoft"), ("samsung", "Samsung"), ("acer", "Acer"), ("gigabyte", "Gigabyte")] {
        if low.starts_with(begins) { return Some(name.into()); }
    }
    let mut words: Vec<&str> = text.split(' ').collect();
    while words.len() > 1 {
        let end: String = words[words.len() - 1].to_ascii_lowercase().chars().filter(char::is_ascii_alphabetic).collect();
        if !["inc", "ltd", "co", "corp", "corporation", "limited", "gmbh", "llc", "company", "computer", ""].contains(&end.as_str()) { break; }
        words.pop();
    }
    Some(words.join(" ").trim_end_matches(',').to_string())
}

fn model(raw_maker: &str, product: &str, family: &str) -> Option<String> {
    let lenovo = raw_maker.trim().to_ascii_lowercase().starts_with("lenovo");
    let known = |t: &str| plain(t, 60).filter(|t| t.chars().any(char::is_alphabetic));
    if lenovo {
        if let Some(name) = known(family).filter(|n| n.contains(' ')) { return Some(name); }
    }
    known(product)
}

/// "Windows 11 Pro". The registry's own name still says "Windows 10" on Windows 11, so the build decides.
fn windows(build: u32, edition: &str) -> Option<String> {
    if build == 0 { return None; }
    let e = edition.trim();
    let base = if e.starts_with("Server") { "Windows Server" } else if build >= 22_000 { "Windows 11" } else { "Windows 10" };
    let word = match e {
        "Core" | "CoreN" | "CoreSingleLanguage" | "CoreCountrySpecific" => " Home",
        "Professional" | "ProfessionalN" => " Pro",
        "ProfessionalWorkstation" | "ProfessionalWorkstationN" => " Pro for Workstations",
        "ProfessionalEducation" | "ProfessionalEducationN" => " Pro Education",
        "Education" | "EducationN" => " Education",
        _ if e.starts_with("Enterprise") || e.starts_with("IoTEnterprise") => " Enterprise",
        _ => "",
    };
    Some(format!("{base}{word}"))
}

/// The processor without marks and clock rate.
fn processor(raw: &str) -> Option<String> {
    let cut = raw.split('@').next().unwrap_or("");
    let text = cut.replace("(R)", " ").replace("(TM)", " ").replace("(r)", " ").replace("(tm)", " ").replace('®', " ").replace('™', " ");
    let words: Vec<&str> = text.split_whitespace().filter(|w| !["CPU", "Processor"].contains(w)).collect();
    plain(&words.join(" "), 60)
}

/// What is built in. Windows itself can use a little less, so without the exact number the next even size counts.
fn built_in_gb(installed_kb: u64, usable: u64) -> Option<u64> {
    const GB: u64 = 1 << 30;
    if installed_kb > 0 && installed_kb * 1024 >= usable {
        return Some((installed_kb * 1024 + GB / 2) / GB).filter(|gb| *gb > 0);
    }
    if usable == 0 { return None; }
    let up = usable.div_ceil(GB);
    Some(if up > 2 { up.next_multiple_of(2) } else { up })
}

/// The letter that a path on this PC begins with.
pub fn letter_of(path: &Path) -> Option<char> {
    let text = path.to_string_lossy();
    let text = text.strip_prefix(r"\\?\").unwrap_or(&text);
    let mut c = text.chars();
    match (c.next(), c.next()) {
        (Some(letter), Some(':')) if letter.is_ascii_alphabetic() => Some(letter.to_ascii_uppercase()),
        _ => None,
    }
}

/// This PC now. What can't change while the Companion runs is read once.
pub fn this_pc(shared_root: &Path) -> Read {
    static FIXED: std::sync::OnceLock<Read> = std::sync::OnceLock::new();
    let mut r = FIXED.get_or_init(os::fixed).clone();
    r.drives = os::drives();
    r.power = os::power();
    r.shared_drive = letter_of(shared_root);
    // Not kept: somebody can install the SSH server while the Companion runs.
    r.ssh_keys = os::ssh_folder().map(|f| ssh_keys(&f)).unwrap_or_default();
    r
}

/// The fingerprints of the public keys in the folder of Windows' SSH server. The secret ones lie beside them, and nobody reads those here.
fn ssh_keys(folder: &Path) -> Vec<String> {
    let Ok(files) = std::fs::read_dir(folder) else { return Vec::new() };
    let mut out: Vec<String> = files.flatten().filter(|f| {
        let name = f.file_name().to_string_lossy().to_ascii_lowercase();
        name.starts_with("ssh_host_") && name.ends_with("_key.pub") && f.metadata().is_ok_and(|m| m.is_file() && m.len() < 16 * 1024)
    }).take(8).filter_map(|f| print_of(&std::fs::read_to_string(f.path()).ok()?)).collect();
    out.sort();
    out
}

/// "ssh-ed25519 AAAA… comment" to "SHA256:…". The key itself begins with the same word, so anything else is left out.
fn print_of(line: &str) -> Option<String> {
    let mut words = line.split_whitespace();
    let (kind, key) = (words.next()?, crate::crypto::base64_decode(words.next()?)?);
    let len = u32::from_be_bytes(key.get(..4)?.try_into().ok()?) as usize;
    if key.get(4..4usize.checked_add(len)?)? != kind.as_bytes() { return None; }
    let sum = ring::digest::digest(&ring::digest::SHA256, &key);
    Some(format!("SHA256:{}", crate::crypto::base64_encode(sum.as_ref()).trim_end_matches('=')))
}

/// Build 86: the battery and the charger now. None: no battery, or Windows doesn't say.
pub fn power() -> Option<Power> { os::power() }

/// The way of this connection and its speed: "usb", "wifi", "cable" for a network cable, or "other".
pub fn link(road: Road, local: Option<std::net::SocketAddr>) -> (&'static str, Option<u64>) {
    crate::nxlog::pc_network_info(road, local)
}

#[cfg(not(windows))]
mod os {
    use super::*;

    pub fn fixed() -> Read { Read::default() }
    pub fn drives() -> Vec<Drive> { Vec::new() }
    pub fn power() -> Option<Power> { None }
    pub fn ssh_folder() -> Option<std::path::PathBuf> { None }
}

#[cfg(windows)]
mod os {
    use super::*;
    use std::ffi::c_void;
    use std::ptr;

    fn wide(s: &str) -> Vec<u16> { s.encode_utf16().chain([0]).collect() }

    /// A text of `HKEY_LOCAL_MACHINE`, or nothing.
    fn registry(key: &str, value: &str) -> String {
        #[link(name = "advapi32")]
        extern "system" {
            fn RegGetValueW(root: isize, key: *const u16, value: *const u16, flags: u32, kind: *mut u32, data: *mut c_void, len: *mut u32) -> i32;
        }
        const LOCAL_MACHINE: isize = -2147483646; // 0x80000002
        const ONLY_TEXT: u32 = 2;
        let mut text = [0u16; 512];
        let mut len = (text.len() * 2) as u32;
        let ok = unsafe {
            RegGetValueW(LOCAL_MACHINE, wide(key).as_ptr(), wide(value).as_ptr(), ONLY_TEXT, ptr::null_mut(), text.as_mut_ptr().cast(), &mut len)
        } == 0;
        if !ok { return String::new(); }
        let end = text.iter().position(|&c| c == 0).unwrap_or(text.len());
        String::from_utf16_lossy(&text[..end])
    }

    pub fn fixed() -> Read {
        const BIOS: &str = r"HARDWARE\DESCRIPTION\System\BIOS";
        const WINDOWS: &str = r"SOFTWARE\Microsoft\Windows NT\CurrentVersion";
        let (installed_kb, usable) = memory();
        Read {
            maker: registry(BIOS, "SystemManufacturer"),
            product: registry(BIOS, "SystemProductName"),
            family: registry(BIOS, "SystemVersion"),
            build: crate::report::windows_build(),
            release: registry(WINDOWS, "DisplayVersion"),
            edition: registry(WINDOWS, "EditionID"),
            processor: registry(r"HARDWARE\DESCRIPTION\System\CentralProcessor\0", "ProcessorNameString"),
            installed_kb,
            usable,
            windows_drive: std::env::var("SystemDrive").ok().and_then(|d| letter_of(Path::new(&d))),
            ..Read::default()
        }
    }

    pub fn ssh_folder() -> Option<std::path::PathBuf> { std::env::var_os("ProgramData").map(|d| Path::new(&d).join("ssh")) }

    fn memory() -> (u64, u64) {
        #[repr(C)]
        struct MemoryStatus { len: u32, load: u32, total: u64, avail: u64, page_total: u64, page_avail: u64, virt_total: u64, virt_avail: u64, ext: u64 }
        #[link(name = "kernel32")]
        extern "system" {
            fn GlobalMemoryStatusEx(s: *mut MemoryStatus) -> i32;
            fn GetPhysicallyInstalledSystemMemory(kb: *mut u64) -> i32;
        }
        let mut s = MemoryStatus { len: std::mem::size_of::<MemoryStatus>() as u32, load: 0, total: 0, avail: 0, page_total: 0, page_avail: 0, virt_total: 0, virt_avail: 0, ext: 0 };
        let usable = if unsafe { GlobalMemoryStatusEx(&mut s) } != 0 { s.total } else { 0 };
        let mut kb = 0u64;
        let installed = if unsafe { GetPhysicallyInstalledSystemMemory(&mut kb) } != 0 { kb } else { 0 };
        (installed, usable)
    }

    pub fn power() -> Option<Power> {
        #[repr(C)]
        struct PowerStatus { ac: u8, flag: u8, percent: u8, saver: u8, life: u32, full: u32 }
        #[link(name = "kernel32")]
        extern "system" { fn GetSystemPowerStatus(s: *mut PowerStatus) -> i32; }
        let mut s = PowerStatus { ac: 255, flag: 255, percent: 255, saver: 0, life: 0, full: 0 };
        // 128: no battery. 255: Windows doesn't know.
        if unsafe { GetSystemPowerStatus(&mut s) } == 0 || s.flag & 128 != 0 || s.percent > 100 { return None; }
        Some(Power { percent: s.percent, charging: s.flag & 8 != 0, plugged: s.ac == 1 })
    }

    pub fn drives() -> Vec<Drive> {
        crate::pc_files::drive_space().into_iter().filter_map(|(root, free, total)| {
            let letter = letter_of(Path::new(&root))?;
            Some(Drive { letter, free, total, on_disk: on_disk(letter) })
        }).collect()
    }

    /// What Windows has behind a letter: `\Device\HarddiskVolume3` for a partition of a disk, also of a USB stick.
    pub fn behind(letter: char) -> String {
        #[link(name = "kernel32")]
        extern "system" { fn QueryDosDeviceW(name: *const u16, out: *mut u16, len: u32) -> u32; }
        let mut out = [0u16; 512];
        let n = unsafe { QueryDosDeviceW(wide(&format!("{letter}:")).as_ptr(), out.as_mut_ptr(), out.len() as u32) };
        if n == 0 { return String::new(); }
        String::from_utf16_lossy(&out[..out.iter().position(|&c| c == 0).unwrap_or(0)])
    }

    /// Asks which disk the drive lies on. Google Drive's answers too, with the disk of C:, so what is behind the letter
    /// has to be a partition as well. Opened without any right to its content, so this needs no administrator.
    pub fn on_disk(letter: char) -> bool {
        if !behind(letter).to_ascii_lowercase().starts_with(r"\device\harddisk") { return false; }
        #[link(name = "kernel32")]
        extern "system" {
            fn CreateFileW(name: *const u16, access: u32, share: u32, security: *const c_void, how: u32, flags: u32, template: isize) -> isize;
            fn DeviceIoControl(h: isize, code: u32, input: *const c_void, input_len: u32, out: *mut c_void, out_len: u32, got: *mut u32, overlapped: *mut c_void) -> i32;
            fn GetLastError() -> u32;
            fn CloseHandle(h: isize) -> i32;
        }
        const DISK_EXTENTS: u32 = 0x0056_0000; // IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS
        const MORE_DATA: u32 = 234;
        let h = unsafe { CreateFileW(wide(&format!(r"\\.\{letter}:")).as_ptr(), 0, 3, ptr::null(), 3, 0, 0) };
        if h == -1 { return false; }
        // The number of parts, then the first part: disk, start and length.
        let mut out = [0u64; 4];
        let mut got = 0u32;
        let ok = unsafe { DeviceIoControl(h, DISK_EXTENTS, ptr::null(), 0, out.as_mut_ptr().cast(), 32, &mut got, ptr::null_mut()) } != 0
            || unsafe { GetLastError() } == MORE_DATA;
        unsafe { CloseHandle(h) };
        ok && (out[0] & 0xffff_ffff) >= 1
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn laptop() -> Read {
        Read {
            maker: "Dell Inc.".into(),
            product: "Example  15".into(),
            build: 26_200,
            release: "25H2".into(),
            edition: "Professional".into(),
            processor: "13th Gen Intel(R) Core(TM) i5-1340P CPU @ 1.90GHz".into(),
            installed_kb: 16 << 20,
            usable: 16_857_000_000,
            drives: vec![
                Drive { letter: 'C', free: 212, total: 476, on_disk: true },
                Drive { letter: 'D', free: 1100, total: 1800, on_disk: true },
                // Google Drive: looks like a real one, with the numbers of C:.
                Drive { letter: 'G', free: 212, total: 476, on_disk: false },
            ],
            power: Some(Power { percent: 82, charging: true, plugged: true }),
            windows_drive: Some('C'),
            shared_drive: Some('D'),
            ..Read::default()
        }
    }

    #[test]
    fn b87_the_keys_of_the_ssh_server_are_told_as_fingerprints() {
        let dir = std::env::temp_dir().join(format!("nx87-ssh-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let key = |kind: &str, body: &[u8]| {
            let mut raw = (kind.len() as u32).to_be_bytes().to_vec();
            raw.extend(kind.as_bytes());
            raw.extend(body);
            crate::crypto::base64_encode(&raw)
        };
        let good = key("ssh-ed25519", &[7; 36]);
        std::fs::write(dir.join("ssh_host_ed25519_key.pub"), format!("ssh-ed25519 {good} nobody@fixture\r\n")).unwrap();
        // The secret key, a file of another name, and one whose words don't fit its key.
        std::fs::write(dir.join("ssh_host_ed25519_key"), "secret").unwrap();
        std::fs::write(dir.join("administrators_authorized_keys.pub"), format!("ssh-ed25519 {good}")).unwrap();
        std::fs::write(dir.join("ssh_host_rsa_key.pub"), format!("ssh-rsa {good}")).unwrap();
        std::fs::write(dir.join("ssh_host_ecdsa_key.pub"), "no key").unwrap();
        let prints = ssh_keys(&dir);
        std::fs::remove_dir_all(&dir).unwrap();
        // SHA-256 of the key, as OpenSSH writes it. `testB87AnSFTPServerIsThePCWhoseKeyItShows` has the same key.
        assert_eq!(prints, ["SHA256:Xwf1F1twb7OWkX0RHLAYcOHheyzkRKOixNua4jB32k0"]);
        assert!(ssh_keys(&dir).is_empty(), "no SSH server");

        let none = answer(&laptop(), "Office-PC", ("wifi", None), "2.0.87", None);
        assert!(none.get("ssh_keys").is_none(), "{none}");
        let told = answer(&Read { ssh_keys: prints.clone(), ..laptop() }, "Office-PC", ("wifi", None), "2.0.87", None);
        assert_eq!(told["ssh_keys"], json!(prints));
    }

    #[test]
    fn b85_a_laptop_tells_what_the_iphone_shows() {
        let v = answer(&laptop(), "Office-PC", ("wifi", Some(866)), "2.0.85", None);
        assert_eq!(v, json!({
            "system": "windows", "kind": "laptop", "name": "Office-PC", "maker": "Dell", "model": "Example 15",
            "os": "Windows 11 Pro", "os_version": "25H2", "processor": "13th Gen Intel Core i5-1340P", "memory_gb": 16,
            "drives": [{ "letter": "C", "free": 212, "total": 476, "windows": true, "shared": false },
                       { "letter": "D", "free": 1100, "total": 1800, "windows": false, "shared": true }],
            "battery": { "percent": 82, "charging": true, "plugged": true },
            "link": { "kind": "wifi", "mbps": 866 }, "companion": "2.0.85"
        }));
    }

    #[test]
    fn b85_a_self_built_pc_without_a_model_and_a_battery_has_no_line_for_them() {
        let r = Read { maker: "To Be Filled By O.E.M.".into(), product: "System Product Name".into(), build: 19_045, edition: "Core".into(),
                       usable: 33_500_000_000, ..Read::default() };
        let v = answer(&r, "PC", ("other", None), "2.0.85", None);
        for gone in ["maker", "model", "battery", "processor", "os_version"] { assert!(v.get(gone).is_none(), "{gone}"); }
        assert_eq!((v["kind"].as_str(), v["os"].as_str(), v["memory_gb"].as_u64()), (Some("desktop"), Some("Windows 10 Home"), Some(32)));
        assert_eq!(v["link"], json!({ "kind": "other" }));
        for empty in ["Default string", "OEM", "  ", "None", "0000000", "Not Applicable", "All Series", "to be filled by O.E.M"] {
            assert_eq!(model("ASUS", empty, ""), None, "{empty}");
        }
    }

    #[test]
    fn b85_names_that_people_know() {
        for (raw, name) in [("LENOVO", "Lenovo"), ("Micro-Star International Co., Ltd.", "MSI"), ("Dell Inc.", "Dell"), ("ASUSTeK COMPUTER INC.", "ASUS"), ("HP", "HP"),
                            ("Microsoft Corporation", "Microsoft"), ("Example Computer Co., Ltd.", "Example"), ("Framework", "Framework")] {
            assert_eq!(maker(raw).as_deref(), Some(name), "{raw}");
        }
        assert_eq!(model("LENOVO", "20XX00EXAMPLE", "ThinkPad E14 Gen 2").as_deref(), Some("ThinkPad E14 Gen 2"));
        assert_eq!(model("LENOVO", "20XX00EXAMPLE", "LENOVO").as_deref(), Some("20XX00EXAMPLE"));
        assert_eq!(model("Dell Inc.", "XPS 13 9310", "").as_deref(), Some("XPS 13 9310"));
        for (build, edition, name) in [(26_100, "Core", "Windows 11 Home"), (22_000, "Education", "Windows 11 Education"), (21_999, "Professional", "Windows 10 Pro"),
                                       (26_100, "EnterpriseS", "Windows 11 Enterprise"), (26_100, "SomethingNew", "Windows 11"), (26_100, "ServerStandard", "Windows Server")] {
            assert_eq!(windows(build, edition).as_deref(), Some(name));
        }
        assert_eq!(windows(0, "Core"), None);
        assert_eq!(processor("AMD Ryzen 7 5800H with Radeon Graphics         ").as_deref(), Some("AMD Ryzen 7 5800H with Radeon Graphics"));
    }

    #[test]
    fn b85_memory_is_what_is_built_in() {
        const GB: u64 = 1 << 30;
        assert_eq!(built_in_gb(16 << 20, 15 * GB + GB * 7 / 10), Some(16));
        assert_eq!(built_in_gb(0, 15 * GB + GB * 7 / 10), Some(16));
        assert_eq!(built_in_gb(0, 7 * GB + GB * 8 / 10), Some(8));
        assert_eq!(built_in_gb(0, 23 * GB + GB / 2), Some(24));
        assert_eq!(built_in_gb(0, 0), None);
        // A number that can't be right: less than Windows itself uses.
        assert_eq!(built_in_gb(1, 8 * GB), Some(8));
    }

    #[test]
    fn b85_the_letter_of_the_shared_folder() {
        assert_eq!(letter_of(Path::new(r"\\?\d:\Work\Shared")), Some('D'));
        assert_eq!(letter_of(Path::new(r"C:\Users\someone\Documents")), Some('C'));
        assert_eq!(letter_of(Path::new(r"\\server\share")), None);
        assert_eq!(letter_of(Path::new("/srv/share")), None);
    }

    /// Nothing private: the shared folder's path, the user's name and the address of the connection aren't in the answer.
    #[test]
    fn b85_the_answer_holds_nothing_private() {
        let root = std::env::temp_dir().join("Someone-Private").join("Secret folder");
        let local: std::net::SocketAddr = "192.168.7.20:52800".parse().unwrap();
        let v = answer(&this_pc(&root), "PC", link(Road::Network, Some(local)), "2.0.85", None).to_string();
        for private in ["Someone", "Secret", "192.168", "52800"] { assert!(!v.contains(private), "{private} in {v}"); }
        for var in ["USERNAME", "USERPROFILE"] {
            if let Ok(name) = std::env::var(var) { assert!(name.len() < 3 || !v.contains(&name), "{var} is in the answer"); }
        }
    }

    /// On a real Windows: its own drive lies on a disk, the numbers are there, and no drive of Google Drive is counted.
    #[cfg(windows)]
    #[test]
    fn b85_this_windows_pc_says_what_it_is() {
        let r = this_pc(Path::new(r"C:\"));
        assert!(r.build >= 10_240 && r.usable > 0 && !r.processor.is_empty());
        let own = r.windows_drive.expect("the drive with Windows");
        assert!(r.drives.iter().any(|d| d.letter == own && d.on_disk && d.total > 0 && d.free < d.total), "{:?}", r.drives);
        for (letter, label) in crate::pc_files::drive_labels() {
            if label == "Google Drive" {
                assert!(!os::on_disk(letter), "{letter}: is Google Drive, {}", os::behind(letter));
            }
        }
        assert!(built_in_gb(r.installed_kb, r.usable).unwrap() * (1 << 30) >= r.usable);
        assert!(!os::on_disk('1'));
    }
}
