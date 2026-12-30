//! DNS-SD for the Windows Companion. No credentials or shared paths in the announcement.
use std::sync::{mpsc, Arc, atomic::{AtomicBool, AtomicU32, Ordering}};
use std::{thread, time::{Duration, Instant}};
use windows::core::PCWSTR;
use windows::Win32::{Foundation::DNS_REQUEST_PENDING, NetworkManagement::Dns::*};

const SKIPPED_NAME_LOG: &str = "Discovery skipped: host name cannot be announced";

fn names(host: &str) -> Option<(String, String)> {
    if host.chars().any(char::is_control) {
        return None;
    }
    let label = host.trim().trim_end_matches('.');
    if label.is_empty()
        || label.len() > 63
        || label.chars().any(|c| !c.is_alphanumeric() && c != '-' && c != '_')
    {
        return None;
    }
    Some((format!("{label}._newexplorer._tcp.local"), format!("{label}.local")))
}

fn resolve_names_or_log(host: &str, log: &mut dyn FnMut(&str)) -> Option<(String, String)> {
    match names(host) {
        Some(pair) => Some(pair),
        None => {
            log(SKIPPED_NAME_LOG);
            None
        }
    }
}

struct Instance(*mut DNS_SERVICE_INSTANCE);
impl Drop for Instance {
    fn drop(&mut self) {
        unsafe { DnsServiceFreeInstance(self.0) }
    }
}

// Windows returns a separate, caller-owned instance on completion. The worker
// keeps the input instance and request alive until this callback signals it.
unsafe extern "system" fn completed(status: u32, context: *const std::ffi::c_void, copy: *const DNS_SERVICE_INSTANCE) {
    if !copy.is_null() {
        DnsServiceFreeInstance(copy);
    }
    let tx = Box::from_raw(context.cast_mut().cast::<mpsc::Sender<u32>>());
    let _ = tx.send(status);
}

impl Instance {
    /// `hint` stands beside the name (`trust::found_hint`). Empty: nothing stands there.
    fn new(service: &str, host: &str, port: u16, hint: &str) -> Option<Self> {
        let wide = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<_>>();
        let (service, host, key, value) = (wide(service), wide(host), wide("id"), wide(hint));
        let (keys, values) = ([PCWSTR(key.as_ptr())], [PCWSTR(value.as_ptr())]);
        let count = if hint.is_empty() { 0 } else { 1 };
        let raw = unsafe {
            DnsServiceConstructInstance(PCWSTR(service.as_ptr()), PCWSTR(host.as_ptr()), None, None,
                port, 0, 0, count, keys.as_ptr(), values.as_ptr())
        };
        if raw.is_null() { None } else { Some(Self(raw)) }
    }

    fn publish(&self, enable: bool) -> u32 {
        let (tx, rx) = mpsc::channel::<u32>();
        let context = Box::into_raw(Box::new(tx));
        let request = DNS_SERVICE_REGISTER_REQUEST {
            Version: DNS_QUERY_REQUEST_VERSION1.0,
            pServiceInstance: self.0,
            pRegisterCompletionCallback: Some(completed),
            pQueryContext: context.cast(),
            ..Default::default()
        };
        let code = unsafe {
            if enable { DnsServiceRegister(&request, None) }
            else { DnsServiceDeRegister(&request, None) }
        };
        if code != DNS_REQUEST_PENDING as u32 {
            // Synchronous failure schedules no callback.
            unsafe { drop(Box::from_raw(context)) };
            return code;
        }
        rx.recv().unwrap_or(1)
    }
}

/// Build 85: counts every change of an address on this PC. Windows calls this from a thread of its own.
static CHANGES: AtomicU32 = AtomicU32::new(0);

unsafe extern "system" fn address_changed(_context: *const std::ffi::c_void, _row: *const std::ffi::c_void, _kind: i32) {
    CHANGES.fetch_add(1, Ordering::Release);
}

fn watch_addresses() {
    #[link(name = "iphlpapi")]
    extern "system" {
        fn NotifyUnicastIpAddressChange(family: u16, callback: unsafe extern "system" fn(*const std::ffi::c_void, *const std::ffi::c_void, i32),
            context: *const std::ffi::c_void, first: u8, handle: *mut isize) -> u32;
    }
    let mut handle = 0isize;
    // For as long as the Companion runs, so nothing ends it.
    let code = unsafe { NotifyUnicastIpAddressChange(0, address_changed, std::ptr::null(), 0, &mut handle) };
    if code != 0 { crate::nxlog::log(&format!("Changes of the network can't be seen ({code})")); }
}

/// When the announcement is due again after a change. A new Wi-Fi changes several addresses in a row, so it waits until
/// they have been quiet for two seconds, and there are at least ten seconds between two.
#[derive(Default)]
struct Renewal {
    counted: u32,
    changed: Option<Instant>,
    last: Option<Instant>,
}

impl Renewal {
    fn due(&mut self, count: u32, now: Instant) -> bool {
        if count != self.counted {
            self.counted = count;
            self.changed = Some(now);
            return false;
        }
        let quiet = self.changed.is_some_and(|at| now.duration_since(at) >= Duration::from_secs(2));
        if !quiet || self.last.is_some_and(|at| now.duration_since(at) < Duration::from_secs(10)) { return false; }
        self.changed = None;
        self.last = Some(now);
        true
    }
}

pub fn start(host: String, hint: String, port: u16, enabled: Arc<AtomicBool>, stop: Arc<AtomicBool>) {
    let Some((service, host)) = resolve_names_or_log(&host, &mut |line| crate::nxlog::log(line)) else {
        return;
    };
    // Registration never blocks serving files. Windows also withdraws on process exit.
    let _ = thread::Builder::new().name("companion-dns".into()).spawn(move || {
        let Some(instance) = Instance::new(&service, &host, port, &hint) else {
            crate::nxlog::log("Discovery skipped: service instance could not be created");
            return;
        };
        let mut advertised = false;
        watch_addresses();
        let mut renewal = Renewal { counted: CHANGES.load(Ordering::Acquire), ..Renewal::default() };
        let mut looked: Option<Instant> = None;
        while !stop.load(Ordering::Acquire) {
            let want = enabled.load(Ordering::Acquire);
            // Build 85: Windows answers the question for this PC on the networks it knew when it was announced. After a
            // change it is announced again, whether or not Windows would have done it by itself.
            let changed = renewal.due(CHANGES.load(Ordering::Acquire), Instant::now());
            if changed && advertised {
                instance.publish(false);
                advertised = false;
                crate::nxlog::log("Discovery announced again after a change of the network");
            }
            if changed || looked.is_none_or(|at| at.elapsed() >= Duration::from_secs(60)) {
                looked = Some(Instant::now());
                crate::firewall::look();
            }
            if want != advertised {
                let status = instance.publish(want);
                if status == 0 {
                    advertised = want;
                } else {
                    crate::nxlog::log(&format!("Discovery change failed ({status})"));
                    thread::sleep(Duration::from_secs(2));
                }
            }
            thread::sleep(Duration::from_millis(200));
        }
        if advertised { instance.publish(false); }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn companion_has_its_own_service_type_and_one_host_label() {
        assert_eq!(names("Office-PC"), Some(("Office-PC._newexplorer._tcp.local".into(), "Office-PC.local".into())));
        assert_eq!(names("Büro-PC"), Some(("Büro-PC._newexplorer._tcp.local".into(), "Büro-PC.local".into())));
        assert_eq!(names("René"), Some(("René._newexplorer._tcp.local".into(), "René.local".into())));
        assert_eq!(names("PC_2026"), Some(("PC_2026._newexplorer._tcp.local".into(), "PC_2026.local".into())));
        let bytes63 = format!("{}a", "é".repeat(31));
        assert_eq!(bytes63.len(), 63);
        assert!(names(&bytes63).is_some());
        let bytes64 = "é".repeat(32);
        assert_eq!(bytes64.len(), 64);
        for invalid in ["", ".", "pc.example", "pc/path", "pc\\path", "pc\0other", "pc\n", "\tpc", "My PC", &"x".repeat(64), &bytes64] {
            assert!(names(invalid).is_none(), "expected refused: {invalid:?}");
        }
    }

    /// Build 85: a new Wi-Fi is one change, however many addresses come with it.
    #[test]
    fn b85_the_announcement_is_renewed_once_for_each_change() {
        let (mut r, t) = (Renewal::default(), Instant::now());
        let at = |ms: u64| t + Duration::from_millis(ms);
        assert!(!r.due(0, at(0)) && !r.due(0, at(60_000)), "nothing has changed");
        let mut renewed = Vec::new();
        for ms in (0..40_000).step_by(200) {
            // Four addresses in one second, and another change three seconds after the first renewal.
            let count = match ms { 0..=999 => 0, 1000..=1999 => 1 + (ms as u32 - 1000) / 250, 2000..=6999 => 4, _ => 5 };
            if r.due(count, at(ms)) { renewed.push(ms); }
        }
        assert_eq!(renewed.len(), 2, "{renewed:?}");
        assert!((3700..4200).contains(&renewed[0]) && renewed[1] >= renewed[0] + 10_000, "{renewed:?}");
    }

    /// Build 85: Windows takes the notice about addresses, and the hint stands in the announcement.
    #[test]
    fn b85_windows_takes_the_hint_and_the_notice() {
        watch_addresses();
        let instance = Instance::new("Example._newexplorer._tcp.local", "Example.local", 1234, "0123456789abcdef").unwrap();
        let raw = unsafe { &*instance.0 };
        assert_eq!(raw.dwPropertyCount, 1);
        let text = |p: windows::core::PWSTR| unsafe { p.to_string() }.unwrap();
        assert_eq!((text(unsafe { *raw.keys }), text(unsafe { *raw.values })), ("id".to_string(), "0123456789abcdef".to_string()));
        assert_eq!(unsafe { &*Instance::new("Example._newexplorer._tcp.local", "Example.local", 1234, "").unwrap().0 }.dwPropertyCount, 0);
    }

    #[test]
    fn rejected_name_logs_one_line_without_the_name() {
        let mut logged = Vec::new();
        assert!(resolve_names_or_log("secret.example", &mut |line| logged.push(line.to_string())).is_none());
        assert_eq!(logged.len(), 1);
        assert!(!logged[0].contains("secret"));
        assert!(!logged[0].contains("example"));
        assert!(crate::nxlog::export_line("lifecycle", "", serde_json::json!({"detail": logged[0]})).is_some());
    }

    #[test]
    #[ignore = "manual local DNS-SD registration trial on a Windows laptop"]
    fn advertise_then_withdraw() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let (service, host) = names(&super::super::detect_hostname()).unwrap();
        let name = service.replace("._newexplorer.", "._nxtrial.");
        let instance = Instance::new(&name, &host, listener.local_addr().unwrap().port(), "0123456789abcdef").unwrap();
        for _ in 0..2 {
            assert_eq!(instance.publish(true), 0);
            assert_eq!(instance.publish(false), 0);
        }
    }
}
