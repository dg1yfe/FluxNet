//! FluxNet Windows tray launcher (Tier 2).
//!
//! Double-clicking this exe starts the FluxNet station (the BEAM release) hidden
//! and parks a flux-capacitor icon in the notification area. Right-click for a
//! menu: open the web console, start/stop the station, or quit the launcher.
//! It is the FluxNet analog of double-clicking FLEXCTL — no service, no console
//! window, no admin rights.
//!
//! In a distribution bundle this exe sits beside `start.bat`/`stop.bat` and the
//! `fluxnet\` release (see `dist/README.md`); it drives the station through those
//! wrappers so the co-located `station.toml` is picked up. "Quit Launcher" only
//! removes the tray icon; the station keeps running (service-like). "Stop
//! Station" actually stops it.

#![cfg_attr(windows, windows_subsystem = "windows")]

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
    use std::path::PathBuf;
    use std::process::Command;
    use std::ptr;

    use windows_sys::Win32::Foundation::{
        GetLastError, ERROR_ALREADY_EXISTS, HWND, LPARAM, LRESULT, POINT, WPARAM,
    };
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::System::Threading::CreateMutexW;
    use windows_sys::Win32::UI::Shell::{ShellExecuteW, Shell_NotifyIconW, NOTIFYICONDATAW};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DestroyWindow,
        DispatchMessageW, GetCursorPos, GetMessageW, LoadImageW, PostQuitMessage, RegisterClassW,
        SetForegroundWindow, TrackPopupMenu, TranslateMessage, MSG, WNDCLASSW,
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

    /// UTF-16, NUL-terminated — Win32 `PCWSTR` input.
    fn w(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    pub unsafe fn run() {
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
        run_release("start");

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
            IDM_START => run_release("start"),
            IDM_STOP => run_release("stop"),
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
        let url = w("http://localhost:8080");
        ShellExecuteW(
            ptr::null_mut(),
            op.as_ptr(),
            url.as_ptr(),
            ptr::null(),
            ptr::null(),
            SW_SHOWNORMAL,
        );
    }

    /// Drive the station, hidden. Prefers the bundle's own `start.bat`/`stop.bat`
    /// (they point FLUXNET_CONFIG at the co-located station.toml), so a plain
    /// double-click actually loads config. Falls back to the release's
    /// `fluxnet\bin\fluxnet.bat <cmd>` when those wrappers aren't present.
    fn run_release(cmd: &str) {
        use std::os::windows::process::CommandExt;
        let Some(dir) = exe_dir() else { return };
        let sibling = dir.join(format!("{cmd}.bat"));
        let mut c = Command::new("cmd");
        c.arg("/C");
        if sibling.exists() {
            c.arg(&sibling);
        } else {
            c.arg(dir.join("fluxnet").join("bin").join("fluxnet.bat"))
                .arg(cmd);
        }
        c.creation_flags(CREATE_NO_WINDOW);
        let _ = c.spawn();
    }

    fn exe_dir() -> Option<PathBuf> {
        Some(std::env::current_exe().ok()?.parent()?.to_path_buf())
    }
}
