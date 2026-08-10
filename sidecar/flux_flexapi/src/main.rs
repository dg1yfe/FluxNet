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
    use flux_flexapi::{run_reader, BridgedCore, SharedState, WriterActions};
    use std::sync::{Arc, Mutex};

    // Shared mirror: the reader thread folds core pushes in; the server reads out.
    let state: SharedState = Arc::new(Mutex::new(Default::default()));
    let reader_state = state.clone();
    std::thread::spawn(move || run_reader(std::io::stdin(), reader_state));

    let actions = Arc::new(WriterActions::new(std::io::stdout()));
    let mut core = BridgedCore::new(actions, state);

    if let Err(e) = windows_server::run(&mut core) {
        eprintln!("flux_flexapi: fatal: {e}");
        std::process::exit(1);
    }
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
/// Written to the verified contract (`gateway-ipc.md`, `api-flxapi32-structs.md`)
/// and type-checked for Windows via `cargo check --target x86_64-pc-windows-gnu`;
/// a live-Windows run + a Windows-CI build step are the remaining validation.
#[cfg(windows)]
mod windows_server {
    use flux_flexapi::{dispatch, CoreClient, MailboxView, MAILBOX_SIZE};
    use std::io::{Error, Result};
    use windows_sys::core::PCSTR;
    use windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE;
    use windows_sys::Win32::System::Memory::{
        CreateFileMappingA, MapViewOfFile, FILE_MAP_ALL_ACCESS, PAGE_READWRITE,
    };
    use windows_sys::Win32::System::Threading::{
        CreateEventA, CreateMutexA, SetEvent, WaitForSingleObject, INFINITE,
    };

    // Object names the unmodified client opens — bare, no `Global\` prefix
    // (verified in Flxapi32.dll `api_gateway_init` @0x10002340).
    const NAME_RAM: PCSTR = c"FlexNet API RAM".as_ptr() as PCSTR;
    const NAME_REQUEST: PCSTR = c"FlexNet API Request".as_ptr() as PCSTR;
    const NAME_REPLY: PCSTR = c"FlexNet API Reply".as_ptr() as PCSTR;
    const NAME_MUTEX: PCSTR = c"FlexNet API Mutex".as_ptr() as PCSTR;
    // NOTE: hyphen — verified from FLEXCTL.EXE/Flxapi32.dll raw bytes. The client
    // OpenMutexA's this exact name for server liveness; a space breaks the handshake.
    const NAME_CONTROLLER: PCSTR = c"FlexNet-Controller".as_ptr() as PCSTR;

    /// Bring up the named objects and serve the command RPC, driving `core`.
    pub fn run(core: &mut dyn CoreClient) -> Result<()> {
        unsafe {
            // Own `FlexNet Controller` for our whole lifetime = server-present.
            let controller = CreateMutexA(std::ptr::null(), 1 /* own */, NAME_CONTROLLER);
            if controller.is_null() {
                return Err(Error::last_os_error());
            }

            let mapping = CreateFileMappingA(
                INVALID_HANDLE_VALUE,
                std::ptr::null(),
                PAGE_READWRITE,
                0,
                MAILBOX_SIZE as u32,
                NAME_RAM,
            );
            if mapping.is_null() {
                return Err(Error::last_os_error());
            }
            let view = MapViewOfFile(mapping, FILE_MAP_ALL_ACCESS, 0, 0, MAILBOX_SIZE);
            if view.Value.is_null() {
                return Err(Error::last_os_error());
            }
            let mailbox = std::slice::from_raw_parts_mut(view.Value as *mut u8, MAILBOX_SIZE);

            // Auto-reset events, initially non-signaled.
            let req_evt = CreateEventA(std::ptr::null(), 0, 0, NAME_REQUEST);
            let reply_evt = CreateEventA(std::ptr::null(), 0, 0, NAME_REPLY);
            let _api_mutex = CreateMutexA(std::ptr::null(), 0, NAME_MUTEX);
            if req_evt.is_null() || reply_evt.is_null() {
                return Err(Error::last_os_error());
            }

            // Publish readiness (mailbox dword[0] = 2), then serve.
            MailboxView::new(mailbox).set_ready();
            eprintln!("flux_flexapi: serving FlexNet API RAM; waiting for clients…");

            loop {
                WaitForSingleObject(req_evt, INFINITE);
                let (cmd, request) = {
                    let mb = MailboxView::new(mailbox);
                    ((mb.cmd() & 0xFF) as u8, mb.request_data().to_vec())
                };
                let reply = dispatch(cmd, &request, core);
                let mut mb = MailboxView::new(mailbox);
                mb.write_reply(&reply.data);
                mb.complete(reply.status);
                SetEvent(reply_evt);
            }
            // The serve loop never returns; all handles close on process exit.
        }
    }
}
