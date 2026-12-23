//! Build 80 (NX080-01): starting other programs, and letting go of the console.
//!
//! The engine is a console program. Started by Windows at sign-in or by a double-click it gets a console of
//! its own and lets it go, so no black box stays on screen. Until Build 79 the numbers of the three standard
//! handles stayed behind. Windows gives such numbers to the next files and sockets that are opened, so later:
//! - a program started by the engine inherited handles that weren't its own, and Windows could refuse the
//!   start (os error 50 or 6): the tray opened the old window, and "Show in File Explorer" failed;
//! - a line printed at start could end the engine ("failed printing to stdout").
//! Both now go through this file.

use std::io;
use std::process::{Child, Command, Stdio};

/// Starts a program that lives on by itself and gets none of the engine's handles.
#[cfg_attr(not(windows), allow(dead_code))]
pub fn detached(command: &mut Command) -> io::Result<Child> {
    command.stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).spawn()
}

/// Lets go of the console when this process is the only one in it (sign-in, a double-click). In a terminal
/// the console belongs to the shell, so it stays.
#[cfg(windows)]
pub fn let_go_of_own_console() {
    let mut pids = [0u32; 4];
    if unsafe { win::GetConsoleProcessList(pids.as_mut_ptr(), pids.len() as u32) } > 1 {
        return;
    }
    unsafe {
        // Only a handle redirected to a file or a pipe is still good afterwards. The console's own are forgotten.
        let redirected = win::STANDARD
            .map(|id| matches!(win::GetFileType(win::GetStdHandle(id)), win::FILE_TYPE_DISK | win::FILE_TYPE_PIPE));
        win::FreeConsole();
        for (id, keep) in win::STANDARD.into_iter().zip(redirected) {
            if !keep {
                win::SetStdHandle(id, 0);
            }
        }
    }
}

#[cfg(windows)]
mod win {
    /// STD_INPUT_HANDLE, STD_OUTPUT_HANDLE and STD_ERROR_HANDLE.
    pub const STANDARD: [u32; 3] = [-10i32 as u32, -11i32 as u32, -12i32 as u32];
    pub const FILE_TYPE_DISK: u32 = 1;
    pub const FILE_TYPE_PIPE: u32 = 3;

    #[link(name = "kernel32")]
    extern "system" {
        pub fn GetConsoleProcessList(list: *mut u32, count: u32) -> u32;
        pub fn GetFileType(handle: isize) -> u32;
        pub fn GetStdHandle(id: u32) -> isize;
        pub fn SetStdHandle(id: u32, handle: isize) -> i32;
        pub fn FreeConsole() -> i32;
        #[cfg(test)]
        pub fn AllocConsole() -> i32;
    }
}

#[cfg(all(test, windows))]
mod tests {
    use super::*;

    const CHILD: &str = "NX_LAUNCH_TEST_ANSWER";

    /// The engine's own order of steps, in a process of its own: a console, letting go of it, files and
    /// sockets that take over its numbers, a printed line, then another program.
    #[test]
    fn programs_start_and_lines_print_after_the_console_is_gone() {
        if let Some(answer) = std::env::var_os(CHILD) {
            std::fs::write(answer, child()).unwrap();
            return;
        }
        let answer = std::env::temp_dir().join(format!("nx-launch-{}.txt", std::process::id()));
        let _ = std::fs::remove_file(&answer);
        let status = detached(
            Command::new(std::env::current_exe().unwrap())
                .args(["--exact", "launch::tests::programs_start_and_lines_print_after_the_console_is_gone", "--nocapture"])
                .env(CHILD, &answer),
        )
        .and_then(|mut c| c.wait())
        .unwrap();
        let said = std::fs::read_to_string(&answer).unwrap_or_default();
        let _ = std::fs::remove_file(&answer);
        assert_eq!(said, "handles forgotten; printed; started", "{status}");
    }

    fn child() -> String {
        use std::os::windows::io::IntoRawHandle;
        unsafe {
            win::FreeConsole();
            // Empty first, so the new console puts its own handles there, as it does for a console program.
            for id in win::STANDARD {
                win::SetStdHandle(id, 0);
            }
            win::AllocConsole();
        }
        for (id, name) in win::STANDARD.into_iter().zip(["CONIN$", "CONOUT$", "CONOUT$"]) {
            if unsafe { win::GetStdHandle(id) } == 0 {
                let console = std::fs::OpenOptions::new().read(true).write(true).open(name).unwrap();
                unsafe { win::SetStdHandle(id, console.into_raw_handle() as isize) };
            }
        }
        let_go_of_own_console();
        let left: Vec<isize> = win::STANDARD.iter().map(|id| unsafe { win::GetStdHandle(*id) }).collect();
        if left.iter().any(|h| *h != 0) {
            return format!("handles left behind: {left:?}");
        }
        let _taken: Vec<_> = (0..16).filter_map(|_| std::net::UdpSocket::bind("127.0.0.1:0").ok()).collect();
        if std::panic::catch_unwind(|| println!("a line at start")).is_err() {
            return "printing ended the engine".into();
        }
        // Not through `detached`, so this shows that the handles are clean and not only covered up.
        match Command::new("cmd.exe").args(["/C", "exit", "0"]).spawn().and_then(|mut c| c.wait()) {
            Ok(_) => "handles forgotten; printed; started".into(),
            Err(e) => format!("not started: {e}"),
        }
    }
}
