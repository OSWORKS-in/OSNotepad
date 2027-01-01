//! Starting the program that installs an update, and closing the window for it.
//!
//! The backend downloads the new version and then sends "update"
//! (lib/notepad/updates.ex). The window starts the updater as the person, which asks for
//! the computer's administrator password (updater/src/run.rs). It tells in one word a line
//! how far it is, and the page shows that. At `close`, the window closes as always: the
//! open note is saved first (closing.rs). The updater waits for that, and opens the new
//! version.

use std::io::{self, BufRead, BufReader};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::Arc;
use std::thread;

use serde::Deserialize;
use tauri::{AppHandle, Manager};

use crate::{Shell, WINDOW};

/// What the backend is told about the update.
pub const STATE: &str = "update-state";

#[derive(Deserialize)]
struct Update {
    /// The folder with the download. The updater checks what is in it.
    dir: PathBuf,
}

pub fn start(app: &AppHandle, shell: &Arc<Shell>, payload: &[u8]) {
    let Ok(update) = serde_json::from_slice::<Update>(payload) else {
        eprintln!("osnotepad: ignored a malformed \"update\" message");
        return;
    };
    let (app, shell) = (app.clone(), shell.clone());
    thread::spawn(move || {
        // The one before asked for the backend that ran before this one.
        stop(&shell);
        match command(&app).and_then(|command| spawn(command, &update)) {
            Ok(child) => follow(&app, &shell, child),
            Err(error) => {
                eprintln!("osnotepad: could not start the update: {error}");
                tell(&shell, "failed no-updater");
            }
        }
    });
}

/// The person stays in OSNotepad: nothing is installed.
pub fn cancel(shell: &Shell) {
    if stop(shell) {
        tell(shell, "cancelled");
    }
}

/// Ends the updater, and with it the part that has administrator rights, which installs
/// nothing before this window is closed. True if there was one.
fn stop(shell: &Shell) -> bool {
    let Some(mut updater) = shell.updater.lock().unwrap().take() else {
        return false;
    };
    let _ = updater.kill();
    let _ = updater.wait();
    true
}

fn tell(shell: &Shell, word: &str) {
    if let Some(link) = shell.link.lock().unwrap().as_ref() {
        let _ = link.broadcast(STATE, format!("state {word}").as_bytes());
    }
}

/// The updater, as it is installed.
#[cfg(unix)]
fn command(app: &AppHandle) -> io::Result<Command> {
    let folder = match cfg!(target_os = "macos") {
        true => app.path().resource_dir().map_err(io::Error::other)?,
        false => "/usr/lib/osnotepad".into(),
    };
    let mut command = Command::new(folder.join("osnotepad-updater"));
    command.arg("run");
    Ok(command)
}

/// A copy of the updater in the person's own folder (folders.rs): setup replaces the one
/// in the install folder, and closes what runs from there.
#[cfg(windows)]
fn command(app: &AppHandle) -> io::Result<Command> {
    const NAME: &str = "osnotepad-updater.exe";
    let window = std::env::current_exe()?;
    let folder = crate::folders::window_data(app).ok_or_else(|| io::Error::other("no folder"))?;
    let copy = folder.join(NAME);
    std::fs::copy(window.with_file_name(NAME), &copy)?;

    let mut command = Command::new(copy);
    command.arg("run").arg("--app").arg(window);
    if let Some(window) = app.get_webview_window(WINDOW) {
        let number = window.hwnd().map_err(io::Error::other)?.0 as usize;
        command.arg("--window").arg(number.to_string());
    }
    Ok(command)
}

fn spawn(mut command: Command, update: &Update) -> io::Result<Child> {
    command
        .arg("--dir")
        .arg(&update.dir)
        // Ends when this window ends.
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
}

/// Reads the updater's words until it ends.
fn follow(app: &AppHandle, shell: &Shell, mut updater: Child) {
    let id = updater.id();
    let words = updater.stdout.take();
    *shell.updater.lock().unwrap() = Some(updater);

    let mut ended = false;
    for word in BufReader::new(words.expect("its stdout is a pipe")).lines() {
        let Ok(word) = word else { break };
        if word == "close" {
            tell(shell, "closing");
            if let Some(window) = app.get_webview_window(WINDOW) {
                let _ = window.close();
            }
        } else {
            tell(shell, &word);
            ended = true;
        }
    }

    // Not there when it was stopped on purpose.
    let mut updater = shell.updater.lock().unwrap();
    if updater.as_ref().is_some_and(|updater| updater.id() == id) {
        let _ = updater.take().map(|mut updater| updater.wait());
        drop(updater);
        if !ended {
            tell(shell, "failed ended");
        }
    }
}
