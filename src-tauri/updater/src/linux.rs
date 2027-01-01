//! Linux: pkexec asks for the password, and apt installs.

use std::ffi::OsStr;
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::process::{Command, Stdio};

pub use crate::unix::{
    delete_folder, is_administrator, leave_terminal, move_out_of_the_way, private_folder, Asked,
};
use crate::{unix, No, Open, Options};

pub const INSTALLER: &str = "osnotepad.deb";

const WINDOW: &str = "/usr/bin/osnotepad-app";
const FOLDER: &[u8] = b"/usr/lib/osnotepad/";
/// The path that packaging/in.osworks.osnotepad.policy names.
const UPDATER: &str = "/usr/lib/osnotepad/osnotepad-updater";

pub fn ask(_options: &Options, args: &[&OsStr]) -> io::Result<Result<Asked, No>> {
    let mut command = Command::new("pkexec");
    command
        .arg("--disable-internal-agent")
        .arg(UPDATER)
        .args(args)
        .env("LC_ALL", "C");
    match Asked::start(command, read_pkexec) {
        Ok(asked) => Ok(Ok(asked)),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Err(No::NoAgent)),
        Err(error) => Err(error),
    }
}

/// 126: the question was closed. 127: wrong passwords, no right to it, or nothing that
/// can ask. Every other code is our own.
fn read_pkexec(code: Option<i32>, said: &str) -> Result<(), No> {
    match code {
        Some(126) => Err(No::Refused),
        Some(127) if said.contains("Not authorized") => Err(No::Refused),
        Some(127) => Err(No::NoAgent),
        _ => Ok(()),
    }
}

pub fn open_now() -> io::Result<Open> {
    let mut open = Open::default();
    for entry in fs::read_dir("/proc")? {
        let Ok(entry) = entry else { continue };
        if !entry.file_name().as_bytes().iter().all(u8::is_ascii_digit) {
            continue;
        }
        // A process may end while we look.
        let Ok(line) = fs::read(entry.path().join("cmdline")) else {
            continue;
        };
        let mut args = line.split(|&b| b == 0);
        let first = args.next().unwrap_or_default();
        // Where the link cannot be read (a container), the first word has to do.
        let link = fs::read_link(entry.path().join("exe"));
        let program = link
            .as_ref()
            .map_or(first, |path| path.as_os_str().as_bytes());
        count(&mut open, program, args.next().unwrap_or_default());
    }
    Ok(open)
}

fn count(open: &mut Open, program: &[u8], argument: &[u8]) {
    // The package was updated while the program runs.
    let program = program.strip_suffix(b" (deleted)").unwrap_or(program);
    if program == WINDOW.as_bytes() && !argument.starts_with(b"--watch=") {
        open.windows += 1;
    } else if program == WINDOW.as_bytes()
        || (program.starts_with(FOLDER) && program != UPDATER.as_bytes())
    {
        open.others += 1;
    }
}

/// As scripts/install.sh does it. The lists of packages are only read from the internet
/// when something is missing.
pub fn install(package: &Path) -> Result<(), String> {
    // pkexec ends us when `run` ends. From here on the work is finished anyway.
    // SAFETY: this option takes one number.
    unsafe { libc::prctl(libc::PR_SET_PDEATHSIG, 0) };
    let apt = |args: &[&OsStr]| {
        let options = ["-o", "DPkg::Lock::Timeout=120", "-o", "Dpkg::Use-Pty=0"];
        let all: Vec<&OsStr> = options
            .iter()
            .map(OsStr::new)
            .chain(args.iter().copied())
            .collect();
        unix::run_installer("/usr/bin/apt-get", &all)
    };
    let install = || {
        apt(&[
            "install".as_ref(),
            "-y".as_ref(),
            "--no-install-recommends".as_ref(),
            package.as_os_str(),
        ])
    };
    install().or_else(|_| {
        let _ = apt(&["update".as_ref()]);
        install()
    })
}

pub fn open(_options: &Options, argument: Option<&str>) -> io::Result<()> {
    Command::new(WINDOW)
        .args(argument)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .spawn()
        .map(drop)
}

/// Shows a message with what the desktop has.
pub fn show(message: &str) {
    for (program, args) in [
        ("zenity", &["--info", "--title=OSNotepad", "--text"][..]),
        ("kdialog", &["--title", "OSNotepad", "--msgbox"]),
        ("xmessage", &["-center"]),
        ("notify-send", &["OSNotepad"]),
    ] {
        if Command::new(program)
            .args(args)
            .arg(message)
            .status()
            .is_ok()
        {
            return;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tells_a_window_from_the_rest() {
        let mut open = Open::default();
        let mut see = |program: &str, argument: &str| {
            count(&mut open, program.as_bytes(), argument.as_bytes())
        };
        see("/usr/bin/osnotepad-app", "");
        see("/usr/bin/osnotepad-app (deleted)", "--reopened=5");
        see("/usr/bin/osnotepad-app", "--watch=");
        see("/usr/lib/osnotepad/rel/erts-15.2/bin/beam.smp", "--");
        see("/usr/lib/osnotepad/osnotepad-updater", "install");
        see("/usr/bin/osnotepad-app-other", "");
        see("/usr/bin/vim", "/usr/bin/osnotepad-app");
        let expected = Open {
            windows: 2,
            others: 2,
        };
        assert_eq!(open, expected);
        assert!(open_now().is_ok());
    }

    #[test]
    fn reads_the_answer_of_pkexec() {
        let error = "Error executing command as another user: ";
        let read = |code, said: &str| read_pkexec(Some(code), &format!("{error}{said}"));
        assert_eq!(read(126, "Request dismissed"), Err(No::Refused));
        assert_eq!(read(127, "Not authorized"), Err(No::Refused));
        assert_eq!(
            read(127, "No authentication agent found."),
            Err(No::NoAgent)
        );
        assert_eq!(read_pkexec(Some(1), ""), Ok(()));
    }
}
