//! Closing the window without losing text.
//!
//! The close is held while the page saves the open note. The page answers in
//! `window.osnotepadClose` (assets/js/editor/close.js); it is only asked, and
//! gets no command it could call. When the text can't be saved, the page asks
//! the user. A page that does not answer never keeps the window open.

use std::sync::atomic::Ordering;
use std::sync::{mpsc, Arc};
use std::thread;
use std::time::{Duration, Instant};

use tauri::WebviewWindow;

use crate::{update, Shell};

const ANSWER_TIMEOUT: Duration = Duration::from_secs(5);
/// The page itself stops waiting for a save after 8 seconds and asks the user.
const SAVE_TIMEOUT: Duration = Duration::from_secs(15);

/// How far the page is.
#[derive(Debug, PartialEq)]
enum Page {
    Saving,
    Asking,
    Stays,
    /// Saved, nothing to save, or closing without saving. Also a page of ours
    /// with no editor script (the "Starting…" page), and no usable answer.
    Done,
}

/// The user closes the window. Returns whether the close has to wait; the
/// window then closes by itself when the page is done.
pub fn hold(window: &WebviewWindow, shell: &Arc<Shell>) -> bool {
    // Our page is not open yet, or the app is ending: nothing can be saved.
    // While the backend is started again, the page waits for it.
    if shell.port.load(Ordering::SeqCst) == 0 || shell.stopping.load(Ordering::SeqCst) {
        return false;
    }
    // Already on its way: another click on the button changes nothing.
    if shell.closing.swap(true, Ordering::SeqCst) {
        return true;
    }

    let waiting = (window.clone(), shell.clone());
    let started = thread::Builder::new()
        .name("close-wait".into())
        .spawn(move || wait_for_page(&waiting.0, &waiting.1));
    started.is_ok()
}

fn wait_for_page(window: &WebviewWindow, shell: &Shell) {
    let started = Instant::now();
    let mut asked = false;
    let mut page = ask(window, true);

    loop {
        match page {
            Page::Saving if started.elapsed() > SAVE_TIMEOUT => break,
            Page::Saving => thread::sleep(Duration::from_millis(100)),
            Page::Asking => {
                // The user has to see the question, also when the window was
                // closed from the taskbar.
                if !asked {
                    asked = true;
                    let _ = window.unminimize();
                    let _ = window.set_focus();
                }
                thread::sleep(Duration::from_millis(250));
            }
            Page::Stays => {
                shell.closing.store(false, Ordering::SeqCst);
                update::cancel(shell);
                return;
            }
            Page::Done => break,
        }
        page = ask(window, false);
    }

    if let Err(error) = window.destroy() {
        eprintln!("osnotepad: could not close the window: {error}");
        shell.closing.store(false, Ordering::SeqCst);
    }
}

/// Is one of our own pages still open? Not when a link was clicked while the backend
/// was away: the web view then shows its own error page. A page that is too busy to
/// answer is there.
pub fn page_is_open(window: &WebviewWindow) -> bool {
    let answer = evaluate(window, "typeof window.osnotepadClose === 'function'".into());
    answer.is_none_or(|answer| answer == "true")
}

/// Runs a script in the page and returns its value as JSON, or `None` when the page
/// does not answer.
fn evaluate(window: &WebviewWindow, script: String) -> Option<String> {
    let (sender, receiver) = mpsc::channel();
    window
        .eval_with_callback(script, move |answer| {
            let _ = sender.send(answer);
        })
        .ok()?;
    receiver.recv_timeout(ANSWER_TIMEOUT).ok()
}

/// Asks the page once. `start` begins a new close.
fn ask(window: &WebviewWindow, start: bool) -> Page {
    let script = format!(
        "typeof window.osnotepadClose === 'function' ? window.osnotepadClose({start}) : 'close'"
    );
    match evaluate(window, script) {
        Some(answer) => read(&answer),
        None => {
            eprintln!("osnotepad: the page did not answer; closing the window");
            Page::Done
        }
    }
}

/// The answer comes as JSON text, `"saving"` with its quotes.
fn read(answer: &str) -> Page {
    match serde_json::from_str::<String>(answer).as_deref() {
        Ok("saving") => Page::Saving,
        Ok("ask") => Page::Asking,
        Ok("stay") => Page::Stays,
        _ => Page::Done,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_pages_answer() {
        assert_eq!(read(r#""saving""#), Page::Saving);
        assert_eq!(read(r#""ask""#), Page::Asking);
        assert_eq!(read(r#""stay""#), Page::Stays);
        assert_eq!(read(r#""close""#), Page::Done);
    }

    #[test]
    fn an_unusable_answer_never_keeps_the_window_open() {
        for answer in ["", "null", "undefined", "saving", "{}", r#""later""#] {
            assert_eq!(read(answer), Page::Done, "{answer}");
        }
    }
}
