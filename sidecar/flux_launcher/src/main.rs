//! FluxNet Windows tray launcher (Tier 2).
//!
//! Double-clicking this exe starts the FluxNet station (the BEAM release) hidden
//! and parks a flux-capacitor icon in the notification area. Right-click for a
//! menu: open the web console, start/stop the station, or quit the launcher.
//! It is the FluxNet analog of double-clicking FLEXCTL — no service, no console
//! window, no admin rights.
//!
//! A station that ends with an error (a mistake in `station.toml`, a port in
//! use) is reported in a message box, and so, as a warning, is what a running
//! station has to do without, see [`report`]. "Edit station.toml" (menu,
//! and `flux_launcher.exe --edit-config` for the Start Menu shortcut) asks for
//! administrator rights if the file can only be saved with them.
//!
//! In a distribution bundle this exe sits beside `start.bat`/`stop.bat` and the
//! `fluxnet\` release (see `dist/README.md`); it drives the station through those
//! wrappers so the co-located `station.toml` is picked up. "Quit Launcher" only
//! removes the tray icon; the station keeps running (service-like). "Stop
//! Station" actually stops it.

#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(any(windows, test))]
mod report;
#[cfg(any(windows, test))]
mod station;

#[cfg(not(windows))]
fn main() {
    eprintln!("flux_launcher is the FluxNet Windows tray launcher; build it on Windows.");
}

#[cfg(windows)]
fn main() {
    unsafe { win::run() }
}

#[cfg(windows)]
mod win {
    use std::ffi::{OsStr, OsString};
    use std::os::windows::ffi::{OsStrExt, OsStringExt};
    use std::path::{Path, PathBuf};
    use std::process::{Child, Command};
    use std::ptr;
    use std::time::{Duration, SystemTime};

    use crate::report;
    use crate::station::{self, Service, Start};

    use windows_sys::Win32::Foundation::{
        GetLastError, ERROR_ALREADY_EXISTS, HWND, LPARAM, LRESULT, POINT, WPARAM,
    };
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::System::Registry::{
        RegGetValueW, HKEY_LOCAL_MACHINE, RRF_RT_REG_DWORD, RRF_RT_REG_SZ,
    };
    use windows_sys::Win32::System::Services::{
        CloseServiceHandle, OpenSCManagerW, OpenServiceW, QueryServiceStatus, SC_MANAGER_CONNECT,
        SERVICE_AUTO_START, SERVICE_QUERY_STATUS, SERVICE_STATUS, SERVICE_STOPPED,
    };
    use windows_sys::Win32::System::SystemInformation::GetSystemDirectoryW;
    use windows_sys::Win32::System::Threading::CreateMutexW;
    use windows_sys::Win32::UI::Shell::{ShellExecuteW, Shell_NotifyIconW, NOTIFYICONDATAW};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
        DispatchMessageW, GetCursorPos, GetMessageW, LoadImageW, MessageBoxW, PostQuitMessage,
        RegisterClassW, SetForegroundWindow, TrackPopupMenu, TranslateMessage, IDYES,
        MB_DEFBUTTON2, MB_ICONERROR, MB_ICONINFORMATION, MB_ICONQUESTION, MB_ICONWARNING, MB_OK,
        MB_SETFOREGROUND, MB_TOPMOST, MB_YESNO, MSG, WNDCLASSW,
    };

    // ---- constants (windows-sys exposes these as plain integer aliases) --------
    const WM_APP: u32 = 0x8000;
    const WM_TRAYICON: u32 = WM_APP + 1;
    const WM_DESTROY: u32 = 0x0002;
    const WM_RBUTTONUP: u32 = 0x0205;
    const WM_LBUTTONDBLCLK: u32 = 0x0203;
    const WM_CONTEXTMENU: u32 = 0x007B;

    const NIM_ADD: u32 = 0x0000;
    const NIM_DELETE: u32 = 0x0002;
    const NIF_MESSAGE: u32 = 0x0001;
    const NIF_ICON: u32 = 0x0002;
    const NIF_TIP: u32 = 0x0004;

    const IMAGE_ICON: u32 = 1;
    const LR_DEFAULTSIZE: u32 = 0x0000_0040;
    const LR_SHARED: u32 = 0x0000_8000;

    const MF_STRING: u32 = 0x0000;
    const MF_SEPARATOR: u32 = 0x0800;
    const TPM_RIGHTBUTTON: u32 = 0x0002;
    const TPM_NONOTIFY: u32 = 0x0080;
    const TPM_RETURNCMD: u32 = 0x0100;
    const SW_SHOWNORMAL: i32 = 1;

    const HWND_MESSAGE: HWND = -3isize as HWND; // message-only window parent
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;

    const ID_TRAY: u32 = 1;
    const IDM_OPEN: usize = 0x101;
    const IDM_START: usize = 0x102;
    const IDM_STOP: usize = 0x103;
    const IDM_QUIT: usize = 0x104;
    const IDM_EDIT: usize = 0x105;

    /// UTF-16, NUL-terminated — Win32 `PCWSTR` input.
    fn w(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    fn w_os(s: &OsStr) -> Vec<u16> {
        s.encode_wide().chain(std::iter::once(0)).collect()
    }

    /// `C:\Windows\System32`, as Windows says it (not as the environment does).
    fn system_dir() -> Option<PathBuf> {
        let mut buf = [0u16; 260];
        let n = unsafe { GetSystemDirectoryW(buf.as_mut_ptr(), buf.len() as u32) } as usize;
        (n > 0 && n < buf.len()).then(|| PathBuf::from(OsString::from_wide(&buf[..n])))
    }

    pub unsafe fn run() {
        // The Start Menu's "Edit station.toml": no tray icon, no station.
        if std::env::args().any(|a| a == "--edit-config") {
            edit_config();
            return;
        }

        // Single instance. A second launcher would spawn a second hidden BEAM that
        // fights the first over the web port (8080) and the FlexNet kernel mutex —
        // which is exactly how you end up with several running in parallel. If one is
        // already up, bow out quietly (its tray icon is already there). The handle is
        // held for the process lifetime (never closed) to keep the mutex alive; the
        // name is session-scoped because a normal user cannot create Global\ objects.
        let _singleton = CreateMutexW(ptr::null(), 0, w("FluxNet Launcher Singleton").as_ptr());
        if GetLastError() == ERROR_ALREADY_EXISTS {
            return;
        }

        let hinstance = GetModuleHandleW(ptr::null());

        let class_name = w("FluxLauncherWnd");
        let mut wc: WNDCLASSW = std::mem::zeroed();
        wc.lpfnWndProc = Some(wndproc);
        wc.hInstance = hinstance;
        wc.lpszClassName = class_name.as_ptr();
        RegisterClassW(&wc);

        // Hidden message-only window: no taskbar/alt-tab presence, just a WndProc.
        let hwnd = CreateWindowExW(
            0,
            class_name.as_ptr(),
            w("FluxNet Launcher").as_ptr(),
            0,
            0,
            0,
            0,
            0,
            HWND_MESSAGE,
            ptr::null_mut(),
            hinstance,
            ptr::null(),
        );

        // Icon embedded by build.rs as resource id 1 (LoadImage keeps it shared).
        let hicon = LoadImageW(
            hinstance,
            // MAKEINTRESOURCE(1): a resource-*id* passed where a name pointer goes —
            // the low word IS the id, not an address. (Not a dangling pointer.)
            ptr::without_provenance::<u16>(1),
            IMAGE_ICON,
            0,
            0,
            LR_DEFAULTSIZE | LR_SHARED,
        );

        add_tray(hwnd, hicon);

        // Double-clicking the exe should get you a running station.
        start_unless_service(false);

        let mut msg: MSG = std::mem::zeroed();
        while GetMessageW(&mut msg, ptr::null_mut(), 0, 0) > 0 {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }

    unsafe extern "system" fn wndproc(
        hwnd: HWND,
        msg: u32,
        wparam: WPARAM,
        lparam: LPARAM,
    ) -> LRESULT {
        match msg {
            WM_TRAYICON => {
                match (lparam as u32) & 0xFFFF {
                    WM_LBUTTONDBLCLK => open_console(),
                    WM_RBUTTONUP | WM_CONTEXTMENU => show_menu(hwnd),
                    _ => {}
                }
                0
            }
            WM_DESTROY => {
                remove_tray(hwnd);
                PostQuitMessage(0);
                0
            }
            _ => DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }

    unsafe fn show_menu(hwnd: HWND) {
        let menu = CreatePopupMenu();
        AppendMenuW(menu, MF_STRING, IDM_OPEN, w("Open Console…").as_ptr());
        AppendMenuW(menu, MF_SEPARATOR, 0, ptr::null());
        AppendMenuW(menu, MF_STRING, IDM_START, w("Start Station").as_ptr());
        AppendMenuW(menu, MF_STRING, IDM_STOP, w("Stop Station").as_ptr());
        AppendMenuW(menu, MF_SEPARATOR, 0, ptr::null());
        AppendMenuW(menu, MF_STRING, IDM_EDIT, w("Edit station.toml").as_ptr());
        AppendMenuW(menu, MF_SEPARATOR, 0, ptr::null());
        AppendMenuW(menu, MF_STRING, IDM_QUIT, w("Quit Launcher").as_ptr());

        // A popup from a tray icon needs the owner foregrounded, or it won't dismiss.
        let mut pt = POINT { x: 0, y: 0 };
        GetCursorPos(&mut pt);
        SetForegroundWindow(hwnd);

        let cmd = TrackPopupMenu(
            menu,
            TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY,
            pt.x,
            pt.y,
            0,
            hwnd,
            ptr::null(),
        );
        DestroyMenu(menu);

        match cmd as usize {
            IDM_OPEN => open_console(),
            IDM_START => start_unless_service(true),
            IDM_STOP => {
                run_release("stop");
            }
            IDM_EDIT => edit_config(),
            IDM_QUIT => {
                DestroyWindow(hwnd);
            }
            _ => {}
        }
    }

    unsafe fn add_tray(hwnd: HWND, hicon: *mut core::ffi::c_void) {
        let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
        nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
        nid.hWnd = hwnd;
        nid.uID = ID_TRAY;
        nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
        nid.uCallbackMessage = WM_TRAYICON;
        nid.hIcon = hicon;
        let tip = w("FluxNet");
        let n = tip.len().min(nid.szTip.len());
        nid.szTip[..n].copy_from_slice(&tip[..n]);
        Shell_NotifyIconW(NIM_ADD, &nid);
    }

    unsafe fn remove_tray(hwnd: HWND) {
        let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
        nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
        nid.hWnd = hwnd;
        nid.uID = ID_TRAY;
        Shell_NotifyIconW(NIM_DELETE, &nid);
    }

    unsafe fn open_console() {
        let op = w("open");
        let url = w(&format!("http://localhost:{}", console_port()));
        ShellExecuteW(
            ptr::null_mut(),
            op.as_ptr(),
            url.as_ptr(),
            ptr::null(),
            ptr::null(),
            SW_SHOWNORMAL,
        );
    }

    fn console_port() -> u16 {
        station::console_port(std::env::var("FLUX_WEB_PORT").ok().as_deref())
    }

    /// The station config `start.bat` uses: `FLUXNET_CONFIG`, else the one
    /// next to this program.
    fn config_path() -> Option<PathBuf> {
        match std::env::var_os("FLUXNET_CONFIG") {
            Some(p) => Some(PathBuf::from(p)),
            None => Some(exe_dir()?.join("station.toml")),
        }
    }

    /// Open the config in Notepad. Under `C:\\Program Files` saving needs
    /// administrator rights: ask for them then, else Notepad offers only
    /// "Save as".
    unsafe fn edit_config() {
        let Some(config) = config_path() else { return };
        // opening for append changes nothing
        let writable = std::fs::OpenOptions::new()
            .append(true)
            .open(&config)
            .is_ok();
        // Notepad from Windows' own folder, and started there: a bare name is
        // looked for in the current folder too, and what is found would get the
        // administrator rights.
        let Some(system) = system_dir() else {
            show_error("FluxNet: Windows did not name its system folder.");
            return;
        };
        let verb = w(if writable { "open" } else { "runas" });
        let file = w_os(system.join("notepad.exe").as_os_str());
        let args = w(&format!("\"{}\"", config.display()));
        let folder = w_os(system.as_os_str());
        ShellExecuteW(
            ptr::null_mut(),
            verb.as_ptr(),
            file.as_ptr(),
            args.as_ptr(),
            folder.as_ptr(),
            SW_SHOWNORMAL,
        );
    }

    /// Start a station, unless the Windows service is it already or will be:
    /// both take the same ports, and the one that comes second does not start.
    /// `from_menu`: the user chose "Start Station" and expects an answer.
    fn start_unless_service(from_menu: bool) {
        match station::tray_start(service()) {
            Start::Now => start_station(),
            Start::ServiceRuns => {
                if from_menu {
                    message(
                        "FluxNet is running as a Windows service already.",
                        MB_OK | MB_ICONINFORMATION,
                    );
                }
            }
            Start::Ask => {
                let answer = message(
                    "FluxNet is installed as a Windows service, which starts by itself, \
                     a few minutes after Windows.\n\n\
                     A station started here takes the same ports, and the service could \
                     then not start.\n\n\
                     Start a station here anyway?",
                    MB_YESNO | MB_DEFBUTTON2 | MB_ICONQUESTION,
                );
                if answer == IDYES {
                    start_station();
                }
            }
        }
    }

    /// The service the installer registers through erlsrv, if it is there.
    fn service() -> Option<Service> {
        // erlsrv notes the name Windows knows its service by, a generated one
        let mut name = [0u16; 256];
        let mut size = std::mem::size_of_val(&name) as u32;
        let key = w("SOFTWARE\\Ericsson\\Erlang\\ErlSrv\\1.1\\fluxnet_fluxnet");
        let value = w("InternalServiceName");
        // SAFETY: NUL-terminated names, and a buffer of the size given.
        let found = unsafe {
            RegGetValueW(
                HKEY_LOCAL_MACHINE,
                key.as_ptr(),
                value.as_ptr(),
                RRF_RT_REG_SZ,
                ptr::null_mut(),
                name.as_mut_ptr().cast(),
                &mut size,
            )
        };
        if found != 0 {
            return None;
        }
        // SAFETY: the name is NUL-terminated (RegGetValueW sees to that), and
        // both handles are closed again.
        let running = unsafe {
            let manager = OpenSCManagerW(ptr::null(), ptr::null(), SC_MANAGER_CONNECT);
            if manager.is_null() {
                return None;
            }
            let handle = OpenServiceW(manager, name.as_ptr(), SERVICE_QUERY_STATUS);
            CloseServiceHandle(manager);
            if handle.is_null() {
                return None;
            }
            let mut status: SERVICE_STATUS = std::mem::zeroed();
            let asked = QueryServiceStatus(handle, &mut status);
            CloseServiceHandle(handle);
            asked != 0 && status.dwCurrentState != SERVICE_STOPPED
        };
        let auto = service_start_type(&name) == Some(SERVICE_AUTO_START);
        Some(Service { auto, running })
    }

    /// `name` NUL-terminated.
    fn service_start_type(name: &[u16]) -> Option<u32> {
        let mut key: Vec<u16> = "SYSTEM\\CurrentControlSet\\Services\\"
            .encode_utf16()
            .collect();
        let end = name.iter().position(|&c| c == 0)?;
        key.extend_from_slice(&name[..end]);
        key.push(0);
        let value = w("Start");
        let mut start = 0u32;
        let mut size = std::mem::size_of::<u32>() as u32;
        // SAFETY: NUL-terminated names, and a DWORD of the size given.
        let found = unsafe {
            RegGetValueW(
                HKEY_LOCAL_MACHINE,
                key.as_ptr(),
                value.as_ptr(),
                RRF_RT_REG_DWORD,
                ptr::null_mut(),
                (&mut start as *mut u32).cast(),
                &mut size,
            )
        };
        (found == 0).then_some(start)
    }

    /// Start the station and watch it: say what it warns of, and if it ends
    /// with an error.
    fn start_station() {
        let started = SystemTime::now();
        let Some(mut child) = run_release("start") else {
            show_error("FluxNet could not be started: cmd.exe did not run.");
            return;
        };
        std::thread::spawn(move || {
            let local = std::env::var_os("LOCALAPPDATA").map(PathBuf::from);
            let files = config_path()
                .map(|c| report::error_files(&c, local.as_deref()))
                .unwrap_or_default();
            // watches as long as the station runs; "Stop Station" ends it with 0
            let mut shown = None;
            let status = loop {
                match child.try_wait() {
                    Ok(Some(status)) => break status,
                    Ok(None) => {}
                    Err(_) => return,
                }
                // what it runs without, once
                let warning = report::fresh_warning(&files, started);
                if warning.is_some() && warning != shown {
                    shown = warning;
                    if let Some(text) = &shown {
                        show_warning(text);
                    }
                }
                std::thread::sleep(Duration::from_secs(2));
            };
            if status.success() {
                return;
            }
            match report::fresh_error(&files, started) {
                Some(text) => show_error(&text),
                // no reason on file and the console answers: a station runs
                // already (the service), and this one only could not join it
                None if console_answers() => {}
                None => {
                    let dir = exe_dir().unwrap_or_default();
                    show_error(&format!(
                        "FluxNet stopped with an error ({status}).\n\n\
                         To see why, run start.bat in a command window in\n{}",
                        Path::display(&dir)
                    ));
                }
            }
        });
    }

    fn console_answers() -> bool {
        let console = std::net::SocketAddr::from(([127, 0, 0, 1], console_port()));
        std::net::TcpStream::connect_timeout(&console, Duration::from_secs(1)).is_ok()
    }

    fn show_error(text: &str) {
        message(text, MB_OK | MB_ICONERROR);
    }

    fn show_warning(text: &str) {
        message(text, MB_OK | MB_ICONWARNING);
    }

    /// A message box in front of everything; returns the button pressed.
    fn message(text: &str, style: u32) -> i32 {
        let (text, title) = (w(text), w("FluxNet"));
        unsafe {
            MessageBoxW(
                ptr::null_mut(),
                text.as_ptr(),
                title.as_ptr(),
                style | MB_SETFOREGROUND | MB_TOPMOST,
            )
        }
    }

    /// Drive the station, hidden. Prefers the bundle's own `start.bat`/`stop.bat`
    /// (they point FLUXNET_CONFIG at the co-located station.toml), so a plain
    /// double-click actually loads config. Falls back to the release's
    /// `fluxnet\bin\fluxnet.bat <cmd>` when those wrappers aren't present.
    fn run_release(cmd: &str) -> Option<Child> {
        use std::os::windows::process::CommandExt;
        let dir = exe_dir()?;
        let sibling = dir.join(format!("{cmd}.bat"));
        let mut c = Command::new(system_dir()?.join("cmd.exe"));
        c.arg("/C");
        if sibling.exists() {
            c.arg(&sibling);
        } else {
            c.arg(dir.join("fluxnet").join("bin").join("fluxnet.bat"))
                .arg(cmd);
        }
        c.creation_flags(CREATE_NO_WINDOW);
        c.spawn().ok()
    }

    fn exe_dir() -> Option<PathBuf> {
        Some(std::env::current_exe().ok()?.parent()?.to_path_buf())
    }
}
