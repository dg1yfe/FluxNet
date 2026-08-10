//! `flux_flexapi` — the FlexNet API compatibility shim server.
//!
//! At runtime this is **Windows-only**: it creates the `FlexNet API RAM` mailbox
//! and the `FlexNet API Request`/`Reply`/`Mutex` + `FlexNet Controller` objects
//! under the exact names the unmodified `Flxapi32.dll` opens, and services the
//! command RPC by driving the FluxNet core. The crate still builds and unit-tests
//! on every platform — the Win32 transport is behind `cfg(windows)`; the gateway
//! core (mailbox + dispatcher) is exercised in the library tests.

fn main() {
    #[cfg(windows)]
    {
        if let Err(e) = windows_server::run() {
            eprintln!("flux_flexapi: fatal: {e}");
            std::process::exit(1);
        }
    }

    #[cfg(not(windows))]
    {
        eprintln!(
            "flux_flexapi is the Windows FlexNet-API compatibility shim; its \
             named-object server runs only on Windows.\nThe gateway core is \
             unit-tested cross-platform — running a dispatcher dry-run:"
        );
        // Prove the dispatcher wires end-to-end against the in-process mock core.
        let mut core = flux_flexapi::MockCore::default();
        let r = flux_flexapi::dispatch(flux_flexapi::protocol::cmd::AX_INIT, &[], &mut core);
        eprintln!("  ax_init -> status {} (ok={})", r.status, core.initialized);
    }
}

/// The NT-family named-object server. Only compiled on Windows.
///
/// NOTE: this transport is written to the verified contract (`gateway-ipc.md`,
/// `api-flxapi32-structs.md`) but is pending its first Windows-CI compile — the
/// development host is macOS. It is intentionally not yet wired into the CI
/// matrix; that (and iterating the Win32 FFI to green) is the next step.
#[cfg(windows)]
mod windows_server {
    use flux_flexapi::{dispatch, MailboxView, MockCore, MAILBOX_SIZE};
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
    const NAME_CONTROLLER: PCSTR = c"FlexNet Controller".as_ptr() as PCSTR;

    pub fn run() -> Result<()> {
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
            let mut core = MockCore::default(); // TODO: real FluxNet-core client
            eprintln!("flux_flexapi: serving FlexNet API RAM; waiting for clients…");

            loop {
                WaitForSingleObject(req_evt, INFINITE);
                let (cmd, request) = {
                    let mb = MailboxView::new(mailbox);
                    (
                        (mb.cmd() & 0xFF) as u8,
                        mb.request_data().to_vec(), // see inlen caveat below
                    )
                };
                let reply = dispatch(cmd, &request, &mut core);
                let mut mb = MailboxView::new(mailbox);
                mb.write_reply(&reply.data);
                mb.complete(reply.status);
                SetEvent(reply_evt);
            }
            // The serve loop never returns; all handles close on process exit.
        }
    }
}
