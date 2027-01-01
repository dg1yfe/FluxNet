//! `flux_flexapi` — the FlexNet API compatibility shim server.
//!
//! At runtime this is **Windows-only**: it creates the `FlexNet API RAM` mailbox
//! and the `FlexNet API Request`/`Reply`/`Mutex` + `FlexNet Controller` objects
//! under the exact names the unmodified `Flxapi32.dll` opens, and services the
//! command RPC by driving the FluxNet core.
//!
//! The shim is meant to run as a **supervised Erlang Port** spawned by the
//! FluxNet station: it talks to the core over **stdin/stdout** (`packet: 4`
//! framing). Actions go out on stdout; the core's pushes come in on stdin and
//! keep a local state mirror fresh, so client reads never cross the pipe. The
//! crate still builds and unit-tests on every platform — the Win32 transport is
//! behind `cfg(windows)`; the bridge and gateway core are tested cross-platform.

#[cfg(windows)]
fn main() {
    use flux_flexapi::{run_reader_then, BridgedCore, SharedState, WriterActions};
    use std::sync::{Arc, Mutex};

    // Create the named objects up front so the reader thread can hold the Trace
    // Data signaler + the axroute region writer.
    let (server, trace, routes, kernel_events, device_state) = match windows_server::setup() {
        Ok(v) => v,
        Err(e) => {
            eprintln!("flux_flexapi: fatal: {e}");
            std::process::exit(flux_flexapi::setup_exit_code(&e));
        }
    };

    // Shared mirror: the reader thread folds core pushes in; the server reads out.
    let state: SharedState = Arc::new(Mutex::new(Default::default()));
    // some replies differ by profile (ch_state's mask)
    state.lock().unwrap().legacy = std::env::var("FLUX_FLEXAPI_PROFILE").as_deref() == Ok("legacy");
    // [flexapi] identical_strings: the original's version/ident texts
    state.lock().unwrap().original_strings =
        std::env::var("FLUX_FLEXAPI_STRINGS").as_deref() == Ok("original");
    let reader_state = state.clone();
    std::thread::spawn(move || {
        let notify = windows_server::WinNotify {
            trace,
            routes,
            events: kernel_events,
        };
        // stdin EOF = the station closed the Port (or the BEAM died). The main
        // thread is parked in `serve()` and would never notice, so end the
        // process here. Windows closes our handles and releases the named
        // objects, so a later station start can create them afresh.
        run_reader_then(std::io::stdin(), reader_state, &notify, || {
            eprintln!("flux_flexapi: core closed the port (stdin EOF); exiting");
            std::process::exit(0);
        });
    });

    let actions = Arc::new(WriterActions::new(std::io::stdout()));
    let mut core = BridgedCore::new(actions, state);
    core.device_state = Some(Box::new(move || device_state.signal()));
    windows_server::serve(server, &mut core);
}

#[cfg(not(windows))]
fn main() {
    eprintln!(
        "flux_flexapi is the Windows FlexNet-API compatibility shim; its named-object \
         server runs only on Windows.\nThe gateway core and bridge client are unit-tested \
         cross-platform — running a dispatcher dry-run against the mock core:"
    );
    let mut core = flux_flexapi::MockCore::default();
    let r = flux_flexapi::dispatch(flux_flexapi::protocol::cmd::AX_INIT, &[], &mut core);
    eprintln!("  ax_init -> status {} (ok={})", r.status, core.initialized);
}

/// The NT-family named-object server. Only compiled on Windows.
///
/// Written to the interface contract the original clients use (the object
/// names, the mailbox layout, the event protocol) and type-checked for Windows via `cargo check --target x86_64-pc-windows-gnu`;
/// a live-Windows run + a Windows-CI build step are the remaining validation.
#[cfg(windows)]
mod windows_server {
    use flux_flexapi::{serve_request, CoreClient, MailboxView, MAILBOX_SIZE};
    use std::ffi::{c_void, CString};
    use std::io::{Error, Result};
    use windows_sys::core::PCSTR;
    use windows_sys::Win32::Foundation::{HANDLE, INVALID_HANDLE_VALUE, WAIT_TIMEOUT};
    use windows_sys::Win32::Security::{
        InitializeSecurityDescriptor, SetSecurityDescriptorDacl, SECURITY_ATTRIBUTES,
        SECURITY_DESCRIPTOR,
    };
    use windows_sys::Win32::System::Memory::{
        CreateFileMappingA, MapViewOfFile, FILE_MAP_ALL_ACCESS, PAGE_READWRITE,
    };
    use windows_sys::Win32::System::RemoteDesktop::ProcessIdToSessionId;
    use windows_sys::Win32::System::Threading::{
        CreateEventA, CreateMutexA, GetCurrentProcessId, PulseEvent, ReleaseMutex, SetEvent,
        WaitForSingleObject, INFINITE,
    };

    /// Does this process run in an interactive user session (not session 0,
    /// where services run)? Then Paxon in that session can open bare names.
    fn in_user_session() -> bool {
        let mut sid: u32 = 0;
        unsafe { ProcessIdToSessionId(GetCurrentProcessId(), &mut sid) != 0 && sid != 0 }
    }

    /// Pulse an event and, if there is one, its bare-name copy.
    unsafe fn pulse_both(h: HANDLE, bare: HANDLE) {
        PulseEvent(h);
        if !bare.is_null() {
            PulseEvent(bare);
        }
    }

    const SECURITY_DESCRIPTOR_REVISION: u32 = 1;

    /// Build a `SECURITY_ATTRIBUTES` with a **null DACL** — the objects become
    /// reachable across sessions and integrity levels (a SYSTEM service and the
    /// user's GUI both see them), matching how the FlexNet kernel creates them.
    /// `sd` must outlive every use of the returned attributes.
    unsafe fn null_dacl_sa(sd: &mut SECURITY_DESCRIPTOR) -> SECURITY_ATTRIBUTES {
        InitializeSecurityDescriptor(sd as *mut _ as *mut c_void, SECURITY_DESCRIPTOR_REVISION);
        SetSecurityDescriptorDacl(sd as *mut _ as *mut c_void, 1, std::ptr::null(), 0);
        SECURITY_ATTRIBUTES {
            nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: sd as *mut _ as *mut c_void,
            bInheritHandle: 0,
        }
    }

    /// Serve-loop handles (main thread only; not `Send`).
    pub struct Server {
        mailbox: *mut u8,
        req_evt: HANDLE,
        reply_evt: HANDLE,
    }

    /// A cross-thread signaler for the `…Trace Data` event. The 2002 kernel
    /// creates it manual-reset and `PulseEvent`s it after each monitored frame
    /// (as observed). Its only known waiter is
    /// Paxon (bare name, 200 ms timeout, it polls either way); flxtrace polls
    /// `l2_chk_monitor`/`l2_get_monitor` and opens no event. Thread-safe.
    /// `FlexNet Device State` (auto-reset): `l1_sp` sets it, so the one
    /// waiter (FLEXCTL's device thread) wakes even if it waits a little later.
    pub struct DeviceState(HANDLE);
    unsafe impl Send for DeviceState {}
    impl DeviceState {
        pub fn signal(&self) {
            unsafe { SetEvent(self.0) };
        }
    }

    pub struct TraceNotify(HANDLE, HANDLE);
    unsafe impl Send for TraceNotify {}
    impl TraceNotify {
        pub fn signal(&self) {
            unsafe { pulse_both(self.0, self.1) };
        }
    }

    /// The mapped axroute region + its lock mutex, so the reader thread can
    /// rewrite it from the mirror's routes when a `ROUTES` push arrives. The
    /// `FlexNet Route Change` event set after a rewrite is FluxNet's own: in the
    /// original that name is a *registered window message* that `axr_chk`
    /// broadcasts; no client waits
    /// on an event of that name, so the event is harmless and unused.
    pub struct RouteRegion {
        region: *mut u8,
        mutex: HANDLE,
        change_evt: HANDLE,
    }
    unsafe impl Send for RouteRegion {}
    impl RouteRegion {
        fn write(&self, state: &flux_flexapi::State) {
            let now = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs() as u32)
                .unwrap_or(0);
            unsafe {
                WaitForSingleObject(self.mutex, INFINITE);
                let region =
                    std::slice::from_raw_parts_mut(self.region, flux_flexapi::routes::REGION_SIZE);
                flux_flexapi::routes::write_region(
                    region,
                    state.routes(),
                    state.route_change(),
                    now,
                );
                SetEvent(self.change_evt);
                ReleaseMutex(self.mutex);
            }
        }
    }

    /// The kernel's manual-reset notification events (`bridge::events::ALL`
    /// order). `PulseEvent` is thread-safe; the handles live for the process.
    /// The second array holds the bare-name copies (null where there is none).
    pub struct KernelEvents([HANDLE; 6], [HANDLE; 6]);
    unsafe impl Send for KernelEvents {}
    impl KernelEvents {
        /// Pulse event `i` like the original kernel (`PulseEvent` on a
        /// manual-reset event releases the threads waiting right now), and its
        /// bare-name copy.
        fn pulse(&self, i: usize) {
            unsafe { pulse_both(self.0[i], self.1[i]) };
        }
    }

    /// The reader's platform hooks: signal Trace Data on monitor frames, rewrite
    /// the axroute region on route changes, pulse the kernel events.
    pub struct WinNotify {
        pub trace: TraceNotify,
        pub routes: RouteRegion,
        pub events: KernelEvents,
    }
    impl flux_flexapi::Notify for WinNotify {
        fn on_monitor(&self) {
            self.trace.signal();
        }
        fn on_routes(&self, state: &flux_flexapi::State) {
            self.routes.write(state);
        }
        fn on_qso_data(&self) {
            self.events.pulse(0);
        }
        fn on_qso_state(&self) {
            self.events.pulse(1);
        }
        fn on_channel_state(&self) {
            self.events.pulse(4);
        }
        fn on_unproto(&self) {
            self.events.pulse(3);
        }
        fn on_connect_request(&self) {
            self.events.pulse(2);
        }
    }

    /// Create all named objects (owning the presence singleton) and return the
    /// serve handles + a Trace-Data signaler.
    ///
    /// The name profile selects which FlexNet userland to present. **NT** (default)
    /// uses `Global\`-prefixed names and owns the `Global\FlexNet Kernel` singleton
    /// so an unmodified FLEXCTL's `krnl()` sees "kernel already running" and runs as
    /// a client instead of self-hosting one (`CreateMutexA` answering
    /// `ERROR_ALREADY_EXISTS`). **legacy**
    /// (`FLUX_FLEXAPI_PROFILE=legacy`) uses the bare 2000-build names.
    pub fn setup() -> Result<(Server, TraceNotify, RouteRegion, KernelEvents, DeviceState)> {
        let legacy = std::env::var("FLUX_FLEXAPI_PROFILE").as_deref() == Ok("legacy");
        let prefix = if legacy { "" } else { "Global\\" };
        let mk = |name: &str| CString::new(format!("{prefix}{name}")).unwrap();

        // The presence/singleton differs by NAME across userlands (NT: the
        // `Global\FlexNet Kernel` singleton; legacy: `FlexNet-Controller`); the
        // rest just gain the `Global\` prefix on NT.
        use flux_flexapi::names;
        let cs = |s: String| CString::new(s).unwrap();
        let name_presence = cs(names::presence(legacy));
        let name_ram = mk("FlexNet API RAM");
        let name_request = mk("FlexNet API Request");
        let name_reply = mk("FlexNet API Reply");
        // The client-side mailbox lock. Clients CreateMutexA it (create-or-open);
        // creating it here as well puts it in OUR namespace with a null DACL, so a
        // client in another session only ever *opens* it (no Global\ creation on
        // the client side). See README "Object names and sessions". The 2000
        // client names it `FlexNet API Mutex`, the 2002 client `Global\FlexNet API
        // Lock`; the NT profile creates both (the second for clients that follow
        // the earlier contract).
        let api_lock_names: Vec<CString> = names::api_locks(legacy).into_iter().map(cs).collect();
        let name_trace = mk("FlexNet Trace Data");
        // axroute route region: mapping `flexnet_routes` + `FlexNet AX.25 Routes`
        // (lock) + `FlexNet Route Change` (event).
        // The route section: `flexnet_routes` in the 2000 build, `Global\FlexNet
        // AX25 routes` in the 2002 build, whose DllMain creates-or-opens it and
        // fails to load if that fails.
        let name_routes = cs(names::route_section(legacy));
        let name_route_mutex = mk("FlexNet AX.25 Routes");
        let name_route_change = mk("FlexNet Route Change");
        // iprmgr IP-route region + its update mutex.
        let name_ip_routes = mk("FlexNet IP Routes");
        let name_ip_mutex = mk("FlexNet IP Routes Update Mutex");
        // The NT built-in parameter window opens this event (flxparms is pre-NT).
        let name_parmwindow = mk("FlexNet Parmwindow");
        let name_device_state = cs(format!("{prefix}{}", names::DEVICE_STATE));

        unsafe {
            let mut sd: SECURITY_DESCRIPTOR = std::mem::zeroed();
            let sa = null_dacl_sa(&mut sd);
            let psa: *const SECURITY_ATTRIBUTES = &sa;

            // Own the presence/singleton FIRST — this is what makes a real FLEXCTL
            // defer to us instead of self-hosting a kernel. Held for our lifetime.
            let presence = CreateMutexA(psa, 1 /* own */, name_presence.as_ptr() as PCSTR);
            if presence.is_null() {
                return Err(Error::last_os_error());
            }

            let mapping = CreateFileMappingA(
                INVALID_HANDLE_VALUE,
                psa,
                PAGE_READWRITE,
                0,
                MAILBOX_SIZE as u32,
                name_ram.as_ptr() as PCSTR,
            );
            if mapping.is_null() {
                return Err(Error::last_os_error());
            }
            let view = MapViewOfFile(mapping, FILE_MAP_ALL_ACCESS, 0, 0, MAILBOX_SIZE);
            if view.Value.is_null() {
                return Err(Error::last_os_error());
            }
            let mailbox = view.Value as *mut u8;

            // Auto-reset events, initially non-signaled. (The mailbox lock is
            // client-owned; the server serialises via the request/reply events.)
            let req_evt = CreateEventA(psa, 0, 0, name_request.as_ptr() as PCSTR);
            let reply_evt = CreateEventA(psa, 0, 0, name_reply.as_ptr() as PCSTR);
            // Trace Data: manual reset, pulsed per monitored frame (as the 2002
            // kernel); Paxon waits on it, flxtrace does not.
            let trace_evt = CreateEventA(psa, 1, 0, name_trace.as_ptr() as PCSTR);
            if req_evt.is_null() || reply_evt.is_null() || trace_evt.is_null() {
                return Err(Error::last_os_error());
            }
            // Not owned: clients take it around each request/reply.
            let mut api_locks = Vec::new();
            for n in &api_lock_names {
                let m = CreateMutexA(psa, 0, n.as_ptr() as PCSTR);
                if m.is_null() {
                    return Err(Error::last_os_error());
                }
                api_locks.push(m);
            }

            // axroute route region — created empty (header count 0), so axr_* can
            // open and read it now; a later ROUTES push populates it.
            let routes_map = CreateFileMappingA(
                INVALID_HANDLE_VALUE,
                psa,
                PAGE_READWRITE,
                0,
                flux_flexapi::routes::REGION_SIZE as u32,
                name_routes.as_ptr() as PCSTR,
            );
            let route_mutex = CreateMutexA(psa, 0, name_route_mutex.as_ptr() as PCSTR);
            let route_change = CreateEventA(psa, 0, 0, name_route_change.as_ptr() as PCSTR);
            if routes_map.is_null() || route_mutex.is_null() || route_change.is_null() {
                return Err(Error::last_os_error());
            }
            // Map the region so the reader can write routes into it.
            let routes_view = MapViewOfFile(
                routes_map,
                FILE_MAP_ALL_ACCESS,
                0,
                0,
                flux_flexapi::routes::REGION_SIZE,
            );
            if routes_view.Value.is_null() {
                return Err(Error::last_os_error());
            }

            // iprmgr IP-route region — empty (FluxNet has no IP-over-AX routes yet),
            // but its header MUST carry version 8 or iprmgr's ipr(1) unloads it.
            let ip_size = flux_flexapi::ip_routes::region_size(0);
            let ip_map = CreateFileMappingA(
                INVALID_HANDLE_VALUE,
                psa,
                PAGE_READWRITE,
                0,
                ip_size as u32,
                name_ip_routes.as_ptr() as PCSTR,
            );
            let ip_mutex = CreateMutexA(psa, 0, name_ip_mutex.as_ptr() as PCSTR);
            if ip_map.is_null() || ip_mutex.is_null() {
                return Err(Error::last_os_error());
            }
            let ip_view = MapViewOfFile(ip_map, FILE_MAP_ALL_ACCESS, 0, 0, ip_size);
            if ip_view.Value.is_null() {
                return Err(Error::last_os_error());
            }
            flux_flexapi::ip_routes::write_header(
                std::slice::from_raw_parts_mut(ip_view.Value as *mut u8, ip_size),
                flux_flexapi::ip_routes::BASE_CAPACITY as u32,
                0,
                0,
            );

            // The kernel notification events Paxon opens (bridge::events): manual
            // reset, initially non-signalled, null DACL, under our prefix.
            // Bare-name copies for Paxon (NT profile in the user's session): same
            // type, pulsed together with the Global\ copy.
            let bare = names::bare_copies(legacy, in_user_session());
            let mk_bare = |name: &str| -> Result<HANDLE> {
                if !bare.contains(&name) {
                    return Ok(std::ptr::null_mut());
                }
                let n = cs(name.to_string());
                let h = CreateEventA(psa, 1 /* manual reset */, 0, n.as_ptr() as PCSTR);
                if h.is_null() {
                    return Err(Error::last_os_error());
                }
                Ok(h)
            };
            let trace_bare = mk_bare(names::TRACE_DATA)?;
            let mut kernel_bare = [std::ptr::null_mut(); 6];
            for (slot, name) in kernel_bare
                .iter_mut()
                .zip(flux_flexapi::bridge::events::ALL)
            {
                *slot = mk_bare(name)?;
            }
            let mut kernel_events = [std::ptr::null_mut(); 6];
            for (slot, name) in kernel_events
                .iter_mut()
                .zip(flux_flexapi::bridge::events::ALL)
            {
                // `FlexNet Node Frame` keeps its bare name in the 2002 kernel
                // too; the others get the prefix.
                let n = cs(names::kernel_event(legacy, name));
                *slot = CreateEventA(psa, 1 /* manual reset */, 0, n.as_ptr() as PCSTR);
                if slot.is_null() {
                    return Err(Error::last_os_error());
                }
            }

            // The NT parameter window's thread OpenEventA's this — create it so the
            // window comes up (its channel params are served over the mailbox).
            // ... initially signalled, as the 2002 kernel creates it (measured).
            let parm_evt = CreateEventA(psa, 0, 1, name_parmwindow.as_ptr() as PCSTR);
            let device_evt = CreateEventA(psa, 0, 0, name_device_state.as_ptr() as PCSTR);
            if parm_evt.is_null() || device_evt.is_null() {
                return Err(Error::last_os_error());
            }

            // Publish readiness (mailbox dword[0] = 2).
            MailboxView::new(std::slice::from_raw_parts_mut(mailbox, MAILBOX_SIZE)).set_ready();
            eprintln!(
                "flux_flexapi: serving ({} profile); waiting for clients…",
                if legacy { "legacy" } else { "NT" }
            );

            // presence + mapping/region handles are held for the process lifetime;
            // route_mutex/route_change move into the RouteRegion.
            let _ = (
                presence, mapping, api_locks, routes_map, ip_map, ip_mutex, parm_evt,
            );
            control_window::spawn();
            Ok((
                Server {
                    mailbox,
                    req_evt,
                    reply_evt,
                },
                TraceNotify(trace_evt, trace_bare),
                RouteRegion {
                    region: routes_view.Value as *mut u8,
                    mutex: route_mutex,
                    change_evt: route_change,
                },
                KernelEvents(kernel_events, kernel_bare),
                DeviceState(device_evt),
            ))
        }
    }

    /// The `FlexNet Control` window. The 2002 client's `ax_init` calls
    /// `FindWindowA("FlexNet Control", NULL)` first; with no such window it
    /// launches `flexctl.exe` from `%FLEXNET%` or its own directory, polls 30 s
    /// for the window, and fails. So the shim owns a hidden top-level window of
    /// that class (FLEXCTL's main window in the original). It needs a message
    /// loop: `axr_chk` broadcasts `FlexNet Route Change` with
    /// `SendMessageA(HWND_BROADCAST)`, which waits for every top-level window.
    /// `FindWindowA` only sees windows on the caller's desktop, so this works for
    /// a station in the user's session, not for one running as a service in
    /// session 0.
    mod control_window {
        use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, WPARAM};
        use windows_sys::Win32::System::LibraryLoader::GetModuleHandleA;
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            CreateWindowExA, DefWindowProcA, DispatchMessageA, GetMessageA, RegisterClassA,
            TranslateMessage, MSG, WNDCLASSA, WS_POPUP,
        };

        // = flux_flexapi::names::CONTROL_WINDOW_CLASS, NUL-terminated
        const CLASS: &[u8] = b"FlexNet Control\0";
        const TITLE: &[u8] = b"FluxNet FlexNet API\0";

        unsafe extern "system" fn wndproc(h: HWND, m: u32, w: WPARAM, l: LPARAM) -> LRESULT {
            DefWindowProcA(h, m, w, l)
        }

        pub fn spawn() {
            std::thread::spawn(|| unsafe {
                let inst = GetModuleHandleA(std::ptr::null());
                let mut wc: WNDCLASSA = std::mem::zeroed();
                wc.lpfnWndProc = Some(wndproc);
                wc.hInstance = inst;
                wc.lpszClassName = CLASS.as_ptr();
                if RegisterClassA(&wc) == 0 {
                    eprintln!("flux_flexapi: RegisterClassA(FlexNet Control) failed");
                    return;
                }
                // Not shown (no WS_VISIBLE), but a real top-level window:
                // FindWindowA does not see message-only (HWND_MESSAGE) windows.
                let hwnd = CreateWindowExA(
                    0,
                    CLASS.as_ptr(),
                    TITLE.as_ptr(),
                    WS_POPUP,
                    0,
                    0,
                    0,
                    0,
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    inst,
                    std::ptr::null(),
                );
                if hwnd.is_null() {
                    eprintln!("flux_flexapi: CreateWindowExA(FlexNet Control) failed");
                    return;
                }
                let mut msg: MSG = std::mem::zeroed();
                while GetMessageA(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
                    TranslateMessage(&msg);
                    DispatchMessageA(&msg);
                }
            });
        }
    }

    /// How long the serve loop waits for a request before it runs the timers.
    const TICK_MS: u32 = 1000;

    /// Serve the command RPC forever, driving `core`. A Request signal without a
    /// pending command gets no reply (see `serve_request`).
    pub fn serve(server: Server, core: &mut dyn CoreClient) -> ! {
        let mailbox = unsafe { std::slice::from_raw_parts_mut(server.mailbox, MAILBOX_SIZE) };
        loop {
            // Wake at least once a second without a request: the QSO poll
            // timers and the listen slots must run out even when the client is
            // gone (a dead Paxon sends nothing).
            let w = unsafe { WaitForSingleObject(server.req_evt, TICK_MS) };
            if w == WAIT_TIMEOUT {
                core.tick();
                continue;
            }
            if serve_request(mailbox, core) {
                unsafe { SetEvent(server.reply_evt) };
            }
        }
    }
}
