//! `run`: as the person at the window. The window reads our words on stdout (see
//! src-tauri/src/update.rs) and holds our stdin open, so its end is the window's end.
//!
//!     osnotepad-updater run --dir <folder with the download>
//!
//! On Windows also `--app <the window's program>` and `--window <its number>`.

use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{TcpListener, TcpStream};
use std::path::Path;
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use crate::{log, random_hex, system, No, Options};

/// The administrator's part must connect in this time after the question ended. On Linux
/// and macOS the program that asks ends only after our part, so it will not come any more.
/// On Windows it is starting, and a virus scanner may look at it first.
const CONNECT: Duration = Duration::from_secs(if cfg!(windows) { 60 } else { 1 });
/// The window ends in this time once its page is saved.
const WINDOW_ENDS: Duration = Duration::from_secs(20);

/// How the administrator's part ended.
#[derive(Debug, PartialEq)]
enum End {
    Installed,
    /// Nothing was changed: a word for the window.
    Nothing(String),
    /// It did not work after the window was told to close.
    Failed(String),
}

pub fn main(options: &Options) -> ExitCode {
    let Some(dir) = options.get("--dir") else {
        return ExitCode::from(2);
    };
    system::leave_terminal();
    let window = window_end();

    let end = match update(Path::new(dir), options) {
        Ok(end) => end,
        Err(error) => {
            log(error);
            End::Nothing("failed start".into())
        }
    };
    let argument = match end {
        End::Installed => None,
        End::Nothing(word) => {
            say(&word);
            return ExitCode::FAILURE;
        }
        End::Failed(code) => {
            if !wait_for(&window, WINDOW_ENDS) {
                say(&format!("failed {code}"));
                return ExitCode::FAILURE;
            }
            Some(format!("--update-failed={code}"))
        }
    };
    if let Err(error) = system::open(options, argument.as_deref()) {
        log(format!("could not open OSNotepad: {error}"));
        system::show(match argument {
            None => "OSNotepad was updated. Please open it.",
            Some(_) => {
                "The update of OSNotepad did not work, and it could not be opened again. \
                 Your notes are safe. Download OSNotepad and install it again."
            }
        });
    }
    ExitCode::SUCCESS
}

/// A word for the window. It may be gone.
fn say(word: &str) {
    let mut out = io::stdout().lock();
    let _ = writeln!(out, "{word}").and_then(|()| out.flush());
}

/// Becomes true when the window ends.
fn window_end() -> Arc<AtomicBool> {
    let gone = Arc::new(AtomicBool::new(false));
    let tell = gone.clone();
    thread::spawn(move || {
        let _ = io::copy(&mut io::stdin().lock(), &mut io::sink());
        tell.store(true, Ordering::SeqCst);
    });
    gone
}

fn wait_for(gone: &AtomicBool, most: Duration) -> bool {
    let start = Instant::now();
    while !gone.load(Ordering::SeqCst) {
        if start.elapsed() > most {
            return false;
        }
        thread::sleep(Duration::from_millis(100));
    }
    true
}

fn update(dir: &Path, options: &Options) -> io::Result<End> {
    let listener = TcpListener::bind(("127.0.0.1", 0))?;
    let port = listener.local_addr()?.port().to_string();
    let token = random_hex(32);
    let args = [
        "install".as_ref(),
        "--dir".as_ref(),
        dir.as_os_str(),
        "--port".as_ref(),
        port.as_ref(),
        "--token".as_ref(),
        token.as_ref(),
    ];
    let mut asked = match system::ask(options, &args)? {
        Ok(asked) => asked,
        Err(no) => return Ok(End::Nothing(word(no).into())),
    };

    listener.set_nonblocking(true)?;
    let mut started = None;
    let link = loop {
        if let Ok((link, _)) = listener.accept() {
            if let Some(link) = proved(link, &token) {
                break link;
            }
        }
        if started.is_none() {
            match asked.answer()? {
                Some(Ok(())) => started = Some(Instant::now()),
                Some(Err(no)) => return Ok(End::Nothing(word(no).into())),
                None => {}
            }
        }
        if started.is_some_and(|at: Instant| at.elapsed() > CONNECT) {
            return Ok(End::Nothing("failed connect".into()));
        }
        thread::sleep(Duration::from_millis(50));
    };
    Ok(follow(link, || say("close")))
}

fn word(no: No) -> &'static str {
    match no {
        No::Refused => "refused",
        No::NoAgent => "no-agent",
    }
}

/// The connection, if it starts with our token: any program of this computer can connect.
fn proved(link: TcpStream, token: &str) -> Option<BufReader<TcpStream>> {
    link.set_nonblocking(false).ok()?;
    link.set_read_timeout(Some(Duration::from_secs(2))).ok()?;
    let mut link = BufReader::new(link);
    let mut line = Vec::new();
    (&mut link).take(100).read_until(b'\n', &mut line).ok()?;
    if line != format!("{token}\n").as_bytes() {
        return None;
    }
    link.get_ref().set_read_timeout(None).ok()?;
    Some(link)
}

/// Follows the administrator's part to its end. `close` tells the window to close.
fn follow(link: impl BufRead, close: impl Fn()) -> End {
    let mut closing = false;
    for line in link.lines() {
        let Ok(line) = line else { break };
        match line.split_once(' ').unwrap_or((&line, "")) {
            ("verified", _) => {
                closing = true;
                close();
            }
            ("installed", _) => return End::Installed,
            ("failed", code) if closing => return End::Failed(code.into()),
            _ => return End::Nothing(line),
        }
    }
    if closing {
        End::Failed("lost".into())
    } else {
        End::Nothing("failed lost".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    fn end(text: &str) -> (End, bool) {
        let closed = Cell::new(false);
        let end = follow(text.as_bytes(), || closed.set(true));
        (end, closed.get())
    }

    #[test]
    fn the_window_closes_only_after_the_check() {
        assert_eq!(end("verified\ninstalled\n"), (End::Installed, true));
        for word in ["invalid", "open-elsewhere", "failed copy"] {
            assert_eq!(
                end(&format!("{word}\n")),
                (End::Nothing(word.into()), false)
            );
        }
        assert_eq!(end(""), (End::Nothing("failed lost".into()), false));
    }

    #[test]
    fn knows_when_it_did_not_work_after_closing() {
        let failed = |code: &str| (End::Failed(code.into()), true);
        assert_eq!(end("verified\nfailed install-100\n"), failed("install-100"));
        assert_eq!(end("verified\n"), failed("lost"));
    }

    #[test]
    fn only_a_connection_with_the_token_counts() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).unwrap();
        for (first, good) in [
            ("secret\nverified\n", true),
            ("other\n", false),
            ("", false),
        ] {
            let mut other = TcpStream::connect(listener.local_addr().unwrap()).unwrap();
            other.write_all(first.as_bytes()).unwrap();
            drop(other);
            let link = proved(listener.accept().unwrap().0, "secret");
            assert_eq!(link.is_some(), good);
            if let Some(link) = link {
                assert_eq!(link.lines().next().unwrap().unwrap(), "verified");
            }
        }
    }
}
