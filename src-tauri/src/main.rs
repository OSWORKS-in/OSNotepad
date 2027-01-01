//! The OSNotepad desktop window (Tauri v2 + ElixirKit).
//!
//! On start it:
//!
//! 1. opens an ElixirKit PubSub channel on 127.0.0.1 (random port);
//! 2. makes a one-time launch token (32 random bytes);
//! 3. starts the backend: in a release build on Linux and macOS through the
//!    setgid helper `osnotepad-backend`, on Windows through the OSNotepad
//!    service, and in a debug build with `mix phx.server` (backend.rs);
//! 4. shows a "Starting…" page until the backend says "ready" with the port it
//!    listens on and our token (so no other program can redirect the window);
//! 5. opens `http://127.0.0.1:<port>/desktop/auth?t=<token>`.
//!
//! When the backend stops by itself, it is started again on the same port with a new
//! channel and the same token, and the open page connects again (restart.rs).
//!
//! When the page crashes, it is loaded again (page.rs). When this whole program crashes,
//! a second copy of it, which only waits for that, opens OSNotepad again (watch.rs).
//!
//! Closing the window first waits until the open note is saved (closing.rs).
//! Then it asks the backend to stop ("shutdown"), waits a few seconds, and only
//! then kills it.
//!
//! When a new version was downloaded, it starts the program that installs it (update.rs).
//!
//! On Windows the window also saves and opens files in the person's own folders
//! for the backend, which cannot open those itself (files.rs).

#![cfg_attr(not(debug_assertions), windows_subsystem = "windows")]

mod backend;
mod closing;
#[cfg(any(windows, test))]
mod files;
mod folders;
mod page;
mod restart;
mod update;
mod watch;

use std::io;
use std::net::TcpStream;
use std::process::Child;
use std::sync::atomic::{AtomicBool, AtomicU16, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

use elixirkit::PubSub;
use serde::Deserialize;
use tauri::{AppHandle, Manager, RunEvent, Url, WebviewUrl, WebviewWindowBuilder, WindowEvent};
use tauri_plugin_dialog::{DialogExt, MessageDialogKind};

use backend::Backend;
use restart::{Limit, Restarts};
use watch::Opened;

const WINDOW: &str = "main";
const STARTUP_TIMEOUT: Duration = Duration::from_secs(30);
const SHUTDOWN_GRACE: Duration = Duration::from_secs(5);

/// State shared by the window, the channel's callbacks and the watcher thread.
struct Shell {
    /// The channel to the running backend, once it is ready. A message sent before
    /// that would wait for a connection that may never come.
    link: Mutex<Option<PubSub>>,
    backend: Mutex<Option<Backend>>,
    /// The port of the page: 0 before the first "ready". It stays while the backend
    /// is started again, because the page may still have text to save.
    port: AtomicU16,
    stopping: AtomicBool,
    /// The user closed the window and the page is still saving.
    closing: AtomicBool,
    opened: Opened,
    /// How often the page was loaded again after it crashed.
    page_loads: Mutex<Limit>,
    /// The program that installs an update, while it runs.
    updater: Mutex<Option<Child>>,
}

#[derive(Deserialize)]
struct Ready {
    port: u16,
    token: String,
}

fn main() {
    let opened = match watch::role(std::env::args_os().skip(1)) {
        watch::Role::Watcher(times) => return watch::run(times),
        watch::Role::Window(opened) => opened,
    };

    // Draw pages with Skia on the CPU instead of through the GPU path. On the
    // target PC (4 GB, Xfce, no GPU driver to speak of) this lowers the web
    // process's memory by 20-45 MB and looks the same (NFR-05; see
    // docs/findings-report.md). Set before any thread starts, so WebKit's
    // child processes inherit it; a value already in the environment wins.
    #[cfg(target_os = "linux")]
    if std::env::var_os("WEBKIT_SKIA_ENABLE_CPU_RENDERING").is_none() {
        std::env::set_var("WEBKIT_SKIA_ENABLE_CPU_RENDERING", "1");
    }

    let shell = Arc::new(Shell {
        link: Mutex::new(None),
        backend: Mutex::new(None),
        port: AtomicU16::new(0),
        stopping: AtomicBool::new(false),
        closing: AtomicBool::new(false),
        opened,
        page_loads: Mutex::default(),
        updater: Mutex::default(),
    });

    let builder = tauri::Builder::default();
    #[cfg(target_os = "macos")]
    let builder = builder.on_web_content_process_terminate({
        let shell = shell.clone();
        move |webview| page::crashed(webview.app_handle(), &shell)
    });
    #[cfg(target_os = "macos")]
    let builder = builder.menu(mac_menu).on_menu_event(|app, event| {
        if event.id() == QUIT {
            if let Some(window) = app.get_webview_window(WINDOW) {
                let _ = window.close();
            } else {
                app.exit(0);
            }
        }
    });

    let app = builder
        .plugin(tauri_plugin_dialog::init())
        .setup({
            let shell = shell.clone();
            move |app| {
                open_window(app.handle(), &shell)?;
                // Not earlier: a window that cannot open must not be opened again.
                watch::start(&shell.opened);
                start_backend(app.handle(), &shell);
                Ok(())
            }
        })
        .build(tauri::generate_context!())
        .expect("error while building the OSNotepad window");

    app.run(move |_app, event| {
        if let RunEvent::Exit = event {
            watch::bye();
            stop_backend(&shell);
        }
    });
}

/// Opens the window on the local "Starting…" page. It may only ever show that
/// page or our own backend.
fn open_window(app: &AppHandle, shell: &Arc<Shell>) -> tauri::Result<()> {
    let allowed = shell.clone();

    let mut builder = WebviewWindowBuilder::new(app, WINDOW, WebviewUrl::App("index.html".into()))
        .title("OSNotepad")
        .inner_size(WIDTH, HEIGHT)
        .min_inner_size(MIN_WIDTH, MIN_HEIGHT)
        .visible(false)
        .on_navigation(move |url| allowed_url(url, allowed.port.load(Ordering::SeqCst)));
    if let Some(folder) = folders::window_data(app) {
        builder = builder.data_directory(folder);
    }
    let window = builder.build()?;

    // The window first gets a size that fits the screen, for when the user
    // restores it, and then opens maximized over the desktop's free area.
    if let Err(e) = fit_to_screen(&window) {
        eprintln!("osnotepad: could not fit the window to the screen: {e}");
    }
    window.maximize()?;
    scale_to_screen(&window);
    window.show()?;

    let this = window.clone();
    let state = shell.clone();
    window.on_window_event(move |event| match event {
        // Moved to a screen with another scale: size the page for that screen.
        WindowEvent::ScaleFactorChanged { .. } => scale_to_screen(&this),
        WindowEvent::CloseRequested { api, .. } if closing::hold(&this, &state) => {
            api.prevent_close();
        }
        _ => {}
    });

    page::watch(&window, shell)?;

    // One window showing one live page needs no back/forward page cache and
    // only a small memory cache: tell WebKit it is a document viewer.
    #[cfg(target_os = "linux")]
    window.with_webview(|webview| {
        use webkit2gtk::{CacheModel, WebContextExt, WebViewExt};
        if let Some(context) = webview.inner().context() {
            context.set_cache_model(CacheModel::DocumentViewer);
        }
    })?;

    Ok(())
}

#[cfg(target_os = "macos")]
const QUIT: &str = "quit";

/// Tauri's own menu, but Quit (⌘Q) closes the window like its red button, so
/// that the open note is saved. The system's Quit ends the app at once.
#[cfg(target_os = "macos")]
fn mac_menu(app: &AppHandle) -> tauri::Result<tauri::menu::Menu<tauri::Wry>> {
    use tauri::menu::{Menu, MenuItem};

    let menu = Menu::default(app)?;
    let items = menu.items()?;
    if let Some(app_menu) = items.first().and_then(|item| item.as_submenu()) {
        // Quit is the last item of the first menu.
        if let Some(last) = app_menu.items()?.len().checked_sub(1) {
            app_menu.remove_at(last)?;
        }
        let name = format!("Quit {}", app.package_info().name);
        app_menu.append(&MenuItem::with_id(app, QUIT, name, true, Some("Cmd+Q"))?)?;
    }
    Ok(menu)
}

const WIDTH: f64 = 1180.0;
const HEIGHT: f64 = 780.0;
const MIN_WIDTH: f64 = 720.0;
const MIN_HEIGHT: f64 = 520.0;

/// Shrinks the window to fit the screen's free area, leaving room for the
/// title bar, so a 1366×768 laptop (or a 1280×800 one with a panel) shows the
/// editor's footer. Then centres it.
fn fit_to_screen(window: &tauri::WebviewWindow) -> tauri::Result<()> {
    let monitor = match window.current_monitor()? {
        Some(monitor) => Some(monitor),
        None => window.primary_monitor()?,
    };
    if let Some(monitor) = monitor {
        let area: tauri::LogicalSize<f64> =
            monitor.work_area().size.to_logical(monitor.scale_factor());
        let width = WIDTH.min(area.width - 16.0).max(MIN_WIDTH);
        let height = HEIGHT.min(area.height - 48.0).max(MIN_HEIGHT);
        window.set_size(tauri::LogicalSize::new(width, height))?;
    }
    window.center()
}

/// Zooms the page out a step on a small screen (a 14-inch laptop), so the
/// editor, its toolbar and the side panel fit as they do on a desktop.
fn scale_to_screen(window: &tauri::WebviewWindow) {
    let monitor = match window.current_monitor() {
        Ok(Some(monitor)) => Some(monitor),
        _ => window.primary_monitor().ok().flatten(),
    };
    if let Some(monitor) = monitor {
        let area = monitor.work_area().size.to_logical(monitor.scale_factor());
        if let Err(e) = window.set_zoom(zoom_for(area)) {
            eprintln!("osnotepad: could not scale the page: {e}");
        }
    }
}

/// The page zoom for a screen's free area in logical pixels: 1.0 from about
/// 1600×900 up, then down in steps of 0.05 to 0.8 (a 1366×768 screen).
fn zoom_for(area: tauri::LogicalSize<f64>) -> f64 {
    let fit = (area.width / 1600.0).min(area.height / 900.0);
    // The small allowance keeps 0.9 from being read as 0.8999….
    ((fit * 20.0 + 1e-9).floor() / 20.0).clamp(0.8, 1.0)
}

/// The window may show its bundled pages and the backend on our port.
fn allowed_url(url: &Url, port: u16) -> bool {
    match url.scheme() {
        "tauri" => true,
        "http" if url.host_str() == Some("tauri.localhost") => true,
        "http" => port != 0 && url.host_str() == Some("127.0.0.1") && url.port() == Some(port),
        _ => false,
    }
}

fn start_backend(app: &AppHandle, shell: &Arc<Shell>) {
    let app = app.clone();
    let shell = shell.clone();
    thread::Builder::new()
        .name("backend-watch".into())
        .spawn(move || keep_running(&app, &shell))
        .expect("cannot start the watcher thread");
}

/// Starts the backend, and starts it again when it stops by itself (restart.rs).
/// Ends when the window is closed, or with an error message.
fn keep_running(app: &AppHandle, shell: &Arc<Shell>) {
    let mut restarts = Restarts::default();
    let mut token = launch_token();
    let mut port = 0;
    // How the backend before this one ended.
    let mut before = None;

    while let Some(end) = run_backend(app, shell, &token, port, before.as_deref()) {
        eprintln!("osnotepad: the backend stopped ({})", end.how);
        let Some(next) = restarts.next(SystemTime::now(), end.port) else {
            fail(
                app,
                shell,
                format!(
                    "The OSNotepad backend stopped unexpectedly ({}).\n\nPlease start OSNotepad again. Notes that were saved are safe.",
                    end.how
                ),
            );
            return;
        };
        port = next;
        if port == 0 {
            // The page may have sent its cookie to whoever has its port now. With
            // a new token, that cookie is worth nothing to the new backend.
            token = launch_token();
        }
        before = Some(end.how);
    }
}

/// How a backend ended by itself.
struct End {
    how: String,
    /// The port it had, if it was ever ready.
    port: Option<u16>,
}

/// Runs one backend until it ends. Returns `None` when there is nothing more to do:
/// the window is closing, or an error is shown.
fn run_backend(
    app: &AppHandle,
    shell: &Arc<Shell>,
    token: &str,
    port: u16,
    before: Option<&str>,
) -> Option<End> {
    let (link, ready) = match open_link(app, shell, token) {
        Ok(opened) => opened,
        Err(error) => {
            fail(app, shell, could_not_start(&error.to_string()));
            return None;
        }
    };
    if !launch(app, shell, &link, token, port) {
        return None;
    }

    let started = Instant::now();
    let mut ready_port = None;
    loop {
        // Only its first "ready" counts.
        if let Ok(port) = ready.recv_timeout(Duration::from_millis(250)) {
            if ready_port.is_none() {
                ready_port = Some(port);
                on_ready(app, shell, &link, port, token, before);
            }
        }

        if shell.stopping.load(Ordering::SeqCst) {
            return None;
        }

        let ended = shell
            .backend
            .lock()
            .unwrap()
            .as_mut()
            .and_then(Backend::ended);

        if let Some(how) = ended {
            *shell.link.lock().unwrap() = None;
            if ready_port.is_none() {
                close_link(&link);
            }
            return Some(End {
                how,
                port: ready_port,
            });
        }

        if ready_port.is_none() && started.elapsed() > STARTUP_TIMEOUT {
            fail(
                app,
                shell,
                format!(
                    "The OSNotepad backend did not start within {} seconds.\n\nPlease start OSNotepad again.",
                    STARTUP_TIMEOUT.as_secs()
                ),
            );
            return None;
        }
    }
}

/// Opens a channel for one backend: ElixirKit's accepts only one connection in its
/// life. The receiver gets the backend's port when it is ready.
fn open_link(
    app: &AppHandle,
    shell: &Arc<Shell>,
    token: &str,
) -> io::Result<(PubSub, mpsc::Receiver<u16>)> {
    let link = PubSub::listen("tcp://127.0.0.1:0")?;
    let (sender, receiver) = mpsc::channel();
    // Our own backend is at the other end of this channel.
    let proved = Arc::new(AtomicBool::new(false));

    #[cfg(windows)]
    {
        let answers = link.clone();
        listen(&link, "files", &proved, move |payload| {
            on_files(&answers, payload)
        });
    }
    let (app, shell) = (app.clone(), shell.clone());
    listen(&link, "update", &proved, move |payload| {
        update::start(&app, &shell, payload)
    });

    let token = token.to_owned();
    link.subscribe("ready", move |payload| {
        if let Some(port) = proved_port(payload, &token) {
            proved.store(true, Ordering::SeqCst);
            let _ = sender.send(port);
        }
    });
    Ok((link, receiver))
}

/// Listens to a topic once the backend has `proved` that it is ours.
fn listen(
    link: &PubSub,
    topic: &'static str,
    proved: &Arc<AtomicBool>,
    act: impl Fn(&[u8]) + Send + 'static,
) {
    let proved = proved.clone();
    link.subscribe(topic, move |payload| {
        if proved.load(Ordering::SeqCst) {
            act(payload);
        } else {
            eprintln!("osnotepad: ignored a \"{topic}\" message before \"ready\"");
        }
    });
}

/// Ends a channel that its backend never used: it would wait for a connection for
/// as long as the window is open.
fn close_link(link: &PubSub) {
    let url = link.url();
    if let Some(Ok(address)) = url.strip_prefix("tcp://").map(str::parse) {
        let _ = TcpStream::connect_timeout(&address, Duration::from_secs(1));
    }
}

/// The port in a "ready" message. Only believed when it also carries our launch
/// token: another local program could have reached our channel first, and must not
/// be able to point the window at its own server.
fn proved_port(payload: &[u8], token: &str) -> Option<u16> {
    let Ok(ready) = serde_json::from_slice::<Ready>(payload) else {
        eprintln!("osnotepad: ignored a malformed \"ready\" message");
        return None;
    };
    if ready.port == 0 || !same_secret(ready.token.as_bytes(), token.as_bytes()) {
        eprintln!("osnotepad: ignored a \"ready\" message without our launch token");
        return None;
    }
    Some(ready.port)
}

/// Starts the backend. Returns false when it did not start, or when the window was
/// closed while it was starting.
fn launch(app: &AppHandle, shell: &Shell, link: &PubSub, token: &str, port: u16) -> bool {
    match Backend::start(app, link.url(), token, port) {
        Ok(backend) => {
            let mut guard = shell.backend.lock().unwrap();
            // Looked at while `backend` is locked, so either `stop_backend` finds
            // the backend there, or it is ended here.
            if shell.stopping.load(Ordering::SeqCst) {
                backend.kill();
                return false;
            }
            *guard = Some(backend);
            true
        }
        Err(error) => {
            fail(app, shell, could_not_start(&error));
            false
        }
    }
}

fn could_not_start(error: &str) -> String {
    format!("The OSNotepad backend could not be started.\n\n{error}")
}

/// The backend needs a file or folder of the person at the window.
#[cfg(windows)]
fn on_files(link: &PubSub, payload: &[u8]) {
    // The answer goes to the backend that asked, not to one started after it.
    let (link, payload) = (link.clone(), payload.to_vec());
    // On its own thread: copying a backup takes a while, and other messages must
    // not wait for it.
    thread::spawn(move || match files::answer(&payload) {
        Some(answer) => {
            let _ = link.broadcast("files-done", &answer);
        }
        None => eprintln!("osnotepad: ignored a malformed \"files\" message"),
    });
}

/// Our backend listens on `port`: shows its page. After a restart (`before` says how
/// the last backend ended) an open page on the same port is left alone. It connects
/// again by itself, and text that was not saved yet is still in it.
fn on_ready(
    app: &AppHandle,
    shell: &Shell,
    link: &PubSub,
    port: u16,
    token: &str,
    before: Option<&str>,
) {
    let last_port = shell.port.swap(port, Ordering::SeqCst);
    let same_port = last_port == port;
    *shell.link.lock().unwrap() = Some(link.clone());

    if let Some(how) = before {
        let _ = link.broadcast("restarted", format!("restarted {how}").as_bytes());
    }
    if last_port == 0 {
        let _ = match &shell.opened {
            Opened::ByPerson => Ok(()),
            Opened::AfterCrash(_) => link.broadcast("reopened", b"reopened"),
            Opened::AfterFailedUpdate(word) => {
                link.broadcast(update::STATE, format!("failed {word}").as_bytes())
            }
        };
    }

    let Some(window) = app.get_webview_window(WINDOW) else {
        return;
    };
    if same_port && closing::page_is_open(&window) {
        return;
    }
    let url = format!("http://127.0.0.1:{port}/desktop/auth?t={token}");
    if let Err(error) = window.navigate(url.parse().expect("valid URL")) {
        eprintln!("osnotepad: could not open the app page: {error}");
    }
}

/// Shows an error and closes the app. Never called on the main thread with a
/// blocking dialog: the dialog runs on its own thread.
fn fail(app: &AppHandle, shell: &Shell, message: String) {
    eprintln!("osnotepad: {}", message.replace("\n\n", " "));
    if shell.stopping.swap(true, Ordering::SeqCst) {
        return;
    }
    kill_backend(shell);

    let app = app.clone();
    thread::spawn(move || {
        app.dialog()
            .message(message)
            .title("OSNotepad")
            .kind(MessageDialogKind::Error)
            .blocking_show();
        app.exit(1);
    });
}

/// Asks the backend to stop, then waits; kills it only if it does not.
fn stop_backend(shell: &Shell) {
    shell.stopping.store(true, Ordering::SeqCst);

    let link = shell.link.lock().unwrap().clone();
    if let Some(link) = link {
        let _ = link.broadcast("shutdown", b"shutdown");
    }

    let deadline = Instant::now() + SHUTDOWN_GRACE;
    while Instant::now() < deadline {
        let mut guard = shell.backend.lock().unwrap();
        if guard
            .as_mut()
            .is_none_or(|backend| backend.ended().is_some())
        {
            *guard = None;
            return;
        }
        drop(guard);
        thread::sleep(Duration::from_millis(100));
    }

    kill_backend(shell);
}

fn kill_backend(shell: &Shell) {
    if let Some(backend) = shell.backend.lock().unwrap().take() {
        backend.kill();
    }
}

/// 32 random bytes from the OS, as 64 lowercase hex characters.
fn launch_token() -> String {
    let mut bytes = [0u8; 32];
    getrandom::fill(&mut bytes).expect("the OS random number generator failed");
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

/// Compares two secrets in time that does not depend on where they differ.
fn same_secret(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0u8, |acc, (x, y)| acc | (x ^ y)) == 0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn launch_token_is_64_hex_characters_and_random() {
        let a = launch_token();
        assert_eq!(a.len(), 64);
        assert!(a
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()));
        assert_ne!(a, launch_token());
    }

    #[test]
    fn a_backend_is_believed_only_with_our_token() {
        let port = |text: &str| proved_port(text.as_bytes(), "secret");
        assert_eq!(port(r#"{"port":4100,"token":"secret"}"#), Some(4100));
        assert_eq!(port(r#"{"port":4100,"token":"other"}"#), None);
        assert_eq!(port(r#"{"port":4100}"#), None);
        assert_eq!(port(r#"{"port":0,"token":"secret"}"#), None);
        assert_eq!(port("ready"), None);
    }

    #[test]
    fn a_channel_that_was_never_used_can_be_closed() {
        let link = PubSub::listen("tcp://127.0.0.1:0").unwrap();
        close_link(&link);
        // Waits only until the channel has seen it.
        assert!(
            link.broadcast("shutdown", b"shutdown").is_err() || {
                link.wait();
                link.broadcast("shutdown", b"shutdown").is_err()
            }
        );
    }

    #[test]
    fn secrets_compare_by_content() {
        assert!(same_secret(b"abc", b"abc"));
        assert!(!same_secret(b"abc", b"abd"));
        assert!(!same_secret(b"abc", b"abcd"));
    }

    #[test]
    fn page_zooms_out_on_small_screens() {
        let zoom = |w: f64, h: f64| zoom_for(tauri::LogicalSize::new(w, h));
        assert_eq!(zoom(2560.0, 1400.0), 1.0);
        assert_eq!(zoom(1920.0, 1040.0), 1.0);
        assert_eq!(zoom(1600.0, 900.0), 1.0);
        // 1920×1080 at 125 % with a 36 px panel.
        assert_eq!(zoom(1536.0, 828.0), 0.9);
        assert_eq!(zoom(1440.0, 870.0), 0.9);
        assert_eq!(zoom(1366.0, 740.0), 0.8);
        assert_eq!(zoom(1024.0, 600.0), 0.8);
    }

    #[test]
    fn window_stays_on_its_own_pages() {
        let url = |s: &str| Url::parse(s).unwrap();
        assert!(allowed_url(&url("tauri://localhost/index.html"), 0));
        assert!(!allowed_url(&url("http://127.0.0.1:4100/"), 0));
        assert!(allowed_url(&url("http://127.0.0.1:4100/notes"), 4100));
        assert!(!allowed_url(&url("http://127.0.0.1:4101/"), 4100));
        assert!(!allowed_url(&url("http://localhost:4100/"), 4100));
        assert!(!allowed_url(&url("https://example.com/"), 4100));
        assert!(!allowed_url(&url("file:///etc/passwd"), 4100));
    }
}
