//! NewExplorer Companion v2.0.77 — Zero-CLI Wired USB + Fast LAN Companion for NewExplorer.
//!
//! Double-click `newexplorer-companion.exe` on Windows (no CMD/PowerShell needed!):
//!   - Runs quietly in the Windows System Tray and opens a standalone WebView2 desktop window.
//!   - Direction 1 (Laptop -> iPhone over USB): browse, search, preview, save & ZIP iPhone Photos
//!     and Files with no MTP/DCIM mess.
//!   - Direction 2 (iPhone -> Laptop over USB): automatically shares your chosen Windows folder
//!     back into NewExplorer's two-pane UI over the same USB-C cable (4-stream parallel speed,
//!     even with Wi-Fi off).
//!   - One-click "Start automatically with Windows" toggle in both the tray menu and desktop UI.
//!
//! Advanced CLI flags (`--root`, `--port`, `--token`, `--ready-file`, `--usb-loopback-host`)
//! remain supported for headless servers and automated testing.

mod awake;
mod away;
mod clipboard;
mod config;
mod crypto;
mod device;
mod ending;
mod file_id;
mod firewall;
mod fs_ops;
mod jobs;
mod lan;
mod launch;
mod my_devices;
mod notice;
mod nxlog;
mod ocr;
mod archive;
mod iso9660;
mod viewer;
mod model3d;
mod gcode;
mod threemf;
mod dxf;
mod tools;
mod pc_files;
mod phone_model;
mod phone_tunnel;
mod protocol;
mod report;
mod road;
mod rules;
mod save_job;
mod self_update;
mod server;
mod server_copy;
mod stages;
mod thumbs;
mod filethumbs;
mod tls;
mod trust;
mod preview_spool;
mod usb_bridge;
mod usbmux;
mod window_delete;
mod windows_tray;
mod wrong;
#[cfg(windows)]
mod discovery;
#[cfg(windows)]
mod desktop_window;

use std::env;
use std::fs;
use std::path::PathBuf;
use std::process;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, RwLock};
use std::thread;
use std::time::Duration;

use config::{strip_verbatim_prefix, AppConfig};
use crypto::generate_pairing_token;
use self_update::SelfUpdateTarget;
use server::{AuthMode, CompanionServer, ServerConfig, COMPANION_VERSION};
use usb_bridge::{is_existing_instance_running, UsbBridge, UsbBridgeConfig};
use usbmux::{UsbTransport, DEFAULT_IPHONE_USB_PORT, DEFAULT_REVERSE_USB_PORT};

fn print_help() {
    println!(
        "NewExplorer Companion v{COMPANION_VERSION} — Zero-CLI Wired USB + WebDAV Fast Companion\n\n\
         ZERO-CLI USAGE (Windows):\n\
           Double-click newexplorer-companion.exe (opens desktop window + System Tray icon).\n\n\
         CLI / ADVANCED OPTIONS:\n\
           --root <DIR>               Folder to share (default: saved config / Downloads)\n\
           --bind <IP>                LAN WebDAV listen address (default: 0.0.0.0)\n\
           --port <PORT>              LAN WebDAV listen port (default: 8088; use 0 for auto)\n\
           --ui-port <PORT>           Localhost USB Dashboard port (default: 8089)\n\
           --background               Start silently in tray without opening a desktop window\n\
           --no-browser               Do not launch the desktop window (legacy flag)\n\
           --no-usb                   Run LAN WebDAV server only (headless CLI mode)\n\
           --token <SECRET>           Access token (default: persistent random token)\n\
           --user <NAME>              Enable HTTP Basic auth username (requires --password)\n\
           --password <PASS>          Enable HTTP Basic auth password (requires --user)\n\
           --allow-anonymous          Disable authentication (trusted private LAN only)\n\
           --disable-fast-extensions  Serve standard RFC 4918 WebDAV only (for A/B testing)\n\
           --ready-file <PATH>        Write PORT=<n> once listening (for automation/tests)\n\
           --usb-loopback-host <IP>   Use loopback TCP instead of usbmuxd (for automated tests)\n\
           --usb-iphone-port <PORT>   Loopback iPhone server port (default: 27889)\n\
           --usb-reverse-port <PORT>  Loopback reverse tunnel port (default: 27890)\n\
           -v, --version              Print version\n\
           -h, --help                 Print this help"
    );
}

fn detect_hostname() -> String {
    for key in ["COMPUTERNAME", "HOSTNAME", "HOST"] {
        if let Ok(val) = env::var(key) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    "Windows-PC".to_string()
}

/// Build 63: a failure on one connection's thread is written to companion.log (what failed and
/// where), and only that thread ends. Before, the whole engine stopped without a word.
/// Build 85: with the file and the thread too.
fn install_panic_log() {
    std::panic::set_hook(Box::new(|info| {
        let (file, line) = info.location().map(|l| (l.file(), l.line())).unwrap_or(("unknown", 0));
        nxlog::panic_at(file, line, std::thread::current().name());
    }));
}

fn main() {
    install_panic_log();
    let args: Vec<String> = env::args().skip(1).collect();
    // Build 57: started with administrator rights only to swap in an update from the iPhone.
    if args.first().map(String::as_str) == Some(self_update::APPLY_UPDATE_ARG) {
        process::exit(self_update::apply_update_main(&args[1..]));
    }
    let mut root: Option<PathBuf> = None;
    let mut bind = "0.0.0.0".to_string();
    let mut port: Option<u16> = None;
    let mut ui_port: Option<u16> = None;
    let mut token: Option<String> = None;
    let mut user: Option<String> = None;
    let mut password: Option<String> = None;
    let mut allow_anonymous = false;
    let mut fast_extensions = true;
    let mut ready_file: Option<PathBuf> = None;
    let mut background = false;
    let mut no_browser = false;
    let mut no_usb = false;
    let mut explicit_cli = false;
    let mut loopback_host: Option<String> = None;
    let mut loopback_iphone_port: u16 = DEFAULT_IPHONE_USB_PORT;
    let mut loopback_reverse_port: u16 = DEFAULT_REVERSE_USB_PORT;
    let mut after_update_pid: Option<u32> = None;
    let mut update_test_target: Option<PathBuf> = None;

    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "-h" | "--help" => {
                print_help();
                return;
            }
            "-v" | "--version" => {
                println!("newexplorer-companion {COMPANION_VERSION}");
                return;
            }
            "--background" => {
                background = true;
                no_browser = true;
            }
            "--no-browser" => {
                no_browser = true;
            }
            "--no-usb" => {
                no_usb = true;
                explicit_cli = true;
            }
            "--usb" => {
                no_usb = false;
            }
            "--root" => {
                i += 1;
                root = args.get(i).map(PathBuf::from);
                explicit_cli = true;
            }
            "--bind" => {
                i += 1;
                if let Some(v) = args.get(i) {
                    bind = v.clone();
                }
                explicit_cli = true;
            }
            "--port" => {
                i += 1;
                match args.get(i).and_then(|v| v.parse::<u16>().ok()) {
                    Some(p) => port = Some(p),
                    None => {
                        eprintln!("error: invalid --port value");
                        process::exit(2);
                    }
                }
                explicit_cli = true;
            }
            "--ui-port" => {
                i += 1;
                match args.get(i).and_then(|v| v.parse::<u16>().ok()) {
                    Some(p) => ui_port = Some(p),
                    None => {
                        eprintln!("error: invalid --ui-port value");
                        process::exit(2);
                    }
                }
            }
            "--token" => {
                i += 1;
                token = args.get(i).cloned();
                explicit_cli = true;
            }
            "--user" => {
                i += 1;
                user = args.get(i).cloned();
                explicit_cli = true;
            }
            "--password" => {
                i += 1;
                password = args.get(i).cloned();
                explicit_cli = true;
            }
            "--allow-anonymous" => {
                allow_anonymous = true;
                explicit_cli = true;
            }
            "--disable-fast-extensions" => {
                fast_extensions = false;
                explicit_cli = true;
            }
            "--ready-file" => {
                i += 1;
                ready_file = args.get(i).map(PathBuf::from);
                explicit_cli = true;
                no_browser = true;
            }
            "--usb-loopback-host" => {
                i += 1;
                loopback_host = args.get(i).cloned();
                no_browser = true;
            }
            "--usb-iphone-port" => {
                i += 1;
                if let Some(p) = args.get(i).and_then(|v| v.parse::<u16>().ok()) {
                    loopback_iphone_port = p;
                }
            }
            "--usb-reverse-port" => {
                i += 1;
                if let Some(p) = args.get(i).and_then(|v| v.parse::<u16>().ok()) {
                    loopback_reverse_port = p;
                }
            }
            // Started by an older Companion that installed this one: wait until it has quit.
            "--after-update" => {
                i += 1;
                after_update_pid = args.get(i).and_then(|v| v.parse::<u32>().ok());
            }
            // CI only: accept phone updates into this file instead of replacing the running program.
            "--self-update-test-target" => {
                i += 1;
                update_test_target = args.get(i).map(PathBuf::from);
            }
            other => {
                // Drag-and-drop a folder onto newexplorer-companion.exe updates shared root & opens UI!
                if !other.starts_with('-') && root.is_none() {
                    root = Some(PathBuf::from(other));
                } else {
                    eprintln!("error: unknown argument '{other}' (use --help)");
                    process::exit(2);
                }
            }
        }
        i += 1;
    }

    if let Some(pid) = after_update_pid {
        self_update::wait_for_process_exit(pid, Duration::from_secs(20));
    }

    // Headless CLI mode (used by CI tests or explicit `--root/--port/--token/--ready-file` without loopback USB).
    let gui_tray_mode = !explicit_cli && loopback_host.is_none();

    let cfg_path = AppConfig::default_config_path();
    let mut app_cfg = if gui_tray_mode {
        AppConfig::load_or_create(&cfg_path)
    } else {
        AppConfig {
            shared_root: root
                .clone()
                .unwrap_or_else(|| env::current_dir().unwrap_or_else(|_| PathBuf::from("."))),
            lan_enabled: true,
            lan_port: port.unwrap_or(8088),
            ui_port: ui_port.unwrap_or(8089),
            lan_token: token
                .clone()
                .unwrap_or_else(|| generate_pairing_token().unwrap_or_else(|_| "NEWEXPLORER".into())),
            // Command-line servers (CI tests, scripts) are run with a password chosen for them.
            allow_shared_webdav: true,
        }
    };

    if let Some(ref dropped_root) = root {
        if let Ok(canon) = fs::canonicalize(dropped_root) {
            if canon.is_dir() {
                app_cfg.shared_root = canon;
                if gui_tray_mode {
                    let _ = app_cfg.save(&cfg_path);
                }
            }
        }
    }

    let chosen_ui_port = ui_port.unwrap_or(app_cfg.ui_port);

    // Zero-CLI single-instance check: if already running in the Windows System Tray,
    // double-clicking the .exe simply opens the desktop dashboard and exits cleanly.
    if gui_tray_mode {
        nxlog::log(&format!("start v{COMPANION_VERSION} (dashboard port {chosen_ui_port}, background {background})"));
        let _ = fs::remove_file(nxlog::path().with_file_name("engine-quit"));
    }
    if gui_tray_mode && is_existing_instance_running(chosen_ui_port) {
        nxlog::log("another engine already answers on the dashboard port, so this one exits");
        if !background && !no_browser {
            windows_tray::show_existing_dashboard();
        }
        return;
    }
    if gui_tray_mode { ending::started(); }

    // Hide the console window when double-clicked from Explorer or launched at Windows Startup.
    if gui_tray_mode {
        #[cfg(windows)]
        launch::let_go_of_own_console();
    }

    let canonical = match fs::canonicalize(&app_cfg.shared_root) {
        Ok(p) if p.is_dir() => p,
        _ => {
            let fallback = AppConfig::default_shared_root();
            fs::canonicalize(&fallback).unwrap_or(fallback)
        }
    };
    app_cfg.shared_root = canonical.clone();

    let auth = if allow_anonymous {
        AuthMode::Anonymous
    } else if let (Some(u), Some(p)) = (user, password) {
        AuthMode::Basic {
            username: u,
            password: p,
        }
    } else {
        let secret = match token {
            Some(t) if !t.is_empty() => t,
            _ => app_cfg.lan_token.clone(),
        };
        AuthMode::Token(secret)
    };

    let reverse_token = match &auth {
        AuthMode::Token(t) => t.clone(),
        _ => generate_pairing_token().unwrap_or_else(|_| "USBSESSION".to_string()),
    };

    let hostname = detect_hostname();
    let shared_root = Arc::new(RwLock::new(canonical.clone()));
    // "Share over Wi-Fi" from the saved settings; command-line servers always share.
    let lan_enabled = Arc::new(AtomicBool::new(!gui_tray_mode || app_cfg.lan_enabled));
    // Build 76 review (B76-03): "Allow other WebDAV apps (shared password)", off unless turned on in the
    // Companion window. Command-line servers are started with their password on purpose and keep it.
    let shared_password = Arc::new(AtomicBool::new(!gui_tray_mode || app_cfg.allow_shared_webdav));
    let self_update_target = match update_test_target {
        Some(path) => Some(SelfUpdateTarget {
            exe_path: path,
            relaunch: false,
            #[cfg(test)]
            test_build: None,
        }),
        None => SelfUpdateTarget::production(),
    };
    let phone_transfers: server::SharedPhoneTransfers = Default::default();
    let phone_tunnels = phone_tunnel::PhoneTunnels::new();
    // Build 86: Away gets its way in from outside below, once the server at home is there.
    let away = away::SharedAway::default();
    // HTTPS for Wi-Fi, with a certificate kept beside the settings so its fingerprint stays the same.
    let tls = match tls::CompanionTls::load_or_create(&tls::default_dir(&cfg_path)) {
        Ok(t) => Some(Arc::new(t)),
        Err(e) => {
            eprintln!("HTTPS setup failed. LAN sharing disabled: {e}");
            nxlog::log("TLS setup failed. LAN sharing disabled");
            lan_enabled.store(false, std::sync::atomic::Ordering::SeqCst);
            None
        }
    };
    // The USB bridge and dashboard run unless explicitly disabled (`--no-usb` or pure headless `--ready-file` without loopback USB).
    let start_usb = !no_usb && (gui_tray_mode || loopback_host.is_some() || ui_port.is_some());
    // Build 84: only the cable part gets this secret. Without it no connection counts as the cable.
    let cable = match start_usb.then(road::CableSecret::new) {
        Some(Ok(secret)) => Some(secret),
        Some(Err(e)) => {
            eprintln!("warning: could not start the USB part: {e}");
            nxlog::log(&format!("no random secret for the cable: {:?}", e.kind()));
            None
        }
        None => None,
    };
    let dav_cfg = ServerConfig {
        phone_transfers: phone_transfers.clone(),
        root: shared_root.clone(),
        hostname: hostname.clone(),
        auth: auth.clone(),
        fast_extensions,
        max_streams: 4,
        lan_enabled: lan_enabled.clone(),
        thumbnails: thumbs::supported(),
        self_update: self_update_target.clone(),
        tls: tls.clone(),
        phone_tunnels: phone_tunnels.clone(),
        away: away.clone(),
        peer_id: tls::peer_id(tls.as_deref(), &tls::default_dir(&cfg_path)),
        // Build 75 (NX075-07): screen-size pictures for the iPhone viewer, where the Shell can make them.
        previews: thumbs::supported()
            .then(|| Arc::new(server::PreviewCache::new(server::PREVIEW_CACHE_BYTES, thumbs::preview_jpeg))),
        shared_password: shared_password.clone(),
        gate: server::Gate::Open,
        cable: cable.clone(),
        road: Default::default(),
        visit: None,
        reach: Default::default(),
        shared: None,
    };

    let dav_port = port.unwrap_or(app_cfg.lan_port);
    let primary_bind = if tls.is_none() { format!("127.0.0.1:{dav_port}") } else { format!("{bind}:{dav_port}") };
    let srv = match CompanionServer::bind(&primary_bind, dav_cfg.clone()) {
        Ok(s) => s,
        Err(e) if gui_tray_mode => {
            // In Zero-CLI mode, never fail to launch just because 8088 is in use — fall back to an ephemeral port!
            // DNS-SD announces the actual port chosen below.
            nxlog::log(&format!("Wi-Fi bind failed: {:?}, using spare port", e.kind()));
            CompanionServer::bind(if tls.is_none() { "127.0.0.1:0" } else { "0.0.0.0:0" }, dav_cfg).unwrap_or_else(|_| {
                eprintln!("error: failed to bind WebDAV server: {e}");
                ending::says(ending::Why::NoPort);
                process::exit(1);
            })
        }
        Err(e) => {
            eprintln!("error: failed to bind {primary_bind}: {e}");
            process::exit(1);
        }
    };

    let actual_dav_addr = srv.local_addr();
    let dav_shutdown = srv.shutdown_handle();
    // Only the desktop's HTTPS listener participates. Headless tests and USB stay private.
    #[cfg(windows)]
    if gui_tray_mode && tls.is_some() && actual_dav_addr.ip().is_unspecified() {
        let hint = tls.as_ref().map(|t| trust::found_hint(t.fingerprint())).unwrap_or_default();
        discovery::start(hostname.clone(), hint, actual_dav_addr.port(), lan_enabled.clone(), dav_shutdown.clone());
    }
    let lan = lan::LanAddress::new(actual_dav_addr, tls.is_some());
    let lan_fingerprint = tls.as_ref().map(|t| t.fingerprint().to_string()).unwrap_or_default();
    // Build 76 (NX076-09): the trusted iPhones, approved on both sides, with their keys protected for
    // this Windows account. A Build 58-75 list is turned into entries that wait for a new pairing.
    phone_tunnels.use_trust_store(&tls::default_dir(&cfg_path), &lan_fingerprint);
    // Build 86: the door for calls from outside. Nobody listens there before somebody opens Away in the window. A Companion that was
    // started with a command has none.
    if gui_tray_mode { away.use_way(Arc::new(away::door::Door::new(&away, srv.rooms()))); }
    // `away.json` beside the settings. If Away was open, it goes on for the rest of its time.
    away.use_dir(&tls::default_dir(&cfg_path));
    // Build 83 (section 6, rules 1-2): remove any old saved transfer-tuning settings and old bench folders once.
    stages::clear_saved_tuning(&tls::default_dir(&cfg_path));
    stages::sweep_old_bench_dirs(&tls::default_dir(&cfg_path));
    stages::init(&tls::default_dir(&cfg_path));
    // Build 80 (NX080-05): the folder that Send report writes into.
    report::init(&tls::default_dir(&cfg_path));
    let local_dav_connect = format!("127.0.0.1:{}", actual_dav_addr.port())
        .parse()
        .unwrap();

    // Start the Fast Companion WebDAV server thread.
    let dav_handle = thread::spawn(move || {
        let _ = srv.serve();
    });

    // Listening now, so the build this one replaced is no longer needed.
    if let Some(target) = self_update_target.as_ref().filter(|t| t.relaunch) {
        self_update::cleanup_after_update(target);
    }

    // Start the Bidirectional USB Bridge & Dashboard.
    let usb_bridge = if let Some(cable) = cable {
        let transport = match loopback_host {
            Some(host) => UsbTransport::Loopback {
                host,
                iphone_port: loopback_iphone_port,
                reverse_port: loopback_reverse_port,
            },
            None => UsbTransport::Usbmuxd,
        };
        let ui_bind = format!("127.0.0.1:{chosen_ui_port}");
        let bridge_cfg = UsbBridgeConfig {
            phone_transfers: phone_transfers.clone(),
            transport,
            local_dav_addr: local_dav_connect,
            reverse_token: reverse_token.clone(),
            hostname: hostname.clone(),
            shared_root: shared_root.clone(),
            config_path: if gui_tray_mode { Some(cfg_path) } else { None },
            app_config: Arc::new(RwLock::new(app_cfg.clone())),
            lan: lan.clone(),
            lan_token: reverse_token.clone(),
            lan_fingerprint: lan_fingerprint.clone(),
            lan_enabled: lan_enabled.clone(),
            shared_password: shared_password.clone(),
            phone_tunnels: phone_tunnels.clone(),
            away: away.clone(),
            cable,
        };
        match UsbBridge::start(&ui_bind, bridge_cfg) {
            Ok(b) => Some(b),
            Err(e) => {
                eprintln!("warning: could not bind USB dashboard on {ui_bind}: {e}");
                nxlog::log(&format!("dashboard bind failed: {:?}",e.kind()));
                None
            }
        }
    } else {
        None
    };

    println!("NewExplorer Companion v{COMPANION_VERSION}");
    println!("  Host:   {hostname}");
    println!("  Folder: {}", strip_verbatim_prefix(&canonical));
    println!(
        "  Mode:   {}",
        if fast_extensions {
            "USB Bridge + WebDAV Fast Companion (4-stream parallel I/O, JSON list, search, SHA-256)"
        } else {
            "Standard WebDAV only"
        }
    );
    println!("  LAN:    {}", lan.url().unwrap_or_else(|| "no network yet".into()));
    if !lan_fingerprint.is_empty() {
        println!("  HTTPS:  SHA-256 {lan_fingerprint}");
    }
    if let Some(ref b) = usb_bridge {
        println!("  USB UI: http://{}", b.ui_addr());
    }
    match &auth {
        AuthMode::Token(tok) => println!("  Token:  {tok}"),
        AuthMode::Basic { username, .. } => println!("  Auth:   Basic (user: {username})"),
        AuthMode::Anonymous => println!("  Auth:   NONE (anonymous LAN mode)"),
    }

    if let Some(path) = ready_file {
        let mut ready_txt = format!("PORT={}\n", actual_dav_addr.port());
        if let Some(ref b) = usb_bridge {
            ready_txt.push_str(&format!("UI_PORT={}\n", b.ui_addr().port()));
        }
        let _ = fs::write(&path, ready_txt);
    }

    if gui_tray_mode {
        if let Some(ref b) = usb_bridge {
            let ui_url = format!("http://127.0.0.1:{}", b.ui_addr().port());
            if !background && !no_browser {
                windows_tray::open_dashboard(&ui_url);
            }
            let bridge_stop = b.shutdown_handle();
            windows_tray::run_tray_loop(ui_url, bridge_stop.clone());
            // Nothing else has said why.
            ending::says(ending::Why::NoTray);
            // Build 84: a deletion of the window ends first, no new one starts.
            window_delete::DELETIONS.close();
            // Build 63: tells the window that the engine stopped on purpose (Quit, or an update),
            // so it doesn't start it again.
            let _ = fs::write(nxlog::path().with_file_name("engine-quit"), b"quit");
            bridge_stop.store(true, std::sync::atomic::Ordering::SeqCst);
            dav_shutdown.store(true, std::sync::atomic::Ordering::SeqCst);
            window_delete::DELETIONS.settle(window_delete::REST);
            return;
        }
    }

    let _ = dav_handle.join();
}
