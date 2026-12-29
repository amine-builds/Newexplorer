//! DNS-SD for the Windows Companion. No credentials or shared paths in the announcement.
use std::sync::{mpsc, Arc, atomic::{AtomicBool, Ordering}};
use std::{thread, time::Duration};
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
    fn new(service: &str, host: &str, port: u16) -> Option<Self> {
        let wide = |s: &str| s.encode_utf16().chain([0]).collect::<Vec<_>>();
        let (service, host) = (wide(service), wide(host));
        let raw = unsafe {
            DnsServiceConstructInstance(PCWSTR(service.as_ptr()), PCWSTR(host.as_ptr()), None, None,
                port, 0, 0, 0, std::ptr::null(), std::ptr::null())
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

pub fn start(host: String, port: u16, enabled: Arc<AtomicBool>, stop: Arc<AtomicBool>) {
    let Some((service, host)) = resolve_names_or_log(&host, &mut |line| crate::nxlog::log(line)) else {
        return;
    };
    // Registration never blocks serving files. Windows also withdraws on process exit.
    let _ = thread::Builder::new().name("companion-dns".into()).spawn(move || {
        let Some(instance) = Instance::new(&service, &host, port) else {
            crate::nxlog::log("Discovery skipped: service instance could not be created");
            return;
        };
        let mut advertised = false;
        while !stop.load(Ordering::Acquire) {
            let want = enabled.load(Ordering::Acquire);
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
        let instance = Instance::new(&name, &host, listener.local_addr().unwrap().port()).unwrap();
        for _ in 0..2 {
            assert_eq!(instance.publish(true), 0);
            assert_eq!(instance.publish(false), 0);
        }
    }
}
