//! Opening OSNotepad again after the whole window program crashed.
//!
//! The window starts a second copy of this program with `--watch`. That copy opens no
//! window and reads one pipe. Only the window holds the other end, so the pipe closes
//! when the window ends, however it ends. A window that ends on purpose first writes
//! `BYE`: it was closed, or it showed an error, or the system asked it to end (a
//! sign-out, a shutdown, an uninstall). If there is no `BYE`, the copy waits a moment,
//! opens OSNotepad again and ends. The new window starts a copy of its own.
//!
//! The times of earlier crashes go along on the command line, so that OSNotepad stays
//! closed when it keeps crashing (restart.rs).

use std::ffi::{OsStr, OsString};
use std::io::{self, Read, Write};
use std::path::Path;
use std::process::{ChildStdin, Command, Stdio};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, SystemTime};

use crate::restart::Limit;

/// The watcher, with the times of earlier crashes: `--watch=1800000000,…`.
const WATCH: &str = "--watch=";
/// A window that was opened again, with the same times.
const REOPENED: &str = "--reopened=";
/// A window that the updater opened again after an update that did not work, with a short
/// word for the log (updater/src/run.rs).
const UPDATE_FAILED: &str = "--update-failed=";

const BYE: &[u8] = b"bye";

/// The backend of the window that crashed stops in this time.
const PAUSE: Duration = Duration::from_secs(2);

/// Our end of the pipe to the watcher.
static PIPE: Mutex<Option<ChildStdin>> = Mutex::new(None);

/// What this process is.
pub enum Role {
    Watcher(Limit),
    Window(Opened),
}

/// Who opened this window.
#[derive(Default)]
pub enum Opened {
    #[default]
    ByPerson,
    /// The watcher, with the times of earlier crashes.
    AfterCrash(Limit),
    AfterFailedUpdate(String),
}

pub fn role(mut args: impl Iterator<Item = OsString>) -> Role {
    let first = args.next().unwrap_or_default();
    let first = first.to_str().unwrap_or_default();
    if let Some(times) = first.strip_prefix(WATCH) {
        Role::Watcher(Limit::from_text(times))
    } else if let Some(times) = first.strip_prefix(REOPENED) {
        Role::Window(Opened::AfterCrash(Limit::from_text(times)))
    } else if let Some(word) = first.strip_prefix(UPDATE_FAILED) {
        Role::Window(Opened::AfterFailedUpdate(word.into()))
    } else {
        Role::Window(Opened::ByPerson)
    }
}

/// Starts the watcher for this window. Without one, OSNotepad works as usual, but does
/// not open again after a crash.
pub fn start(opened: &Opened) {
    let times = match opened {
        Opened::AfterCrash(limit) => limit.to_text(),
        _ => String::new(),
    };
    let started = std::env::current_exe().and_then(|program| {
        command(&program, format!("{WATCH}{times}"))
            .stdin(Stdio::piped())
            .spawn()
    });
    match started {
        Ok(mut child) => {
            let pipe = child.stdin.take();
            #[cfg(unix)]
            if let Some(pipe) = &pipe {
                signals::say_bye_on(pipe);
            }
            *PIPE.lock().unwrap() = pipe;
        }
        Err(error) => eprintln!("osnotepad: no restart after a crash: {error}"),
    }
}

/// This window ends on purpose.
pub fn bye() {
    if let Some(mut pipe) = PIPE.lock().unwrap().take() {
        let _ = pipe.write_all(BYE);
        // Not closed: the handler for the system's signals may still write to it, and
        // the number of a closed pipe can go to another file.
        std::mem::forget(pipe);
    }
}

/// The watcher: waits for the end of the window, and opens OSNotepad again if it crashed.
pub fn run(mut limit: Limit) {
    // Looked up now: an update may replace the file while OSNotepad is open.
    let Ok(program) = std::env::current_exe() else {
        return;
    };
    if !crashed(io::stdin().lock()) || !limit.allow(SystemTime::now()) {
        return;
    }
    thread::sleep(PAUSE);
    if let Err(error) = open(&program, format!("{REOPENED}{}", limit.to_text())) {
        eprintln!("osnotepad: could not open OSNotepad again: {error}");
    }
}

/// Reads until the window ends. True if it said no goodbye.
fn crashed(mut pipe: impl Read) -> bool {
    let mut said = Vec::new();
    // What was read before an error is in `said`.
    let _ = pipe.read_to_end(&mut said);
    !said.starts_with(BYE)
}

fn open(program: &Path, argument: String) -> io::Result<()> {
    let mut command = match mac_bundle(program) {
        // As from the Finder, so that the window comes to the front.
        Some(bundle) if cfg!(target_os = "macos") => {
            let mut open = Command::new("/usr/bin/open");
            open.arg("-n").arg(bundle).arg("--args").arg(argument);
            open
        }
        _ => command(program, argument),
    };
    command.stdin(Stdio::null()).spawn().map(drop)
}

fn command(program: &Path, argument: String) -> Command {
    let mut command = Command::new(program);
    command.arg(argument);
    command
}

/// The app that a program at `…/OSNotepad.app/Contents/MacOS/…` belongs to.
fn mac_bundle(program: &Path) -> Option<&Path> {
    let bundle = program.ancestors().nth(3)?;
    (bundle.extension() == Some(OsStr::new("app"))).then_some(bundle)
}

/// A sign-out, a shutdown, an uninstall or Ctrl+C in a terminal ends the window with a
/// signal. That is no crash either.
#[cfg(unix)]
mod signals {
    use std::os::fd::{AsRawFd, RawFd};
    use std::process::ChildStdin;
    use std::sync::atomic::{AtomicI32, Ordering};

    static PIPE: AtomicI32 = AtomicI32::new(-1);

    pub fn say_bye_on(pipe: &ChildStdin) {
        PIPE.store(pipe.as_raw_fd(), Ordering::SeqCst);
        let handler: extern "C" fn(libc::c_int) = handle;
        for signal in [libc::SIGTERM, libc::SIGINT, libc::SIGHUP] {
            // SAFETY: `handle` only calls functions that POSIX allows in a handler.
            unsafe { libc::signal(signal, handler as libc::sighandler_t) };
        }
    }

    extern "C" fn handle(signal: libc::c_int) {
        let pipe: RawFd = PIPE.load(Ordering::SeqCst);
        // SAFETY: write, signal and raise may be called in a handler (POSIX), and `BYE`
        // is static. The signal is delivered again when this returns, and ends us.
        unsafe {
            libc::write(pipe, super::BYE.as_ptr().cast(), super::BYE.len());
            libc::signal(signal, libc::SIG_DFL);
            libc::raise(signal);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn role_of(args: &[&str]) -> Role {
        role(args.iter().map(OsString::from))
    }

    #[test]
    fn the_first_argument_says_what_this_process_is() {
        for args in [&[][..], &["note.npbak"]] {
            assert!(matches!(role_of(args), Role::Window(Opened::ByPerson)));
        }
        assert!(matches!(role_of(&["--watch="]), Role::Watcher(t) if t.to_text().is_empty()));
        assert!(matches!(role_of(&["--watch=5,6"]), Role::Watcher(t) if t.to_text() == "5,6"));
        assert!(
            matches!(role_of(&["--reopened=5"]), Role::Window(Opened::AfterCrash(t)) if t.to_text() == "5")
        );
        assert!(
            matches!(role_of(&["--update-failed=copy"]), Role::Window(Opened::AfterFailedUpdate(w)) if w == "copy")
        );
    }

    #[test]
    fn a_window_that_says_bye_did_not_crash() {
        assert!(!crashed(&b"bye"[..]));
        // Closed, and then ended by a signal too.
        assert!(!crashed(&b"byebye"[..]));
        assert!(crashed(&b""[..]));
        assert!(crashed(&b"by"[..]));
    }

    #[test]
    fn finds_the_mac_app_of_a_program() {
        let bundle = |path| mac_bundle(Path::new(path)).and_then(Path::to_str);
        assert_eq!(
            bundle("/Applications/OSNotepad.app/Contents/MacOS/osnotepad-app"),
            Some("/Applications/OSNotepad.app")
        );
        assert_eq!(bundle("/usr/bin/osnotepad-app"), None);
    }
}
