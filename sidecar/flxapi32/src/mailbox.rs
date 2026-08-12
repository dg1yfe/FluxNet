//! The client half of the `FlexNet API RAM` mailbox RPC.
//!
//! Mirror of `flux_flexapi`'s server: a 1224-byte shared region with a header
//! (`ready/req_pid/ack_pid/cmd/cmd_echo/status`), a request area at +24 and a reply
//! area at +624. A call writes the request, stamps `req_pid=_getpid()` + `cmd`,
//! signals `FlexNet API Request`, waits on `FlexNet API Reply`, then validates
//! `ack_pid==req_pid && cmd_echo==cmd && status!=0` and reads the reply.
//!
//! Names are **unqualified** (session-local) — matching the original `Flxapi32.dll`
//! and Paxon — so the server must run in its `legacy` profile in the *same session*.
//! Server liveness is the **`FlexNet-Controller`** mutex (the server owns it); if it
//! is absent there is no kernel and every call fails (so `ax_init` reports "not
//! loaded" rather than launching FLEXCTL as the original would).

/// Per-command request/reply data-area capacity.
pub const DATA_MAX: usize = 600;

#[cfg(windows)]
mod imp {
    use super::*;
    use std::ffi::CString;

    // Total mailbox size + field offsets — identical to the server's `mailbox.rs`.
    const MAILBOX_SIZE: usize = 1224;
    const OFF_REQ_PID: usize = 4;
    const OFF_ACK_PID: usize = 8;
    const OFF_CMD: usize = 12;
    const OFF_CMD_ECHO: usize = 16;
    const OFF_STATUS: usize = 20;
    const REQ_OFF: usize = 24;
    const REPLY_OFF: usize = 624;
    // Reply-wait timeout (ms): a wedged server must not hang the client app.
    const CALL_TIMEOUT_MS: u32 = 5000;
    use std::sync::{Mutex, OnceLock};
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::System::Memory::{MapViewOfFile, OpenFileMappingA};
    use windows_sys::Win32::System::Threading::{
        CreateMutexA, OpenEventA, ReleaseMutex, SetEvent, WaitForSingleObject,
    };
    use windows_sys::Win32::System::WindowsProgramming::OpenMutexA;

    // Access rights (kept local to avoid feature-gating churn).
    const SYNCHRONIZE: u32 = 0x0010_0000;
    const EVENT_MODIFY_STATE: u32 = 0x0002;
    const FILE_MAP_WRITE: u32 = 0x0002;
    // WaitForSingleObject results that mean "acquired".
    const WAIT_OBJECT_0: u32 = 0x0000_0000;
    const WAIT_ABANDONED: u32 = 0x0000_0080;

    /// Live connection to the server's named objects. Raw handles are process-global
    /// and thread-usable; the `Mutex` below serialises our own threads.
    struct Conn {
        view: *mut u8,
        request_evt: HANDLE,
        reply_evt: HANDLE,
        api_mutex: HANDLE,
    }
    unsafe impl Send for Conn {}

    static CONN: OnceLock<Mutex<Option<Conn>>> = OnceLock::new();
    fn slot() -> &'static Mutex<Option<Conn>> {
        CONN.get_or_init(|| Mutex::new(None))
    }

    fn cstr(s: &str) -> CString {
        CString::new(s).unwrap()
    }

    /// Open the server's objects. `None` if the server (its `FlexNet-Controller`
    /// liveness mutex) is not present, or any object is missing.
    unsafe fn open() -> Option<Conn> {
        let n_ctrl = cstr("FlexNet-Controller");
        let ctrl = OpenMutexA(SYNCHRONIZE, 0, n_ctrl.as_ptr() as *const u8);
        if ctrl.is_null() {
            return None; // no kernel/server running
        }
        CloseHandle(ctrl); // we only needed to prove it exists

        let n_ram = cstr("FlexNet API RAM");
        let map = OpenFileMappingA(FILE_MAP_WRITE, 0, n_ram.as_ptr() as *const u8);
        if map.is_null() {
            return None;
        }
        let view = MapViewOfFile(map, FILE_MAP_WRITE, 0, 0, MAILBOX_SIZE);
        if view.Value.is_null() {
            return None;
        }

        let n_req = cstr("FlexNet API Request");
        let n_rep = cstr("FlexNet API Reply");
        let n_mtx = cstr("FlexNet API Mutex");
        let request_evt = OpenEventA(EVENT_MODIFY_STATE, 0, n_req.as_ptr() as *const u8);
        let reply_evt = OpenEventA(SYNCHRONIZE, 0, n_rep.as_ptr() as *const u8);
        // The API mutex is client-owned — the server never creates it.
        let api_mutex = CreateMutexA(std::ptr::null(), 0, n_mtx.as_ptr() as *const u8);
        if request_evt.is_null() || reply_evt.is_null() || api_mutex.is_null() {
            return None;
        }

        Some(Conn {
            view: view.Value as *mut u8,
            request_evt,
            reply_evt,
            api_mutex,
        })
    }

    pub fn ensure_connected() -> bool {
        let mut g = slot().lock().unwrap();
        if g.is_some() {
            return true;
        }
        match unsafe { open() } {
            Some(c) => {
                *g = Some(c);
                true
            }
            None => false,
        }
    }

    fn rd(view: &[u8], off: usize) -> u32 {
        u32::from_le_bytes(view[off..off + 4].try_into().unwrap())
    }
    fn wr(view: &mut [u8], off: usize, v: u32) {
        view[off..off + 4].copy_from_slice(&v.to_le_bytes());
    }

    pub fn call(cmd: u8, req: &[u8], out: &mut [u8]) -> u32 {
        let mut g = slot().lock().unwrap();
        if g.is_none() {
            drop(g);
            if !ensure_connected() {
                return 0;
            }
            g = slot().lock().unwrap();
        }
        let conn = match g.as_ref() {
            Some(c) => c,
            None => return 0,
        };

        unsafe {
            // Cross-process serialisation of the single mailbox.
            let w = WaitForSingleObject(conn.api_mutex, CALL_TIMEOUT_MS);
            if w != WAIT_OBJECT_0 && w != WAIT_ABANDONED {
                return 0;
            }

            let view = std::slice::from_raw_parts_mut(conn.view, MAILBOX_SIZE);
            let n = req.len().min(DATA_MAX);
            view[REQ_OFF..REQ_OFF + n].copy_from_slice(&req[..n]);

            let pid = std::process::id();
            wr(view, OFF_REQ_PID, pid);
            wr(view, OFF_CMD, cmd as u32);

            SetEvent(conn.request_evt);
            let done = WaitForSingleObject(conn.reply_evt, CALL_TIMEOUT_MS);

            let status = if done == WAIT_OBJECT_0
                && rd(view, OFF_ACK_PID) == pid
                && rd(view, OFF_CMD_ECHO) == cmd as u32
            {
                let st = rd(view, OFF_STATUS);
                if st != 0 {
                    let m = out.len().min(DATA_MAX);
                    out[..m].copy_from_slice(&view[REPLY_OFF..REPLY_OFF + m]);
                }
                st
            } else {
                0
            };

            ReleaseMutex(conn.api_mutex);
            status
        }
    }
}

#[cfg(windows)]
pub use imp::{call, ensure_connected};

// Off-Windows the DLL is never actually loaded, but keeping the surface lets the
// crate `cargo check` on any host.
#[cfg(not(windows))]
pub fn ensure_connected() -> bool {
    false
}
#[cfg(not(windows))]
pub fn call(_cmd: u8, _req: &[u8], _out: &mut [u8]) -> u32 {
    0
}
