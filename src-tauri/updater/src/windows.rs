//! Windows: its question for administrator rights, and OSNotepad's own setup.

use std::collections::HashMap;
use std::ffi::{OsStr, OsString};
use std::io;
use std::mem::size_of;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::ptr::null;

use windows_sys::Win32::Foundation::{CloseHandle, ERROR_CANCELLED, HWND, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Storage::FileSystem::{MoveFileExW, MOVEFILE_DELAY_UNTIL_REBOOT};
use windows_sys::Win32::System::Diagnostics::ToolHelp::{
    CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS,
};
use windows_sys::Win32::UI::Shell::{
    IsUserAnAdmin, ShellExecuteExW, SEE_MASK_NOASYNC, SHELLEXECUTEINFOW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    MessageBoxW, MB_ICONINFORMATION, MB_OK, MB_SETFOREGROUND, SW_HIDE,
};

use crate::{log, random_hex, No, Open, Options};

pub const INSTALLER: &str = "osnotepad-setup.exe";

const WINDOW: &str = "osnotepad.exe";
const UPDATER: &str = "osnotepad-updater.exe";
/// Next to the install folder, in Program Files: only administrators can change it.
const OUR_FOLDER: &str = "OSNotepad-update-";

pub fn is_administrator() -> bool {
    // SAFETY: IsUserAnAdmin has no conditions.
    unsafe { IsUserAnAdmin() != 0 }
}

pub fn leave_terminal() {}

/// There is nothing to wait for: Windows gives its answer before `ask` returns.
pub struct Asked;

impl Asked {
    pub fn answer(&mut self) -> io::Result<Option<Result<(), No>>> {
        Ok(Some(Ok(())))
    }
}

/// Starts the updater in the install folder. We run from a copy that the person could
/// change; that one only an administrator can.
pub fn ask(options: &Options, args: &[&OsStr]) -> io::Result<Result<Asked, No>> {
    let file = wide(app(options)?.with_file_name(UPDATER).as_os_str());
    let verb = wide(OsStr::new("runas"));
    let window: usize = options
        .text("--window")
        .and_then(|n| n.parse().ok())
        .unwrap_or(0);
    let line = wide(&command_line(args)?);
    let mut info = SHELLEXECUTEINFOW {
        cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
        // This thread handles no messages.
        fMask: SEE_MASK_NOASYNC,
        // The question comes to the front, and not only to the taskbar.
        hwnd: window as HWND,
        lpVerb: verb.as_ptr(),
        lpFile: file.as_ptr(),
        lpParameters: line.as_ptr(),
        nShow: SW_HIDE,
        ..Default::default()
    };
    // SAFETY: the texts end with a zero and live until the call returns.
    if unsafe { ShellExecuteExW(&mut info) } != 0 {
        return Ok(Ok(Asked));
    }
    let error = io::Error::last_os_error();
    if error.raw_os_error() == Some(ERROR_CANCELLED as i32) {
        Ok(Err(No::Refused))
    } else {
        Err(error)
    }
}

/// The program of the window.
fn app(options: &Options) -> io::Result<&Path> {
    let app = options.get("--app").map(Path::new);
    app.ok_or_else(|| io::Error::other("--app is missing"))
}

/// Every argument in quotes. None of ours has one in it or ends with a backslash, and
/// then Windows needs no more than that.
fn command_line(args: &[&OsStr]) -> io::Result<OsString> {
    let mut line = OsString::new();
    for arg in args {
        let text = arg.to_string_lossy();
        if text.contains('"') || text.ends_with('\\') {
            return Err(io::Error::other("an argument cannot be passed on"));
        }
        if !line.is_empty() {
            line.push(" ");
        }
        line.push("\"");
        line.push(arg);
        line.push("\"");
    }
    Ok(line)
}

fn wide(text: &OsStr) -> Vec<u16> {
    text.encode_wide().chain(Some(0)).collect()
}

fn our_folder() -> io::Result<PathBuf> {
    let program = std::env::current_exe()?;
    program
        .parent()
        .map(Into::into)
        .ok_or_else(|| io::Error::other("no folder"))
}

fn is_ours(folder: &Path) -> bool {
    folder
        .file_name()
        .is_some_and(|name| name.to_string_lossy().starts_with(OUR_FOLDER))
}

/// Starts a copy of this program that does the work, because setup replaces this file.
/// True when the copy was started. Copies from earlier updates are deleted.
pub fn move_out_of_the_way() -> io::Result<bool> {
    let here = our_folder()?;
    if is_ours(&here) {
        return Ok(false);
    }
    let parent = here.parent().ok_or_else(|| io::Error::other("no folder"))?;
    for entry in std::fs::read_dir(parent)?.flatten() {
        if is_ours(&entry.path()) {
            let _ = std::fs::remove_dir_all(entry.path());
        }
    }
    let folder = parent.join(format!("{OUR_FOLDER}{}", random_hex(8)));
    std::fs::create_dir(&folder)?;
    let copy = folder.join(UPDATER);
    std::fs::copy(std::env::current_exe()?, &copy)?;
    Command::new(copy)
        .args(std::env::args_os().skip(1))
        .current_dir(folder)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()?;
    Ok(true)
}

/// The copy's own folder.
pub fn private_folder() -> io::Result<PathBuf> {
    let folder = our_folder()?;
    if is_ours(&folder) {
        Ok(folder)
    } else {
        Err(io::Error::other("not in a folder of its own"))
    }
}

/// This program runs in it: Windows deletes both when it starts the next time.
pub fn delete_folder(folder: &Path) {
    for path in [&folder.join(UPDATER), folder] {
        let path = wide(path.as_os_str());
        // SAFETY: the path ends with a zero; no new name means "delete".
        unsafe { MoveFileExW(path.as_ptr(), null(), MOVEFILE_DELAY_UNTIL_REBOOT) };
    }
}

pub fn open_now() -> io::Result<Open> {
    // SAFETY: no conditions; the handle is checked and closed below.
    let list = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) };
    if list == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    let mut entry = PROCESSENTRY32W {
        dwSize: size_of::<PROCESSENTRY32W>() as u32,
        ..Default::default()
    };
    let mut parents = HashMap::new();
    // SAFETY: `entry` has its size set, and `list` is open.
    let mut more = unsafe { Process32FirstW(list, &mut entry) };
    while more != 0 {
        let name = entry.szExeFile;
        let end = name.iter().position(|&c| c == 0).unwrap_or(name.len());
        if OsString::from_wide(&name[..end]).eq_ignore_ascii_case(WINDOW) {
            parents.insert(entry.th32ProcessID, entry.th32ParentProcessID);
        }
        // SAFETY: as above.
        more = unsafe { Process32NextW(list, &mut entry) };
    }
    // SAFETY: `list` is open and not used any more.
    unsafe { CloseHandle(list) };
    Ok(count(&parents))
}

/// Each process of the window program with its parent. The copy that watches a window
/// was started by it (src-tauri/src/watch.rs).
fn count(parents: &HashMap<u32, u32>) -> Open {
    let watches = |parent: &&u32| parents.contains_key(*parent);
    let others = parents.values().filter(watches).count();
    Open {
        windows: parents.len() - others,
        others,
    }
}

/// Setup stops the background service and starts the new one.
pub fn install(setup: &Path) -> Result<(), String> {
    match Command::new(setup).arg("/S").stdin(Stdio::null()).status() {
        Ok(status) if status.success() => Ok(()),
        Ok(status) => Err(format!("install-{}", status.code().unwrap_or(-1))),
        Err(error) => {
            log(error);
            Err("install".into())
        }
    }
}

pub fn open(options: &Options, argument: Option<&str>) -> io::Result<()> {
    Command::new(app(options)?)
        .args(argument)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map(drop)
}

pub fn show(message: &str) {
    let (text, title) = (wide(message.as_ref()), wide("OSNotepad".as_ref()));
    let style = MB_OK | MB_ICONINFORMATION | MB_SETFOREGROUND;
    // SAFETY: both texts end with a zero; the message belongs to no window.
    unsafe { MessageBoxW(std::ptr::null_mut(), text.as_ptr(), title.as_ptr(), style) };
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn tells_a_window_from_the_one_that_watches_it() {
        // 10 and 30 are windows, 20 and 40 watch them; 1 is the Explorer.
        let parents = HashMap::from([(10, 1), (20, 10), (30, 1), (40, 30)]);
        let expected = Open {
            windows: 2,
            others: 2,
        };
        assert_eq!(count(&parents), expected);
        assert_eq!(open_now().unwrap(), Open::default());
    }

    #[test]
    fn puts_arguments_in_quotes() {
        let line = |args: &[&str]| {
            command_line(&args.iter().map(OsStr::new).collect::<Vec<_>>())
                .map(|line| line.into_string().unwrap())
        };
        assert_eq!(
            line(&["install", r"C:\A b\c"]).unwrap(),
            r#""install" "C:\A b\c""#
        );
        assert!(line(&["a\"b"]).is_err());
        assert!(line(&[r"C:\"]).is_err());
    }
}
