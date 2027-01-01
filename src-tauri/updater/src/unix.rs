//! What Linux and macOS have in common.

use std::ffi::OsStr;
use std::fs;
use std::io::{self, BufRead, BufReader};
use std::os::unix::fs::{DirBuilderExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::thread::{self, JoinHandle};

use crate::{log, random_hex, No};

pub fn is_administrator() -> bool {
    // SAFETY: geteuid has no conditions.
    unsafe { libc::geteuid() == 0 }
}

/// Leaves the terminal that OSNotepad was started from: closing it or pressing Ctrl+C
/// must not stop an update, and the password is asked in a window, never there.
pub fn leave_terminal() {
    // SAFETY: setsid has no conditions. It fails only for the leader of a group.
    unsafe { libc::setsid() };
}

/// A program that runs can be replaced here.
pub fn move_out_of_the_way() -> io::Result<bool> {
    Ok(false)
}

/// A new folder that only root can change. Everyone may look into it: apt reads the
/// package as a user of its own.
pub fn private_folder() -> io::Result<PathBuf> {
    // Ours may come from the person, and would then let others write to the copy.
    // SAFETY: umask has no conditions.
    unsafe { libc::umask(0o022) };
    let folder = Path::new("/var/tmp").join(format!("osnotepad-update-{}", random_hex(8)));
    // Fails if it exists, also as a link.
    fs::DirBuilder::new().mode(0o700).create(&folder)?;
    fs::set_permissions(&folder, fs::Permissions::from_mode(0o755))?;
    Ok(folder)
}

pub fn delete_folder(folder: &Path) {
    let _ = fs::remove_dir_all(folder);
}

/// The program that asks for the password, and then runs our other part.
pub struct Asked {
    child: Child,
    /// What it writes to stderr. Always read: a full pipe would stop an installer.
    said: Option<JoinHandle<String>>,
    read: fn(Option<i32>, &str) -> Result<(), No>,
}

impl Asked {
    pub fn start(
        mut command: Command,
        read: fn(Option<i32>, &str) -> Result<(), No>,
    ) -> io::Result<Self> {
        let mut child = command
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()?;
        let said = child
            .stderr
            .take()
            .map(|pipe| thread::spawn(|| follow(pipe)));
        Ok(Self { child, said, read })
    }

    /// `None` while the question is open or our other part runs.
    pub fn answer(&mut self) -> io::Result<Option<Result<(), No>>> {
        let Some(status) = self.child.try_wait()? else {
            return Ok(None);
        };
        let said = self.said.take().and_then(|said| said.join().ok());
        let said = said.unwrap_or_default();
        Ok(Some((self.read)(status.code(), &said)))
    }
}

fn follow(pipe: impl io::Read) -> String {
    let mut said = String::new();
    for line in BufReader::new(pipe).split(b'\n').map_while(Result::ok) {
        let line = String::from_utf8_lossy(&line);
        log(&line);
        if said.len() < 10_000 {
            said.push_str(&line);
            said.push('\n');
        }
    }
    said
}

/// Runs an installer. The error is `install-<exit code>`.
pub fn run_installer(program: &str, args: &[&OsStr]) -> Result<(), String> {
    let status = Command::new(program)
        .args(args)
        .env_clear()
        .env("PATH", "/usr/sbin:/usr/bin:/sbin:/bin")
        .env("HOME", "/")
        .env("LC_ALL", "C")
        .env("DEBIAN_FRONTEND", "noninteractive")
        .stdin(Stdio::null())
        .status();
    match status {
        Ok(status) if status.success() => Ok(()),
        Ok(status) => Err(match status.code() {
            Some(code) => format!("install-{code}"),
            None => "install-ended".into(),
        }),
        Err(error) => {
            log(format!("{program}: {error}"));
            Err("install".into())
        }
    }
}
