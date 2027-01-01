//! `install`: as the administrator.
//!
//!     osnotepad-updater install --dir <folder> --port <port> --token <token>
//!     osnotepad-updater install --find <folder with such folders>
//!
//! The first is started by `run`. The second is `sudo osnotepad update`: it takes the
//! newest download and talks to a person in a terminal.

use std::io::{self, Read, Write};
use std::net::TcpStream;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::time::{Duration, Instant};

use ed25519_compact::PublicKey;

use crate::release::{self, Problem, Release};
use crate::{log, system, Open, Options};

/// The person may first have to answer what to do with a note that cannot be saved.
const CLOSES: Duration = Duration::from_secs(10 * 60);

/// Why nothing was installed, in the words of run.rs.
#[derive(Debug, PartialEq)]
enum Stop {
    Invalid,
    OpenElsewhere,
    Failed(String),
}

impl Stop {
    fn word(&self) -> String {
        match self {
            Self::Invalid => "invalid".into(),
            Self::OpenElsewhere => "open-elsewhere".into(),
            Self::Failed(code) => format!("failed {code}"),
        }
    }
}

pub fn main(options: &Options) -> ExitCode {
    if !system::is_administrator() {
        eprintln!("Run it with administrator rights.");
        return ExitCode::FAILURE;
    }
    if let Some(folder) = options.get("--find") {
        return from_terminal(Path::new(folder));
    }
    let (Some(dir), Some(port), Some(token)) = (
        options.get("--dir"),
        options.text("--port").and_then(|port| port.parse().ok()),
        options.text("--token"),
    ) else {
        return ExitCode::from(2);
    };
    // On Windows, the installer cannot replace a program that runs.
    match system::move_out_of_the_way() {
        Ok(false) => {}
        Ok(true) => return ExitCode::SUCCESS,
        Err(error) => {
            log(error);
            return ExitCode::FAILURE;
        }
    }
    let Ok(mut link) = connect(port, token) else {
        return ExitCode::FAILURE;
    };
    let result = with_window(Path::new(dir), &mut link);
    let word = match &result {
        Ok(()) => "installed".into(),
        Err(stop) => stop.word(),
    };
    let _ = writeln!(link, "{word}");
    if result.is_ok() {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}

fn connect(port: u16, token: &str) -> io::Result<TcpStream> {
    let address = ([127, 0, 0, 1], port).into();
    let mut link = TcpStream::connect_timeout(&address, Duration::from_secs(5))?;
    writeln!(link, "{token}")?;
    Ok(link)
}

fn with_window(dir: &Path, link: &mut TcpStream) -> Result<(), Stop> {
    let key = release::key().ok_or(Stop::Invalid)?;
    let taken = take(dir, &key)?;
    if look()?.windows > 1 {
        return Err(Stop::OpenElsewhere);
    }
    let lost = |_| Stop::Failed("lost".into());
    writeln!(link, "verified").map_err(lost)?;
    link.set_read_timeout(Some(Duration::from_millis(300)))
        .map_err(lost)?;
    wait_until_closed(CLOSES, look, || still_there(link))?;
    system::install(&taken.installer).map_err(Stop::Failed)
}

fn look() -> Result<Open, Stop> {
    system::open_now().map_err(|error| {
        log(error);
        Stop::Failed("look".into())
    })
}

/// Waits for at most 300 ms. False when `run` ended: the person stays in OSNotepad.
fn still_there(link: &mut TcpStream) -> bool {
    match link.read(&mut [0; 16]) {
        Ok(read) => read > 0,
        Err(error) => matches!(
            error.kind(),
            io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut | io::ErrorKind::Interrupted
        ),
    }
}

/// Waits until nothing of OSNotepad runs, seen twice in a row.
fn wait_until_closed(
    most: Duration,
    look: impl Fn() -> Result<Open, Stop>,
    mut go_on: impl FnMut() -> bool,
) -> Result<(), Stop> {
    let start = Instant::now();
    let mut closed = 0;
    loop {
        closed = if look()? == Open::default() {
            closed + 1
        } else {
            0
        };
        if closed == 2 {
            return Ok(());
        }
        if !go_on() {
            return Err(Stop::Failed("cancelled".into()));
        }
        if start.elapsed() > most {
            return Err(Stop::Failed("not-closed".into()));
        }
    }
}

/// The checked copy of an installer, in a folder of its own that is deleted at the end.
struct Taken {
    release: Release,
    folder: PathBuf,
    installer: PathBuf,
}

impl Drop for Taken {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.installer);
        system::delete_folder(&self.folder);
    }
}

fn take(dir: &Path, key: &PublicKey) -> Result<Taken, Stop> {
    let stop = |problem| match problem {
        Problem::Invalid(why) => {
            log(format!("refused: {why}"));
            Stop::Invalid
        }
        Problem::Io(error) => {
            log(error);
            Stop::Failed("copy".into())
        }
    };
    let release = release::read(dir, key, release::installed_version()).map_err(stop)?;
    let folder = system::private_folder().map_err(|error| stop(error.into()))?;
    let installer = folder.join(system::INSTALLER);
    let taken = Taken {
        release,
        folder,
        installer,
    };
    taken.release.take(dir, &taken.installer).map_err(stop)?;
    Ok(taken)
}

fn from_terminal(folder: &Path) -> ExitCode {
    let Some(key) = release::key() else {
        eprintln!("Updating is not set up in this copy of OSNotepad.");
        return ExitCode::FAILURE;
    };
    let Some(dir) = newest(folder, &key) else {
        eprintln!("No new version is waiting. In OSNotepad, press \"Check for updates\" first.");
        return ExitCode::FAILURE;
    };
    // The installer for macOS refuses while OSNotepad is open.
    if cfg!(target_os = "macos") && look().is_ok_and(|open| open.windows > 0) {
        eprintln!("Close OSNotepad for every user of this Mac first. Then type the command again.");
        return ExitCode::FAILURE;
    }
    let result = take(&dir, &key).and_then(|taken| {
        println!("Installing OSNotepad {}…", taken.release.version_text());
        system::install(&taken.installer).map_err(Stop::Failed)
    });
    match result {
        Ok(()) => {
            println!("Done. If OSNotepad is open, close it and open it again.");
            ExitCode::SUCCESS
        }
        Err(Stop::Failed(code)) => {
            eprintln!("The update did not work ({code}). Notes are safe.");
            ExitCode::FAILURE
        }
        Err(_) => {
            eprintln!("The download did not pass the safety check. Nothing was changed.");
            ExitCode::FAILURE
        }
    }
}

/// The folder with the newest good download.
fn newest(folder: &Path, key: &PublicKey) -> Option<PathBuf> {
    std::fs::read_dir(folder)
        .ok()?
        .filter_map(|entry| {
            let dir = entry.ok()?.path();
            let release = release::read(&dir, key, release::installed_version()).ok()?;
            Some((release.version, dir))
        })
        .max()
        .map(|(_version, dir)| dir)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::release::tests::{description, download, keys, Folder};
    use std::cell::Cell;

    const OPEN: Open = Open {
        windows: 1,
        others: 2,
    };

    #[test]
    fn waits_until_everything_is_closed() {
        let looks = Cell::new(0);
        let look = || {
            looks.set(looks.get() + 1);
            // Closed for a moment only, and then the backend is still there.
            Ok(match looks.get() {
                1 => OPEN,
                2 => Open::default(),
                3 => Open {
                    windows: 0,
                    others: 1,
                },
                _ => Open::default(),
            })
        };
        assert_eq!(wait_until_closed(CLOSES, look, || true), Ok(()));
        assert_eq!(looks.get(), 5);
    }

    #[test]
    fn stops_when_the_person_stays_or_never_closes() {
        let failed = |code: &str| Err(Stop::Failed(code.into()));
        assert_eq!(
            wait_until_closed(CLOSES, || Ok(OPEN), || false),
            failed("cancelled")
        );
        assert_eq!(
            wait_until_closed(Duration::ZERO, || Ok(OPEN), || true),
            failed("not-closed")
        );
    }

    #[test]
    fn notices_that_the_other_part_ended() {
        let listener = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
        let mut link = connect(listener.local_addr().unwrap().port(), "token").unwrap();
        link.set_read_timeout(Some(Duration::from_millis(50)))
            .unwrap();
        let other = listener.accept().unwrap();
        assert!(still_there(&mut link));
        // Read before closing, as `run` does: otherwise the connection ends with an error.
        drop(other);
        assert!(!still_there(&mut link));
    }

    #[test]
    fn a_terminal_takes_the_newest_good_download() {
        let folder = Folder::new();
        let put = |name: &str, version| {
            download(&folder.0.join(name), &description(version, b"x"), b"x");
        };
        assert_eq!(newest(&folder.0, &keys().pk), None);
        put("a", "900.10.0");
        put("b", "900.9.0");
        put("old", "0.0.1");
        put("changed", "901.0.0");
        std::fs::write(folder.0.join("changed/osnotepad-update.json"), "{}").unwrap();
        std::fs::write(folder.0.join("a file"), "x").unwrap();
        assert_eq!(newest(&folder.0, &keys().pk), Some(folder.0.join("a")));
        assert_eq!(newest(&folder.0.join("nothing"), &keys().pk), None);
    }
}
