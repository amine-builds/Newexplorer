// NewExplorer Companion window for Windows (build 55).
//
// A Tauri 2 window (Rust + WebView2) that shows the screens served by the Companion engine,
// newexplorer-companion.exe, on 127.0.0.1. The engine keeps doing all the work (USB, Wi-Fi,
// files, transfers); this window only draws it. Closing the window leaves the engine in the tray.
#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use tauri::ipc::CapabilityBuilder;
use tauri::webview::PageLoadEvent;
use tauri::window::{Effect, EffectsBuilder};
use tauri::{AppHandle, Manager, Url, WebviewUrl, WebviewWindow, WebviewWindowBuilder};

const BUILD: &str = env!("CARGO_PKG_VERSION");
const DEFAULT_UI_PORT: u16 = 8089;
const PAGES: [&str; 5] = ["home", "thispc", "photos", "files", "settings"];

/// Whether Windows is drawing the acrylic backdrop right now.
static ACRYLIC: AtomicBool = AtomicBool::new(false);

#[derive(Default)]
struct Options {
    port: Option<u16>,
    page: Option<String>,
}

/// --ui-url http://127.0.0.1:PORT/ (from the engine's tray) and --page NAME (one section).
fn parse_args(args: &[String]) -> Options {
    let mut o = Options::default();
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--ui-url" if i + 1 < args.len() => {
                i += 1;
                if let Ok(u) = Url::parse(&args[i]) {
                    let local = matches!(u.host_str(), Some("127.0.0.1") | Some("localhost"));
                    if u.scheme() == "http" && local {
                        o.port = u.port();
                    }
                }
            }
            "--page" if i + 1 < args.len() => {
                i += 1;
                let p = args[i].to_ascii_lowercase();
                if PAGES.contains(&p.as_str()) {
                    o.page = Some(p);
                }
            }
            _ => {}
        }
        i += 1;
    }
    o
}

/// The port the engine was set to in %APPDATA%\NewExplorer\config.json, else 8089.
fn configured_port() -> u16 {
    let Some(appdata) = std::env::var_os("APPDATA") else { return DEFAULT_UI_PORT };
    let path = PathBuf::from(appdata).join("NewExplorer").join("config.json");
    std::fs::read_to_string(path)
        .ok()
        .and_then(|t| serde_json::from_str::<serde_json::Value>(&t).ok())
        .and_then(|v| v["ui_port"].as_u64())
        .filter(|p| *p > 0 && *p < 65536)
        .map(|p| p as u16)
        .unwrap_or(DEFAULT_UI_PORT)
}

fn engine_healthy(port: u16) -> bool {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    let Ok(mut s) = TcpStream::connect_timeout(&addr, Duration::from_millis(600)) else { return false };
    let _ = s.set_read_timeout(Some(Duration::from_secs(2)));
    let req = format!("GET /_nx_ui/health HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n");
    if s.write_all(req.as_bytes()).is_err() {
        return false;
    }
    let mut buf = Vec::new();
    let _ = s.read_to_end(&mut buf);
    let text = String::from_utf8_lossy(&buf);
    text.contains("200 OK") && text.contains("\"ok\":true")
}

// Independent rotation avoids racing the engine writer. Both use UTC milliseconds.
fn log(line: &str) {
    write_row(serde_json::json!({"stage":"watchdog","detail":line}));
}

fn write_row(own: serde_json::Value) {
    static SEQ: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    static LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());
    let _guard=LOCK.lock().unwrap_or_else(|p|p.into_inner());
    let Some(appdata) = std::env::var_os("APPDATA") else { return };
    let dir=PathBuf::from(appdata).join("NewExplorer");
    let _=std::fs::create_dir_all(&dir);
    let path=dir.join("window.log");
    if std::fs::metadata(&path).is_ok_and(|m|m.len()>1024*1024)
        && std::fs::rename(&path,dir.join("window.old.log")).is_err() { return; }
    if let Ok(mut f)=std::fs::OpenOptions::new().create(true).append(true).open(path) {
        let ms=std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).unwrap_or_default().as_millis() as u64;
        let mut row=serde_json::json!({"schema":72, "component":"window","build":BUILD,
            "seq":SEQ.fetch_add(1,Ordering::Relaxed), "utc_ms":ms,"pid":std::process::id()});
        if let (Some(row),Some(own))=(row.as_object_mut(),own.as_object()) { row.extend(own.clone()); }
        let _=writeln!(f,"{row}");
    }
}

/// Build 85: a panic of the window's own program says the file and the line too. Only the file's name in the code, never a path.
fn install_panic_log() {
    let before=std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let (file,line)=info.location().map(|l|(l.file(),l.line())).unwrap_or(("unknown",0));
        write_row(serde_json::json!({"stage":"panic","data":{"src_file":source_name(file),"src_line":line,"thread":"window"}}));
        before(info);
    }));
}

/// `main` of `src/main.rs`.
fn source_name(file: &str) -> String {
    let name=file.rsplit(['/','\\']).next().unwrap_or("");
    name.strip_suffix(".rs").unwrap_or(name).chars().take(32).map(|c| if c.is_ascii_alphanumeric() {c} else {'_'}).collect()
}

/// Something answers on the port at all (a hung engine, or another program).
fn port_taken(port: u16) -> bool {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    TcpStream::connect_timeout(&addr, Duration::from_millis(600)).is_ok()
}

/// Stops NewExplorer engines that don't answer (hung, or left over from an older version), so a
/// fresh one can open the ports. Only processes named newexplorer-companion.exe.
#[cfg(windows)]
fn stop_stuck_engines() -> bool {
    use std::os::windows::process::CommandExt;
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let done = std::process::Command::new("taskkill")
        .args(["/F", "/T", "/IM", "newexplorer-companion.exe"])
        .creation_flags(CREATE_NO_WINDOW)
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false);
    if done {
        // Give Windows a moment to free the ports.
        thread::sleep(Duration::from_millis(800));
    }
    done
}

#[cfg(not(windows))]
fn stop_stuck_engines() -> bool {
    false
}

/// Starts newexplorer-companion.exe, which the setup file puts beside this window, in the tray.
fn start_engine() -> bool {
    let Some(dir) = std::env::current_exe().ok().and_then(|e| e.parent().map(PathBuf::from)) else { return false };
    let exe = dir.join("newexplorer-companion.exe");
    if !exe.is_file() {
        return false;
    }
    let mut cmd = std::process::Command::new(exe);
    // Build 80: the engine gets none of this window's handles.
    cmd.arg("--background").current_dir(&dir)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        const CREATE_NO_WINDOW: u32 = 0x0800_0000;
        cmd.creation_flags(CREATE_NO_WINDOW);
    }
    cmd.spawn().is_ok()
}

/// Acrylic only on Windows 11 with Transparency effects on. Windows 10 gets the solid light look.
#[cfg(windows)]
fn acrylic_available() -> bool {
    use winreg::enums::{HKEY_CURRENT_USER, HKEY_LOCAL_MACHINE};
    use winreg::RegKey;
    let build: u32 = RegKey::predef(HKEY_LOCAL_MACHINE)
        .open_subkey("SOFTWARE\\Microsoft\\Windows NT\\CurrentVersion")
        .and_then(|k| k.get_value::<String, _>("CurrentBuildNumber"))
        .ok()
        .and_then(|s| s.trim().parse().ok())
        .unwrap_or(0);
    if build < 22000 {
        return false;
    }
    RegKey::predef(HKEY_CURRENT_USER)
        .open_subkey("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize")
        .and_then(|k| k.get_value::<u32, _>("EnableTransparency"))
        .map(|v| v != 0)
        .unwrap_or(true)
}

#[cfg(not(windows))]
fn acrylic_available() -> bool {
    false
}

fn acrylic_effects() -> tauri::utils::config::WindowEffectsConfig {
    EffectsBuilder::new().effect(Effect::Acrylic).build()
}

/// Windows 11 rounds the window's corners (8 px) like any other app window.
#[cfg(windows)]
fn round_corners(win: &WebviewWindow) {
    use raw_window_handle::{HasWindowHandle, RawWindowHandle};
    use windows_sys::Win32::Graphics::Dwm::{DwmSetWindowAttribute, DWMWA_WINDOW_CORNER_PREFERENCE, DWMWCP_ROUND};
    let Ok(handle) = win.window_handle() else { return };
    if let RawWindowHandle::Win32(h) = handle.as_raw() {
        let pref = DWMWCP_ROUND;
        unsafe {
            DwmSetWindowAttribute(
                h.hwnd.get() as _,
                DWMWA_WINDOW_CORNER_PREFERENCE as _,
                &pref as *const _ as *const _,
                std::mem::size_of_val(&pref) as u32,
            );
        }
    }
}

#[cfg(not(windows))]
fn round_corners(_win: &WebviewWindow) {}

fn tell_page(win: &WebviewWindow) {
    let on = ACRYLIC.load(Ordering::Relaxed);
    let _ = win.eval(&format!("window.nxNative&&window.nxNative({{acrylic:{on}}})"));
}

fn show_page(win: &WebviewWindow, page: &str) {
    let _ = win.eval(&format!("window.nxGo&&window.nxGo({})", serde_json::Value::from(page)));
}

/// Finds or starts the engine, then lets the engine's pages use the window and opens them.
fn connect(app: AppHandle, opts: Options) {
    let Some(win) = app.get_webview_window("main") else { return };
    let port = opts.port.unwrap_or_else(configured_port);
    if !engine_healthy(port) {
        // An engine that holds the port but doesn't answer is stuck: stop it and start a fresh one.
        let held = port_taken(port);
        let stopped = stop_stuck_engines();
        log(&format!("engine not answering on port {port} (port in use: {held}); stopped old engines: {stopped}"));
        let started = start_engine();
        let deadline = Instant::now() + Duration::from_secs(if started { 20 } else { 3 });
        while !engine_healthy(port) {
            if Instant::now() > deadline {
                let text = if !started {
                    "The Companion engine is missing. Reinstall NewExplorer Companion.".to_string()
                } else if port_taken(port) {
                    format!("Another program is using port {port}, which the Companion engine needs. Restart your PC and open NewExplorer Companion again.")
                } else {
                    "The Companion engine didn't start. Restart your PC, or reinstall NewExplorer Companion. Details are in %APPDATA%\\NewExplorer\\companion.log.".to_string()
                };
                log("engine still not answering after 20 s");
                let _ = win.eval(&format!("window.nxSplashError&&window.nxSplashError({})", serde_json::Value::from(text)));
                return;
            }
            thread::sleep(Duration::from_millis(250));
        }
    }
    // Only the engine on this PC, on this port, may use the window controls and the folder picker.
    let cap = CapabilityBuilder::new("engine")
        .remote(format!("http://127.0.0.1:{port}/*"))
        .window("main")
        .permission("core:window:allow-start-dragging")
        .permission("core:window:allow-internal-toggle-maximize")
        .permission("core:window:allow-toggle-maximize")
        .permission("core:window:allow-minimize")
        .permission("core:window:allow-close")
        .permission("core:window:allow-is-maximized")
        .permission("core:event:allow-listen")
        .permission("core:event:allow-unlisten")
        .permission("dialog:allow-open");
    if app.add_capability(cap).is_err() {
        let _ = win.eval("window.nxSplashError&&window.nxSplashError('The window could not connect to the Companion engine. Reinstall NewExplorer Companion.')");
        return;
    }
    let mut url = format!("http://127.0.0.1:{port}/app/");
    if let Some(p) = opts.page {
        url.push('#');
        url.push_str(&p);
    }
    if let Ok(u) = Url::parse(&url) {
        let _ = win.navigate(u.clone());
        watch_engine(app.clone(), port, u);
    }
}

/// True when the engine wrote that it stopped on purpose (Quit in the tray, or an update).
fn engine_quit_on_purpose() -> bool {
    std::env::var_os("APPDATA")
        .map(|a| PathBuf::from(a).join("NewExplorer").join("engine-quit").is_file())
        .unwrap_or(false)
}

/// Build 63: the window keeps an eye on the engine. If it stops (nothing on the port for two
/// checks) or hangs (holds the port without answering for 30 s), the window starts a fresh one and
/// reloads its page. Before, the window only started the engine when it opened.
fn watch_engine(app: AppHandle, port: u16, url: Url) {
    thread::spawn(move || {
        let mut misses = 0u32;
        let mut restarts: Vec<Instant> = Vec::new();
        let mut told_quit = false;
        loop {
            thread::sleep(Duration::from_secs(3));
            if engine_healthy(port) {
                misses = 0;
                told_quit = false;
                continue;
            }
            misses += 1;
            let held = port_taken(port);
            if (held && misses < 10) || (!held && misses < 2) {
                continue;
            }
            if engine_quit_on_purpose() {
                if !told_quit {
                    log("engine was closed on purpose (Quit or update); not starting it again");
                    told_quit = true;
                }
                misses = 0;
                continue;
            }
            restarts.retain(|t| t.elapsed() < Duration::from_secs(600));
            if restarts.len() >= 5 {
                log("engine stopped 5 times in 10 minutes; not starting it again");
                return;
            }
            restarts.push(Instant::now());
            let stopped = if held { stop_stuck_engines() } else { false };
            let started = start_engine();
            log(&format!("engine stopped answering (port in use: {held}); stopped it: {stopped}; started a new one: {started}"));
            let deadline = Instant::now() + Duration::from_secs(20);
            while !engine_healthy(port) && Instant::now() < deadline {
                thread::sleep(Duration::from_millis(250));
            }
            if engine_healthy(port) {
                log("engine is back; reloaded the window");
                if let Some(win) = app.get_webview_window("main") {
                    let _ = win.navigate(url.clone());
                }
            }
            misses = 0;
        }
    });
}

/// Follows Windows when Transparency effects are turned on or off while the window is open.
fn watch_transparency(app: AppHandle) {
    thread::spawn(move || loop {
        thread::sleep(Duration::from_secs(2));
        let now = acrylic_available();
        if now == ACRYLIC.swap(now, Ordering::Relaxed) {
            continue;
        }
        let Some(win) = app.get_webview_window("main") else { return };
        let _ = if now { win.set_effects(acrylic_effects()) } else { win.set_effects(None) };
        tell_page(&win);
    });
}

fn main() {
    install_panic_log();
    let args: Vec<String> = std::env::args().skip(1).collect();
    let opts = parse_args(&args);
    tauri::Builder::default()
        // One window at a time: a second start (Start menu, the tray's Open) brings this one forward.
        .plugin(tauri_plugin_single_instance::init(|app, argv, _cwd| {
            let o = parse_args(argv.get(1..).unwrap_or(&[]));
            if let Some(w) = app.get_webview_window("main") {
                let _ = w.unminimize();
                let _ = w.show();
                let _ = w.set_focus();
                if let Some(p) = o.page {
                    show_page(&w, &p);
                }
            }
        }))
        .plugin(tauri_plugin_dialog::init())
        .setup(move |app| {
            let acrylic = acrylic_available();
            ACRYLIC.store(acrylic, Ordering::Relaxed);
            let init = format!("window.__NX_NATIVE__={{acrylic:{acrylic},build:{}}};", serde_json::Value::from(BUILD));
            let mut b = WebviewWindowBuilder::new(app, "main", WebviewUrl::App("index.html".into()))
                .title("NewExplorer Companion")
                .inner_size(1220.0, 800.0)
                .min_inner_size(980.0, 640.0)
                .center()
                .decorations(false)
                .transparent(true)
                .shadow(true)
                .resizable(true)
                .visible(false)
                // Files dropped from File Explorer reach the page as normal drops.
                .disable_drag_drop_handler()
                .initialization_script(&init)
                .on_page_load(|w, p| {
                    if p.event() == PageLoadEvent::Finished {
                        tell_page(&w);
                    }
                });
            if acrylic {
                b = b.effects(acrylic_effects());
            }
            let win = b.build()?;
            round_corners(&win);
            win.show()?;
            let handle = app.handle().clone();
            thread::spawn(move || connect(handle, opts));
            watch_transparency(app.handle().clone());
            Ok(())
        })
        .run(tauri::generate_context!())
        .expect("NewExplorer Companion window failed to start");
}

#[cfg(test)]
mod tests {
    use super::*;

    fn a(v: &[&str]) -> Vec<String> {
        v.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn a_panic_names_the_file_of_the_code_only() {
        assert_eq!(source_name("C:\\Users\\somebody\\src\\main.rs"), "main");
        assert_eq!(source_name("src/window shell.rs"), "window_shell");
    }

    #[test]
    fn reads_the_engine_url_and_page() {
        let o = parse_args(&a(&["--ui-url", "http://127.0.0.1:8123/", "--page", "Photos"]));
        assert_eq!(o.port, Some(8123));
        assert_eq!(o.page.as_deref(), Some("photos"));
    }

    #[test]
    fn ignores_urls_that_are_not_this_pc() {
        assert_eq!(parse_args(&a(&["--ui-url", "http://example.com:8123/"])).port, None);
        assert_eq!(parse_args(&a(&["--ui-url", "https://127.0.0.1:8123/"])).port, None);
        assert_eq!(parse_args(&a(&["--page", "evil"])).page, None);
    }
}
