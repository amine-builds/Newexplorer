//! Native Windows system tray icon and desktop window launcher.
//! On non-Windows platforms, compiles as lightweight no-op stubs.

use std::sync::atomic::AtomicBool;
use std::sync::Arc;

#[cfg(windows)]
mod win {
    use super::*;
    use std::ffi::{OsStr, OsString};
    use std::os::windows::ffi::{OsStrExt, OsStringExt};
    use std::path::{Path, PathBuf};
    use std::ptr;
    use std::sync::atomic::{AtomicIsize, Ordering};
    use std::sync::OnceLock;

    use crate::config::{is_autostart_enabled, set_autostart_enabled};
    use crate::ending::{says, Why};

    type Hwnd = isize;
    type Hinstance = isize;
    type Hicon = isize;
    type Hmenu = isize;
    type Wparam = usize;
    type Lparam = isize;
    type Lresult = isize;

    const WM_DESTROY: u32 = 0x0002;
    const WM_CLOSE: u32 = 0x0010;
    const WM_ENDSESSION: u32 = 0x0016;
    /// Windows closes this program for a setup, and the session goes on.
    const ENDSESSION_CLOSEAPP: isize = 1;
    const WM_COMMAND: u32 = 0x0111;
    const WM_APP: u32 = 0x8000;
    const WM_TRAYICON: u32 = WM_APP + 1;
    const WM_LBUTTONUP: isize = 0x0202;
    const WM_LBUTTONDBLCLK: isize = 0x0203;
    const WM_RBUTTONUP: isize = 0x0205;

    const NIM_ADD: u32 = 0x0000_0000;
    const NIM_MODIFY: u32 = 0x0000_0001;
    const NIM_DELETE: u32 = 0x0000_0002;
    const NIF_MESSAGE: u32 = 0x0000_0001;
    const NIF_ICON: u32 = 0x0000_0002;
    const NIF_TIP: u32 = 0x0000_0004;
    const NIF_INFO: u32 = 0x0000_0010;
    /// Not while Windows is told to be quiet.
    const NIIF_RESPECT_QUIET_TIME: u32 = 0x0000_0080;
    /// The notice was clicked (`WM_USER` + 5).
    const NIN_BALLOONUSERCLICK: isize = 0x0405;

    const MF_STRING: u32 = 0x0000_0000;
    const MF_CHECKED: u32 = 0x0000_0008;
    const MF_SEPARATOR: u32 = 0x0000_0800;
    const TPM_BOTTOMALIGN: u32 = 0x0020;
    const TPM_LEFTALIGN: u32 = 0x0000;

    const IDI_APPLICATION: *const u16 = 32512 as *const u16;
    // The NewExplorer icon that build.rs puts into the .exe (assets/companion.rc).
    const APP_ICON: *const u16 = 1 as *const u16;
    const IMAGE_ICON: u32 = 1;
    const SM_CXICON: i32 = 11;
    const SM_CYICON: i32 = 12;
    const SM_CXSMICON: i32 = 49;
    const SM_CYSMICON: i32 = 50;

    /// The app icon at the system's large or small size, or Windows' generic icon if the resource is missing.
    unsafe fn app_icon(instance: Hinstance, small: bool) -> Hicon {
        let (cx, cy) = if small { (SM_CXSMICON, SM_CYSMICON) } else { (SM_CXICON, SM_CYICON) };
        let icon = LoadImageW(instance, APP_ICON, IMAGE_ICON, GetSystemMetrics(cx), GetSystemMetrics(cy), 0);
        if icon != 0 { icon as Hicon } else { LoadIconW(0, IDI_APPLICATION) }
    }

    const CMD_OPEN: usize = 1001;
    const CMD_AUTOSTART: usize = 1002;
    const CMD_QUIT: usize = 1003;
    /// Build 83: a self-update leaves this way. The window stays, because the new Companion comes in a moment.
    const CMD_UPDATED: usize = 1004;

    /// The title of the window in Windows/Desktop. The tray's own hidden window has it too.
    const WINDOW_TITLE: &str = "NewExplorer Companion";
    const PROCESS_QUERY_LIMITED_INFORMATION: u32 = 0x1000;

    #[repr(C)]
    struct Point {
        x: i32,
        y: i32,
    }

    #[repr(C)]
    struct Msg {
        hwnd: Hwnd,
        message: u32,
        wparam: Wparam,
        lparam: Lparam,
        time: u32,
        pt: Point,
        lprivate: u32,
    }

    #[repr(C)]
    struct WndClassW {
        style: u32,
        lpfn_wnd_proc: unsafe extern "system" fn(Hwnd, u32, Wparam, Lparam) -> Lresult,
        cb_cls_extra: i32,
        cb_wnd_extra: i32,
        h_instance: Hinstance,
        h_icon: Hicon,
        h_cursor: isize,
        hbr_background: isize,
        lpsz_menu_name: *const u16,
        lpsz_class_name: *const u16,
    }

    #[repr(C)]
    struct NotifyIconDataW {
        cb_size: u32,
        hwnd: Hwnd,
        u_id: u32,
        u_flags: u32,
        u_callback_message: u32,
        h_icon: Hicon,
        sz_tip: [u16; 128],
        dw_state: u32,
        dw_state_mask: u32,
        sz_info: [u16; 256],
        u_timeout_or_version: u32,
        sz_info_title: [u16; 64],
        dw_info_flags: u32,
        guid_item: [u8; 16],
        h_balloon_icon: Hicon,
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GetModuleHandleW(name: *const u16) -> Hinstance;
    }

    #[link(name = "user32")]
    extern "system" {
        fn RegisterClassW(wc: *const WndClassW) -> u16;
        fn FindWindowW(class_name: *const u16, title: *const u16) -> Hwnd;
        fn CreateWindowExW(
            ex_style: u32,
            class_name: *const u16,
            window_name: *const u16,
            style: u32,
            x: i32,
            y: i32,
            w: i32,
            h: i32,
            parent: Hwnd,
            menu: Hmenu,
            instance: Hinstance,
            param: *const u8,
        ) -> Hwnd;
        fn DefWindowProcW(hwnd: Hwnd, msg: u32, wp: Wparam, lp: Lparam) -> Lresult;
        fn GetMessageW(msg: *mut Msg, hwnd: Hwnd, min: u32, max: u32) -> i32;
        fn TranslateMessage(msg: *const Msg) -> i32;
        fn DispatchMessageW(msg: *const Msg) -> Lresult;
        fn PostQuitMessage(exit_code: i32);
        fn DestroyWindow(hwnd: Hwnd) -> i32;
        fn LoadIconW(instance: Hinstance, name: *const u16) -> Hicon;
        fn LoadImageW(instance: Hinstance, name: *const u16, kind: u32, cx: i32, cy: i32, flags: u32) -> isize;
        fn GetSystemMetrics(index: i32) -> i32;
        fn CreatePopupMenu() -> Hmenu;
        fn AppendMenuW(menu: Hmenu, flags: u32, id: usize, text: *const u16) -> i32;
        fn TrackPopupMenu(
            menu: Hmenu,
            flags: u32,
            x: i32,
            y: i32,
            reserved: i32,
            hwnd: Hwnd,
            rect: *const u8,
        ) -> i32;
        fn DestroyMenu(menu: Hmenu) -> i32;
        fn GetCursorPos(pt: *mut Point) -> i32;
        fn SetForegroundWindow(hwnd: Hwnd) -> i32;
        fn PostMessageW(hwnd: Hwnd, msg: u32, wp: Wparam, lp: Lparam) -> i32;
        fn EnumWindows(look: unsafe extern "system" fn(Hwnd, Lparam) -> i32, lp: Lparam) -> i32;
        fn GetWindowTextW(hwnd: Hwnd, text: *mut u16, max: i32) -> i32;
        fn GetWindowThreadProcessId(hwnd: Hwnd, pid: *mut u32) -> u32;
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn OpenProcess(access: u32, inherit: i32, pid: u32) -> isize;
        fn QueryFullProcessImageNameW(process: isize, flags: u32, path: *mut u16, len: *mut u32) -> i32;
        fn CloseHandle(handle: isize) -> i32;
    }

    #[link(name = "shell32")]
    extern "system" {
        fn Shell_NotifyIconW(message: u32, data: *const NotifyIconDataW) -> i32;
    }

    struct TrayContext {
        ui_url: String,
        shutdown: Arc<AtomicBool>,
    }

    static TRAY_CTX: OnceLock<TrayContext> = OnceLock::new();
    static TRAY_HWND: AtomicIsize = AtomicIsize::new(0);

    /// Quit the tray loop from another thread (after a self-update started the new Companion).
    pub fn request_exit() {
        let hwnd = TRAY_HWND.load(Ordering::SeqCst);
        if hwnd != 0 {
            unsafe {
                PostMessageW(hwnd, WM_COMMAND, CMD_UPDATED, 0);
            }
        }
    }

    fn to_wide(s: &str) -> Vec<u16> {
        OsStr::new(s).encode_wide().chain(std::iter::once(0)).collect()
    }

    /// A click on the icon, or (Build 87) on the notice for a new text. Then the window shows the texts.
    fn opens_the_window(lp: Lparam) -> bool {
        if lp == NIN_BALLOONUSERCLICK { crate::notice::clicked(); }
        [WM_LBUTTONUP, WM_LBUTTONDBLCLK, NIN_BALLOONUSERCLICK].contains(&lp)
    }

    /// The icon of this window, with nothing in it yet.
    fn icon_data(hwnd: Hwnd) -> NotifyIconDataW {
        NotifyIconDataW {
            cb_size: std::mem::size_of::<NotifyIconDataW>() as u32,
            hwnd,
            u_id: 1,
            u_flags: 0,
            u_callback_message: 0,
            h_icon: 0,
            sz_tip: [0u16; 128],
            dw_state: 0,
            dw_state_mask: 0,
            sz_info: [0u16; 256],
            u_timeout_or_version: 0,
            sz_info_title: [0u16; 64],
            dw_info_flags: 0,
            guid_item: [0u8; 16],
            h_balloon_icon: 0,
        }
    }

    /// The text with its zero at the end, whatever its length.
    fn fill(into: &mut [u16], text: &str) {
        let last = into.len() - 1;
        for (dst, src) in into[..last].iter_mut().zip(OsStr::new(text).encode_wide()) { *dst = src; }
    }

    /// Build 87: a notice of Windows at the icon. Without the icon (a test, or the last moment of the engine) there is none.
    pub fn notice(title: &str, line: &str) {
        let hwnd = TRAY_HWND.load(Ordering::SeqCst);
        if hwnd == 0 { return; }
        let mut nid = icon_data(hwnd);
        nid.u_flags = NIF_INFO;
        nid.dw_info_flags = NIIF_RESPECT_QUIET_TIME;
        fill(&mut nid.sz_info_title, title);
        fill(&mut nid.sz_info, line);
        let shown = unsafe { Shell_NotifyIconW(NIM_MODIFY, &nid) } != 0;
        crate::nxlog::log(if shown { "A notice for a new text" } else { "The notice for a new text couldn't be shown" });
    }

    /// Opens the native NewExplorer Companion window that the installer puts beside this engine, or the
    /// engine's own backup window when it isn't there (the portable .exe on its own). Since Build 80 both
    /// show the same interface (`/app/`).
    /// Build 57: the log records which window opened, or why the native one didn't start.
    pub fn open_dashboard(url: &str) {
        match native_app_path() {
            Some(app) => match crate::launch::detached(std::process::Command::new(&app).arg("--ui-url").arg(url)) {
                Ok(_) => {
                    crate::nxlog::log("Window launched");
                    return;
                }
                Err(e) => crate::nxlog::log(&format!(
                    "Window failed to start: {:?}, code {}. Opening the backup window instead.",
                    e.kind(), e.raw_os_error().unwrap_or(0)
                )),
            },
            None => crate::nxlog::log(
                "Window: NewExplorerCompanion.exe isn't beside the engine. Opening the backup window.",
            ),
        }
        crate::desktop_window::show(url);
    }

    /// Build 83: Quit in the menu ends the whole Companion, so its window goes too. It's a program of its own and used
    /// to stay with "Not connected". This is the same as the window's X. An update never comes here (`CMD_UPDATED`).
    fn close_native_window() {
        if let Some(app) = native_app_path() {
            for hwnd in windows_of(&app, WINDOW_TITLE) {
                unsafe { PostMessageW(hwnd, WM_CLOSE, 0, 0); }
            }
        }
    }

    /// The windows with this title that belong to this program file, never one of another program.
    fn windows_of(app: &Path, title: &str) -> Vec<Hwnd> {
        struct Search {
            app: PathBuf,
            title: Vec<u16>,
            found: Vec<Hwnd>,
        }
        unsafe extern "system" fn look(hwnd: Hwnd, lp: Lparam) -> i32 {
            let search = &mut *(lp as *mut Search);
            let mut text = [0u16; 128];
            let n = GetWindowTextW(hwnd, text.as_mut_ptr(), text.len() as i32).max(0) as usize;
            if text[..n] == search.title[..] && program_of(hwnd).is_some_and(|app| app == search.app) {
                search.found.push(hwnd);
            }
            1
        }
        let Ok(app) = std::fs::canonicalize(app) else { return Vec::new() };
        let mut search = Search { app, title: OsStr::new(title).encode_wide().collect(), found: Vec::new() };
        unsafe { EnumWindows(look, &mut search as *mut Search as Lparam) };
        search.found
    }

    /// The program file a window belongs to.
    unsafe fn program_of(hwnd: Hwnd) -> Option<PathBuf> {
        let mut pid = 0u32;
        GetWindowThreadProcessId(hwnd, &mut pid);
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process == 0 {
            return None;
        }
        let mut path = [0u16; 1024];
        let mut len = path.len() as u32;
        let ok = QueryFullProcessImageNameW(process, 0, path.as_mut_ptr(), &mut len);
        CloseHandle(process);
        if ok == 0 {
            return None;
        }
        std::fs::canonicalize(OsString::from_wide(&path[..len as usize])).ok()
    }

    // A test puts its own program here, so it never touches a real window.
    #[cfg(test)]
    thread_local! {
        static APP_FOR_TESTS: std::cell::RefCell<Option<PathBuf>> = const { std::cell::RefCell::new(None) };
    }

    fn native_app_path() -> Option<std::path::PathBuf> {
        #[cfg(test)]
        if let Some(app) = APP_FOR_TESTS.with(|a| a.borrow().clone()) {
            return Some(app);
        }
        let exe = std::env::current_exe().ok()?;
        let app = exe.parent()?.join("NewExplorerCompanion.exe");
        app.is_file().then_some(app)
    }

    // The first process owns the native window and USB server. A second launch
    // asks its tray message loop to show the existing window.
    pub fn show_existing_dashboard() {
        let class = to_wide("NewExplorerCompanionTrayClass");
        for _ in 0..20 {
            let hwnd = unsafe { FindWindowW(class.as_ptr(), ptr::null()) };
            if hwnd != 0 {
                unsafe { PostMessageW(hwnd, WM_COMMAND, CMD_OPEN, 0); }
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(100));
        }
    }

    unsafe extern "system" fn wnd_proc(
        hwnd: Hwnd,
        msg: u32,
        wp: Wparam,
        lp: Lparam,
    ) -> Lresult {
        match msg {
            WM_TRAYICON => {
                if opens_the_window(lp) {
                    if let Some(ctx) = TRAY_CTX.get() {
                        open_dashboard(&ctx.ui_url);
                    }
                } else if lp == WM_RBUTTONUP {
                    let menu = CreatePopupMenu();
                    if menu != 0 {
                        let open_txt = to_wide("Open NewExplorer");
                        let auto_txt = to_wide("Start automatically with Windows");
                        let quit_txt = to_wide("Quit NewExplorer Companion");
                        AppendMenuW(menu, MF_STRING, CMD_OPEN, open_txt.as_ptr());
                        let auto_flags = if is_autostart_enabled() {
                            MF_STRING | MF_CHECKED
                        } else {
                            MF_STRING
                        };
                        AppendMenuW(menu, auto_flags, CMD_AUTOSTART, auto_txt.as_ptr());
                        AppendMenuW(menu, MF_SEPARATOR, 0, ptr::null());
                        AppendMenuW(menu, MF_STRING, CMD_QUIT, quit_txt.as_ptr());

                        let mut pt = Point { x: 0, y: 0 };
                        GetCursorPos(&mut pt);
                        SetForegroundWindow(hwnd);
                        TrackPopupMenu(
                            menu,
                            TPM_LEFTALIGN | TPM_BOTTOMALIGN,
                            pt.x,
                            pt.y,
                            0,
                            hwnd,
                            ptr::null(),
                        );
                        DestroyMenu(menu);
                    }
                }
                0
            }
            WM_COMMAND => {
                let cmd = wp & 0xFFFF;
                if let Some(ctx) = TRAY_CTX.get() {
                    match cmd {
                        CMD_OPEN => open_dashboard(&ctx.ui_url),
                        CMD_AUTOSTART => {
                            let next = !is_autostart_enabled();
                            let _ = set_autostart_enabled(next);
                        }
                        CMD_QUIT | CMD_UPDATED => {
                            says(if cmd == CMD_QUIT { Why::Quit } else { Why::Update });
                            if cmd == CMD_QUIT {
                                close_native_window();
                            }
                            ctx.shutdown.store(true, Ordering::SeqCst);
                            DestroyWindow(hwnd);
                        }
                        _ => {}
                    }
                }
                0
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                0
            }
            // Windows ends this process right after the answer.
            WM_ENDSESSION => {
                if wp != 0 { says(if lp & ENDSESSION_CLOSEAPP != 0 { Why::ForSetup } else { Why::SignOut }); }
                0
            }
            WM_CLOSE => {
                says(Why::Closed);
                DefWindowProcW(hwnd, msg, wp, lp)
            }
            _ => DefWindowProcW(hwnd, msg, wp, lp),
        }
    }

    pub fn run_tray_loop(ui_url: String, shutdown: Arc<AtomicBool>) {
        let _ = TRAY_CTX.set(TrayContext {
            ui_url,
            shutdown: shutdown.clone(),
        });
        unsafe {
            let hinst = GetModuleHandleW(ptr::null());
            let class_name = to_wide("NewExplorerCompanionTrayClass");
            let wc = WndClassW {
                style: 0,
                lpfn_wnd_proc: wnd_proc,
                cb_cls_extra: 0,
                cb_wnd_extra: 0,
                h_instance: hinst,
                h_icon: app_icon(hinst, false),
                h_cursor: 0,
                hbr_background: 0,
                lpsz_menu_name: ptr::null(),
                lpsz_class_name: class_name.as_ptr(),
            };
            RegisterClassW(&wc);
            let title = to_wide("NewExplorer Companion");
            let hwnd = CreateWindowExW(
                0,
                class_name.as_ptr(),
                title.as_ptr(),
                0,
                0,
                0,
                0,
                0,
                0,
                0,
                hinst,
                ptr::null(),
            );
            if hwnd == 0 {
                return;
            }
            TRAY_HWND.store(hwnd, Ordering::SeqCst);

            let mut nid = icon_data(hwnd);
            nid.u_flags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
            nid.u_callback_message = WM_TRAYICON;
            nid.h_icon = app_icon(GetModuleHandleW(ptr::null()), true);
            fill(&mut nid.sz_tip, "NewExplorer Companion — USB & LAN Ready (click to open)");
            Shell_NotifyIconW(NIM_ADD, &nid);

            let mut msg = Msg {
                hwnd: 0,
                message: 0,
                wparam: 0,
                lparam: 0,
                time: 0,
                pt: Point { x: 0, y: 0 },
                lprivate: 0,
            };
            while GetMessageW(&mut msg, 0, 0, 0) > 0 {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
                if shutdown.load(Ordering::Relaxed) {
                    break;
                }
            }
            Shell_NotifyIconW(NIM_DELETE, &nid);
            TRAY_HWND.store(0, Ordering::SeqCst);
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[link(name = "user32")]
        extern "system" {
            fn PeekMessageW(msg: *mut Msg, hwnd: Hwnd, min: u32, max: u32, remove: u32) -> i32;
            fn IsWindow(hwnd: Hwnd) -> i32;
        }

        /// A window of this test that is never shown.
        fn hidden(title: &str) -> Hwnd {
            let (class, title) = (to_wide("STATIC"), to_wide(title));
            let hwnd = unsafe {
                CreateWindowExW(0, class.as_ptr(), title.as_ptr(), 0, 0, 0, 0, 0, 0, 0, GetModuleHandleW(ptr::null()), ptr::null())
            };
            assert_ne!(hwnd, 0);
            hwnd
        }

        /// The next message for a window of this thread.
        fn next(hwnd: Hwnd, min: u32, max: u32) -> Option<Msg> {
            let mut msg = Msg { hwnd: 0, message: 0, wparam: 0, lparam: 0, time: 0, pt: Point { x: 0, y: 0 }, lprivate: 0 };
            (unsafe { PeekMessageW(&mut msg, hwnd, min, max, 1) } != 0).then_some(msg)
        }

        fn still_open(hwnd: Hwnd) -> bool {
            while let Some(msg) = next(hwnd, 0, 0) {
                unsafe { DispatchMessageW(&msg) };
            }
            unsafe { IsWindow(hwnd) != 0 }
        }

        /// Build 87: a click on the notice opens the window, and the window shows the texts, once. A click on the icon only opens it.
        #[test]
        fn b87_a_click_on_the_notice_shows_the_texts_once() {
            assert!(opens_the_window(WM_LBUTTONUP) && !crate::notice::take_asked());
            assert!(!opens_the_window(WM_RBUTTONUP) && !crate::notice::take_asked());
            assert!(opens_the_window(NIN_BALLOONUSERCLICK));
            assert!(crate::notice::take_asked() && !crate::notice::take_asked());
            let mut title = [7u16; 64];
            fill(&mut title, &"😀".repeat(40));
            assert_eq!(title[63], 7, "the last place isn't touched, so a fresh one ends with its zero");
            notice("New text", "without an icon nothing happens");
        }

        /// Build 83 (Amine, 29 December): after Quit in the tray the window stayed open with "Not connected".
        #[test]
        fn b83_quit_closes_the_window_and_an_update_leaves_it_open() {
            let me = std::env::current_exe().unwrap();
            APP_FOR_TESTS.with(|a| *a.borrow_mut() = Some(me.clone()));
            let _ = TRAY_CTX.set(TrayContext { ui_url: String::new(), shutdown: Arc::new(AtomicBool::new(false)) });
            let (window, other) = (hidden(WINDOW_TITLE), hidden("Another window"));

            let found = windows_of(&me, WINDOW_TITLE);
            assert!(found.contains(&window) && !found.contains(&other), "{found:?}");
            let explorer = PathBuf::from(std::env::var_os("SystemRoot").unwrap()).join("explorer.exe");
            assert!(!windows_of(&explorer, WINDOW_TITLE).contains(&window), "the same title in another program doesn't count");

            // A self-update leaves with its own command, and the window waits for the new Companion.
            let tray = hidden("tray");
            TRAY_HWND.store(tray, Ordering::SeqCst);
            request_exit();
            TRAY_HWND.store(0, Ordering::SeqCst);
            let msg = next(tray, WM_COMMAND, WM_COMMAND).expect("a command for the tray");
            unsafe { wnd_proc(tray, WM_COMMAND, msg.wparam, msg.lparam) };
            assert!(!still_open(tray));
            assert!(still_open(window), "the window must stay open during an update");

            // Quit in the menu closes it, and only it.
            let tray = hidden("tray");
            unsafe { wnd_proc(tray, WM_COMMAND, CMD_QUIT, 0) };
            assert!(!still_open(tray));
            assert!(!still_open(window), "Quit must close the window");
            assert!(still_open(other));
            unsafe { DestroyWindow(other) };
            APP_FOR_TESTS.with(|a| *a.borrow_mut() = None);
        }

        /// Build 86: nothing said why the engine was gone. Each way to its end says it once, and a sign-out that somebody stopped says nothing.
        #[test]
        fn b86_each_end_of_the_engine_says_why() {
            let _ = TRAY_CTX.set(TrayContext { ui_url: String::new(), shutdown: Arc::new(AtomicBool::new(false)) });
            APP_FOR_TESTS.with(|a| *a.borrow_mut() = Some(PathBuf::from("C:\\nobody\\has\\this.exe")));
            let said = |msg: u32, wp: Wparam, lp: Lparam| {
                crate::ending::tests::SAID.with(|s| s.borrow_mut().clear());
                let tray = hidden("tray");
                unsafe { wnd_proc(tray, msg, wp, lp) };
                if unsafe { IsWindow(tray) } != 0 { unsafe { DestroyWindow(tray) }; }
                while next(0, 0, 0).is_some() {}
                crate::ending::tests::SAID.with(|s| s.borrow().clone())
            };
            assert_eq!(said(WM_COMMAND, CMD_QUIT, 0), [Why::Quit]);
            assert_eq!(said(WM_COMMAND, CMD_UPDATED, 0), [Why::Update]);
            assert_eq!(said(WM_ENDSESSION, 1, 0), [Why::SignOut]);
            assert_eq!(said(WM_ENDSESSION, 1, 0x8000_0000), [Why::SignOut], "signs out");
            assert_eq!(said(WM_ENDSESSION, 1, ENDSESSION_CLOSEAPP), [Why::ForSetup]);
            assert_eq!(said(WM_ENDSESSION, 0, 0), [], "another program has stopped the sign-out");
            assert_eq!(said(WM_CLOSE, 0, 0), [Why::Closed]);
            assert_eq!(said(WM_TRAYICON, 0, 0), []);
            APP_FOR_TESTS.with(|a| *a.borrow_mut() = None);
        }
    }
}

#[cfg(windows)]
pub use win::{notice, open_dashboard, request_exit, run_tray_loop, show_existing_dashboard};

#[cfg(not(windows))]
pub fn request_exit() {}

#[cfg(not(windows))]
pub fn notice(_title: &str, _line: &str) {}

#[cfg(not(windows))]
pub fn open_dashboard(_url: &str) {}

#[cfg(not(windows))]
pub fn show_existing_dashboard() {}

#[cfg(not(windows))]
pub fn run_tray_loop(_ui_url: String, shutdown: Arc<AtomicBool>) {
    use std::sync::atomic::Ordering;
    use std::thread;
    use std::time::Duration;
    while !shutdown.load(Ordering::Relaxed) {
        thread::sleep(Duration::from_millis(250));
    }
}
