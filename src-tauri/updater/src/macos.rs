//! macOS: its own password window, and its `installer`.

use std::ffi::OsStr;
use std::io;
use std::path::Path;
use std::process::Command;

pub use crate::unix::{
    delete_folder, is_administrator, leave_terminal, move_out_of_the_way, private_folder, Asked,
};
use crate::{unix, No, Open, Options};

pub const INSTALLER: &str = "osnotepad.pkg";

const APP: &str = "/Applications/OSNotepad.app/";
const WINDOW: &str = "/Applications/OSNotepad.app/Contents/MacOS/osnotepad";
const UPDATER: &str = "/Applications/OSNotepad.app/Contents/Resources/osnotepad-updater";

/// Runs its arguments as the administrator, each quoted for the shell.
const ASK: &str = r#"on run argv
  set line to ""
  repeat with word in argv
    set line to line & quoted form of (contents of word as text) & " "
  end repeat
  do shell script line with prompt "OSNotepad wants to install its new version." with administrator privileges
end run"#;

pub fn ask(_options: &Options, args: &[&OsStr]) -> io::Result<Result<Asked, No>> {
    let mut command = Command::new("/usr/bin/osascript");
    command.args(["-e", ASK, UPDATER]).args(args);
    Asked::start(command, read_osascript).map(Ok)
}

fn read_osascript(code: Option<i32>, said: &str) -> Result<(), No> {
    match code {
        Some(0) => Ok(()),
        // The person pressed Cancel.
        _ if said.contains("(-128)") => Err(No::Refused),
        // Wrong passwords.
        _ if said.contains("(-60005)") => Err(No::Refused),
        // No right to open a window, for example over a remote connection.
        _ if said.contains("(-60007)") || said.contains("(-1713)") => Err(No::NoAgent),
        _ => Ok(()),
    }
}

pub fn open_now() -> io::Result<Open> {
    let list = Command::new("/bin/ps").args(["-axo", "args="]).output()?;
    if !list.status.success() {
        return Err(io::Error::other("ps did not work"));
    }
    let mut open = Open::default();
    for line in String::from_utf8_lossy(&list.stdout).lines() {
        count(&mut open, line);
    }
    Ok(open)
}

fn count(open: &mut Open, line: &str) {
    let (program, argument) = line.split_once(' ').unwrap_or((line, ""));
    if program == WINDOW && !argument.starts_with("--watch=") {
        open.windows += 1;
    } else if program.starts_with(APP) && program != UPDATER {
        open.others += 1;
    }
}

pub fn install(package: &Path) -> Result<(), String> {
    unix::run_installer(
        "/usr/sbin/installer",
        &[
            "-pkg".as_ref(),
            package.as_os_str(),
            "-target".as_ref(),
            "/".as_ref(),
        ],
    )
}

/// As from the Finder, so that the window comes to the front.
pub fn open(_options: &Options, argument: Option<&str>) -> io::Result<()> {
    let mut command = Command::new("/usr/bin/open");
    command.args(["-n", APP]);
    if let Some(argument) = argument {
        command.args(["--args", argument]);
    }
    let status = command.status()?;
    if status.success() {
        Ok(())
    } else {
        Err(io::Error::other("open did not work"))
    }
}

pub fn show(message: &str) {
    let script = "on run argv\ndisplay dialog (item 1 of argv) with title \"OSNotepad\" \
                  buttons {\"OK\"} default button 1\nend run";
    let _ = Command::new("/usr/bin/osascript")
        .args(["-e", script, message])
        .status();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tells_a_window_from_the_rest() {
        let mut open = Open::default();
        for line in [
            WINDOW,
            &format!("{WINDOW} --watch="),
            &format!("{UPDATER} run --dir x"),
            "/Applications/OSNotepad.app/Contents/Resources/rel/erts-15.2/bin/beam.smp -- x",
            "/usr/bin/vim /Applications/OSNotepad.app/Contents/MacOS/osnotepad",
        ] {
            count(&mut open, line);
        }
        let expected = Open {
            windows: 1,
            others: 2,
        };
        assert_eq!(open, expected);
        assert!(open_now().is_ok());
    }

    #[test]
    fn reads_the_answer_of_osascript() {
        let read = |said| read_osascript(Some(1), said);
        assert_eq!(
            read("execution error: User canceled. (-128)"),
            Err(No::Refused)
        );
        assert_eq!(read("execution error: The authorization was denied since no user interaction was possible. (-60007)"), Err(No::NoAgent));
        assert_eq!(
            read("The command exited with a non-zero status. (1)"),
            Ok(())
        );
        assert_eq!(read_osascript(Some(0), ""), Ok(()));
    }
}
