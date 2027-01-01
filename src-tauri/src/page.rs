//! Loading the page again after the web view's own process for it crashed.
//!
//! Each system shows a page in a process of its own. When that crashes or is ended
//! because memory ran out, the window stays open and blank. OSNotepad's start page is
//! then loaded. The sign-in cookie is not in that process, so the person stays signed in,
//! and OSNotepad offers text that was not saved yet.
//!
//! The start page, and not the same page again: that would send a form a second time, and
//! a note that makes the page crash would do it again.
//!
//! On macOS Tauri says when it happens (main.rs).

use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::SystemTime;

use tauri::{AppHandle, Manager, Url, WebviewWindow};

use crate::{fail, Shell, WINDOW};

/// The page of our window crashed: loads the start page, or gives up when it keeps crashing.
pub fn crashed(app: &AppHandle, shell: &Shell) {
    if shell.stopping.load(Ordering::SeqCst) {
        return;
    }
    eprintln!("osnotepad: the page stopped");
    if shell.page_loads.lock().unwrap().allow(SystemTime::now()) {
        if let Some(window) = app.get_webview_window(WINDOW) {
            let loaded = match shell.port.load(Ordering::SeqCst) {
                // The backend is still starting: the splash page.
                0 => window.reload(),
                port => window.navigate(start_page(port)),
            };
            if let Err(error) = loaded {
                eprintln!("osnotepad: could not load the page again: {error}");
            }
        }
    } else {
        fail(
            app,
            shell,
            "The page of OSNotepad keeps stopping.\n\nPlease start OSNotepad again. Notes that were saved are safe.".into(),
        );
    }
}

fn start_page(port: u16) -> Url {
    format!("http://127.0.0.1:{port}/")
        .parse()
        .expect("valid URL")
}

/// Calls `crashed` when the page's process ends by itself.
#[cfg(target_os = "linux")]
pub fn watch(window: &WebviewWindow, shell: &Arc<Shell>) -> tauri::Result<()> {
    use webkit2gtk::WebViewExt;

    let (app, shell) = (window.app_handle().clone(), shell.clone());
    window.with_webview(move |webview| {
        webview
            .inner()
            .connect_web_process_terminated(move |_, _| crashed(&app, &shell));
    })
}

/// Calls `crashed` when the page's process ends by itself.
#[cfg(windows)]
pub fn watch(window: &WebviewWindow, shell: &Arc<Shell>) -> tauri::Result<()> {
    use webview2_com::Microsoft::Web::WebView2::Win32::{
        COREWEBVIEW2_PROCESS_FAILED_KIND, COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED,
        COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED,
    };
    use webview2_com::ProcessFailedEventHandler;

    let (app, shell) = (window.app_handle().clone(), shell.clone());
    window.with_webview(move |webview| {
        let handler = ProcessFailedEventHandler::create(Box::new(move |_, args| {
            let mut kind = COREWEBVIEW2_PROCESS_FAILED_KIND::default();
            if let Some(args) = args {
                // SAFETY: `kind` lives until the call returns.
                unsafe { args.ProcessFailedKind(&mut kind)? };
            }
            match kind {
                COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED => crashed(&app, &shell),
                // The whole web view is gone, and this window cannot get a new one.
                // Ending without a goodbye makes the watcher open OSNotepad again.
                COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED
                    if !shell.stopping.load(Ordering::SeqCst) =>
                {
                    eprintln!("osnotepad: the web view stopped");
                    std::process::exit(1);
                }
                // The web view starts its other processes again by itself.
                _ => {}
            }
            Ok(())
        }));
        let mut token = 0;
        // SAFETY: called on the window's own thread, with a web view that is open.
        let result = unsafe {
            webview
                .controller()
                .CoreWebView2()
                .and_then(|view| view.add_ProcessFailed(&handler, &mut token))
        };
        if let Err(error) = result {
            eprintln!("osnotepad: cannot hear when the page stops: {error}");
        }
    })
}

/// macOS: see `on_web_content_process_terminate` in main.rs.
#[cfg(target_os = "macos")]
pub fn watch(_window: &WebviewWindow, _shell: &Arc<Shell>) -> tauri::Result<()> {
    Ok(())
}
