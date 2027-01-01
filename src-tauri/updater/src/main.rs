//! Installs a new version of OSNotepad that the app has downloaded.
//!
//! It runs twice for one update:
//!
//! - `run`, as the person at the window (run.rs). The window starts it. It asks the
//!   system for administrator rights, tells the window when to close, and opens
//!   OSNotepad again at the end;
//! - `install`, as the administrator (install.rs). The only part with more rights than
//!   the person has. It trusts nothing that it is given: it takes the download into a
//!   folder that only administrators can change, and checks the signature, the checksum
//!   and the version there (release.rs). Then it waits until OSNotepad is closed.
//!
//! The two talk over a connection on 127.0.0.1, because a program that gets its rights
//! from the system does not always get our pipes too. `install` gives up when the
//! connection ends before OSNotepad is closed.
//!
//! On Linux and macOS, `sudo osnotepad update` runs `install --find` for a computer
//! without a window that asks for the password.
//!
//! The window's side is src-tauri/src/update.rs; the download is lib/notepad/updates.ex.

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod install;
mod release;
mod run;

#[cfg_attr(target_os = "linux", path = "linux.rs")]
#[cfg_attr(target_os = "macos", path = "macos.rs")]
#[cfg_attr(windows, path = "windows.rs")]
mod system;
#[cfg(unix)]
mod unix;

use std::ffi::OsString;
use std::io::Write;
use std::process::ExitCode;

/// What is open of OSNotepad on this computer, for all of its users.
#[derive(Debug, Default, PartialEq)]
pub struct Open {
    /// Its windows.
    pub windows: usize,
    /// Everything else of it that runs, such as a backend. Not this program.
    pub others: usize,
}

/// Why the system did not give us administrator rights.
#[derive(Debug, PartialEq)]
pub enum No {
    /// The person closed the window with the question, or has no right to it.
    Refused,
    /// This computer has no window that asks.
    NoAgent,
}

/// The value after each `--name`.
pub struct Options(Vec<OsString>);

impl Options {
    pub fn get(&self, name: &str) -> Option<&OsString> {
        let at = self.0.iter().position(|arg| arg == name)?;
        self.0.get(at + 1)
    }

    pub fn text(&self, name: &str) -> Option<&str> {
        self.get(name)?.to_str()
    }
}

fn main() -> ExitCode {
    let mut args = std::env::args_os().skip(1);
    let task = args.next().unwrap_or_default();
    let options = Options(args.collect());
    match task.to_str() {
        Some("run") => run::main(&options),
        Some("install") => install::main(&options),
        _ => {
            log("OSNotepad starts this program itself");
            ExitCode::from(2)
        }
    }
}

/// A line for the log of whoever started us. Unlike `eprintln!`, it goes on when that is
/// gone: a terminal that was closed must not stop an update.
pub fn log(line: impl std::fmt::Display) {
    let _ = writeln!(std::io::stderr(), "osnotepad-updater: {line}");
}

/// `bytes` random bytes in hex.
pub fn random_hex(bytes: usize) -> String {
    let mut random = vec![0u8; bytes];
    getrandom::fill(&mut random).expect("the OS random number generator failed");
    random.iter().map(|b| format!("{b:02x}")).collect()
}
