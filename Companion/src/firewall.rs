//! Build 85: Windows' firewall lets the installed Companion in on networks that Windows calls Public. In one that is set
//! to Private the iPhone then finds this PC and still nobody gets in, and nothing says why. So the window says it.
//! Only reading: the firewall itself is never changed.

use std::sync::atomic::{AtomicBool, Ordering};

static SHUT: AtomicBool = AtomicBool::new(false);

/// True while this PC is in a Private network and the firewall keeps the iPhone out there.
pub fn private_is_shut() -> bool {
    SHUT.load(Ordering::Relaxed)
}

/// One rule as the registry holds it, `v2.31|Action=Allow|Active=TRUE|Dir=In|Protocol=6|Profile=Public|App=C:\...|`, when it
/// is about programs that listen: whether it allows, and whether it counts in a Private network. None for any other.
fn rule(text: &str, program: &str) -> Option<(bool, bool)> {
    let fields: Vec<(&str, &str)> = text.split('|').filter_map(|f| f.split_once('=')).collect();
    let one = |name: &str| fields.iter().find(|(k, _)| k.eq_ignore_ascii_case(name)).map(|(_, v)| *v);
    if !one("Active")?.eq_ignore_ascii_case("true") || !one("Dir")?.eq_ignore_ascii_case("in") { return None; }
    if one("Protocol").is_some_and(|p| p != "6") || !same_program(one("App")?, program) { return None; }
    // Without a profile it counts everywhere.
    let mut profiles = fields.iter().filter(|(k, _)| k.eq_ignore_ascii_case("Profile")).map(|(_, v)| *v).peekable();
    let private = profiles.peek().is_none() || profiles.any(|p| p.eq_ignore_ascii_case("Private"));
    Some((one("Action")?.eq_ignore_ascii_case("allow"), private))
}

fn same_program(rule: &str, program: &str) -> bool {
    let plain = |t: &str| t.trim_start_matches(r"\\?\").replace('/', "\\").to_lowercase();
    plain(rule) == plain(program)
}

/// The firewall has a yes for this program, and none that counts in a Private network, or a no that does.
fn shut_in_private(rules: &[String], program: &str) -> bool {
    let ours: Vec<(bool, bool)> = rules.iter().filter_map(|r| rule(r, program)).collect();
    let stopped = ours.iter().any(|(allow, private)| !allow && *private);
    let open = ours.iter().any(|(allow, private)| *allow && *private);
    !ours.is_empty() && (stopped || !open)
}

/// Looks again. Called from the thread that also announces this PC, now and then and after a change of the network.
#[cfg_attr(not(windows), allow(dead_code))]
pub fn look() {
    let program = std::env::current_exe().map(|p| p.to_string_lossy().to_string()).unwrap_or_default();
    let shut = os::in_a_private_network() && os::firewall_is_on() && shut_in_private(&os::rules(), &program);
    if SHUT.swap(shut, Ordering::Relaxed) != shut {
        crate::nxlog::log(if shut { "The firewall keeps devices out in this Private network" } else { "The firewall lets devices in again" });
    }
}

#[cfg(not(windows))]
mod os {
    pub fn in_a_private_network() -> bool { false }
    pub fn firewall_is_on() -> bool { false }
    pub fn rules() -> Vec<String> { Vec::new() }
}

#[cfg(windows)]
mod os {
    use std::ffi::c_void;
    use std::ptr;
    use windows::Win32::Networking::NetworkListManager::{INetworkListManager, NetworkListManager, NLM_ENUM_NETWORK_CONNECTED, NLM_NETWORK_CATEGORY_PRIVATE};
    use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CLSCTX_ALL, COINIT_MULTITHREADED};

    const POLICY: &str = r"SYSTEM\CurrentControlSet\Services\SharedAccess\Parameters\FirewallPolicy";

    #[link(name = "advapi32")]
    extern "system" {
        fn RegOpenKeyExW(root: isize, key: *const u16, options: u32, access: u32, out: *mut isize) -> i32;
        fn RegEnumValueW(key: isize, index: u32, name: *mut u16, name_len: *mut u32, reserved: *mut u32, kind: *mut u32, data: *mut u8, len: *mut u32) -> i32;
        fn RegGetValueW(root: isize, key: *const u16, value: *const u16, flags: u32, kind: *mut u32, data: *mut c_void, len: *mut u32) -> i32;
        fn RegCloseKey(key: isize) -> i32;
    }
    const LOCAL_MACHINE: isize = -2147483646; // 0x80000002

    fn wide(s: &str) -> Vec<u16> { s.encode_utf16().chain([0]).collect() }

    pub fn in_a_private_network() -> bool {
        // The thread that calls this is ours and lives as long as the Companion, so it stays signed on to COM.
        let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
        let look = || -> windows::core::Result<bool> {
            let list: INetworkListManager = unsafe { CoCreateInstance(&NetworkListManager, None, CLSCTX_ALL)? };
            let networks = unsafe { list.GetNetworks(NLM_ENUM_NETWORK_CONNECTED)? };
            loop {
                let mut one = [None];
                let mut got = 0u32;
                let more = unsafe { networks.Next(&mut one, Some(&mut got)) };
                let Some(network) = one[0].take().filter(|_| more.is_ok() && got == 1) else { return Ok(false) };
                if unsafe { network.GetCategory()? } == NLM_NETWORK_CATEGORY_PRIVATE { return Ok(true); }
            }
        };
        look().unwrap_or(false)
    }

    pub fn firewall_is_on() -> bool {
        const ONLY_NUMBER: u32 = 0x10;
        let (mut on, mut len) = (1u32, 4u32);
        let read = unsafe {
            RegGetValueW(LOCAL_MACHINE, wide(&format!(r"{POLICY}\StandardProfile")).as_ptr(), wide("EnableFirewall").as_ptr(), ONLY_NUMBER,
                ptr::null_mut(), (&mut on as *mut u32).cast(), &mut len)
        } == 0;
        !read || on != 0
    }

    pub fn rules() -> Vec<String> {
        const READ: u32 = 0x20019;
        const NO_MORE: i32 = 259;
        let mut key = 0isize;
        if unsafe { RegOpenKeyExW(LOCAL_MACHINE, wide(&format!(r"{POLICY}\FirewallRules")).as_ptr(), 0, READ, &mut key) } != 0 { return Vec::new(); }
        let mut out = Vec::new();
        let mut data = vec![0u8; 16 * 1024];
        for index in 0..20_000u32 {
            let (mut name, mut name_len) = ([0u16; 512], 512u32);
            let (mut kind, mut len) = (0u32, data.len() as u32);
            let code = unsafe { RegEnumValueW(key, index, name.as_mut_ptr(), &mut name_len, ptr::null_mut(), &mut kind, data.as_mut_ptr(), &mut len) };
            if code == NO_MORE { break; }
            // 1: a text. One that doesn't fit is none of ours.
            if code == 0 && kind == 1 {
                let text: Vec<u16> = data[..len as usize].chunks_exact(2).map(|b| u16::from_le_bytes([b[0], b[1]])).take_while(|c| *c != 0).collect();
                out.push(String::from_utf16_lossy(&text));
            }
        }
        unsafe { RegCloseKey(key) };
        out
    }

    #[cfg(test)]
    #[test]
    fn b85_this_windows_can_be_asked() {
        let rules = rules();
        assert!(rules.iter().any(|r| r.contains("|Dir=In|")), "{} rules", rules.len());
        // Whatever the answers are here, asking works and ends.
        let _ = (in_a_private_network(), firewall_is_on());
        super::look();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const APP: &str = r"C:\Users\someone\AppData\Local\NewExplorer\newexplorer-companion.exe";

    fn row(action: &str, profile: &str, app: &str) -> String {
        format!("v2.32|Action={action}|Active=TRUE|Dir=In|Protocol=6|{profile}App={app}|Name=newexplorer-companion.exe|")
    }

    #[test]
    fn b85_a_rule_for_public_networks_shuts_private_ones() {
        let public = row("Allow", "Profile=Public|", APP);
        assert!(shut_in_private(std::slice::from_ref(&public), APP));
        // Another spelling of the same program.
        assert!(shut_in_private(std::slice::from_ref(&public), &format!(r"\\?\{}", APP.to_uppercase())));
        // Open there too: a rule without a profile, one for both, or a second one.
        for open in [row("Allow", "", APP), row("Allow", "Profile=Private|Profile=Public|", APP), row("Allow", "Profile=Domain|Profile=Private|", APP)] {
            assert!(!shut_in_private(&[public.clone(), open.clone()], APP), "{open}");
        }
        // A no counts more than a yes.
        assert!(shut_in_private(&[row("Allow", "", APP), row("Block", "Profile=Private|", APP)], APP));
        assert!(!shut_in_private(&[row("Allow", "", APP), row("Block", "Profile=Public|", APP)], APP));
    }

    #[test]
    fn b85_no_word_about_what_isnt_known() {
        // No rule at all, one of another program, one that is off, one for what goes out, and one for UDP.
        for none in [String::new(), row("Allow", "Profile=Public|", r"C:\other.exe"), row("Allow", "Profile=Public|", APP).replace("TRUE", "FALSE"),
                     row("Allow", "Profile=Public|", APP).replace("Dir=In", "Dir=Out"), row("Allow", "Profile=Public|", APP).replace("Protocol=6", "Protocol=17")] {
            assert!(!shut_in_private(std::slice::from_ref(&none), APP), "{none}");
        }
        assert!(!private_is_shut());
    }
}
