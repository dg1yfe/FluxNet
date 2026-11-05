//! The client half of the `FlexNet API RAM` mailbox RPC.
//!
//! Mirror of `flux_flexapi`'s server: a 1224-byte shared region with a header
//! (`ready/req_id/ack_id/cmd/cmd_echo/status`), a request area at +24 and a reply
//! area at +624 (`gateway-ipc.md`, `api-flxapi32-structs.md`).
//!
//! ## One call ([`transact`])
//! Under the client-owned API mutex: check the server is alive, **`ResetEvent(Reply)`**
//! (drop any stale signal — a reply nobody waited for, e.g. to a request that timed
//! out while the server was down), write the request, stamp `req_id` + `cmd`, clear
//! the echo fields, `SetEvent(Request)`, then wait **in short slices until *our*
//! reply is complete**: `cmd` cleared by the server **and** `ack_id == req_id` **and**
//! `cmd_echo == cmd`. A signal that does not satisfy that (stray/stale) is ignored
//! and the wait continues. Between slices the server's liveness object is re-checked
//! (as the original `flexnet_call` does), so a dead server ends the call at once
//! instead of after the full timeout.
//!
//! This fixes the 2026-11-05 lab finding F3: one stray `SetEvent(Reply)` made the
//! next call (Paxon's `ax_init`) fail, and Paxon then reported "Kernel nicht
//! geladen" for the rest of its life.
//!
//! ## Recovery ([`call`])
//! The open connection is cached. If a call finds the server gone (liveness object
//! absent, region not ready), the cached handles are dropped and the call is
//! retried once with a fresh open — so a client survives a station restart. A call
//! that times out also drops the connection (the next call re-probes). After a
//! reconnect, `ax_init` is replayed if the app had initialised, because a new
//! server instance knows nothing about this client.
//!
//! ## Name profiles ([`profile_order`]) — the namespace contract
//! Defined in `sidecar/flux_flexapi/README.md` ("Object names and sessions"); the
//! server's names are in `sidecar/flux_flexapi/src/names.rs`.
//! 1. **NT first:** if `Global\FlexNet Kernel` opens (a station with
//!    `[flexapi] profile = "nt"`, as a service or elevated), use prefix `Global\`
//!    and the 2002 client's mailbox lock **`Global\FlexNet API Lock`**.
//! 2. **Then a legacy station in session 0:** if `Global\FlexNet-Controller` opens
//!    (the legacy profile's bare names, seen from another session), use prefix
//!    `Global\` and lock `Global\FlexNet API Mutex` (= the bare `FlexNet API
//!    Mutex` of session 0, which that server pre-creates).
//! 3. **Else session-local:** if `FlexNet-Controller` opens, use no prefix and lock
//!    `FlexNet API Mutex` (tray launcher / `start.bat` in this session; the 2000
//!    client's names).
//! 4. Else there is no server (the app reports "Kernel nicht geladen").
//! 5. With that one profile, open `P+FlexNet API RAM/Request/Reply` and
//!    `CreateMutexA(<the profile's lock>)` (create-or-open; the server pre-creates
//!    it). **Never mix profiles:** every client of one server must take the same
//!    lock, or two clients can write the mailbox at once.
//! 6. Re-run the probe on every (re)connect — never cache the first result.
//!
//! The order is [`DEFAULT_ORDER`]; `FLUX_FLXAPI_NAMESPACES` (comma list of
//! `global`, `local`) overrides it for diagnostics only.
//!
//! The request id is `GetCurrentThreadId()` (as the newer FlexNet client build
//! does; the 2000 build used `_getpid()`): stable per thread, so a server can key
//! per-client state on it, and distinct between threads/processes.

// The transport (`imp`) is Windows-only; on other hosts the pure helpers are
// exercised by the unit tests only.
#![cfg_attr(not(windows), allow(dead_code))]

/// Per-command request/reply data-area capacity.
pub const DATA_MAX: usize = 600;

/// Total mailbox size and header/field offsets — identical to the server's.
pub const MAILBOX_SIZE: usize = 1224;
pub const OFF_READY: usize = 0;
pub const OFF_REQ_ID: usize = 4;
pub const OFF_ACK_ID: usize = 8;
pub const OFF_CMD: usize = 12;
pub const OFF_CMD_ECHO: usize = 16;
pub const OFF_STATUS: usize = 20;
pub const REQ_OFF: usize = 24;
pub const REPLY_OFF: usize = 624;
/// `ax_init` opcode (replayed on reconnect).
pub const AX_INIT: u8 = 0x36;
/// `dword[0]` value the server writes once the region is live.
pub const READY_MARKER: u32 = 2;

/// Overall reply timeout (ms): a wedged-but-alive server must not hang the app.
pub const CALL_TIMEOUT_MS: u32 = 5000;
/// Wait slice (ms) between liveness checks.
pub const SLICE_MS: u32 = 50;

/// One namespace the server may publish under (see the module docs).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Profile {
    pub label: &'static str,
    /// Prefix for every object (`P` in the contract).
    pub prefix: &'static str,
    /// Liveness/presence mutexes (full names); the profile is live if **any** opens.
    pub presence: &'static [&'static str],
    /// The client-owned mailbox lock (full name). Every client of one server must
    /// use the same one.
    pub lock: &'static str,
    /// The `axr_*` route section (full name; `names.rs` `route_section`).
    pub routes: &'static str,
    /// The route mutex (full name): `P + "FlexNet AX.25 Routes"`.
    pub route_mutex: &'static str,
}

impl Profile {
    /// Full name of an object under this profile's prefix.
    pub fn name(&self, base: &str) -> String {
        format!("{}{}", self.prefix, base)
    }
}

/// The NT profile (`[flexapi] profile = "nt"`; the 2002 kernel's names): presence
/// `Global\FlexNet Kernel`, mailbox lock `Global\FlexNet API Lock` (the 2002
/// client's name; `names.rs` `api_locks(false)[0]`).
pub const NT: Profile = Profile {
    label: "nt",
    prefix: "Global\\",
    presence: &["Global\\FlexNet Kernel"],
    lock: "Global\\FlexNet API Lock",
    routes: "Global\\FlexNet AX25 routes",
    route_mutex: "Global\\FlexNet AX.25 Routes",
};

/// A legacy-profile station in session 0 (e.g. a service), seen from a user
/// session: its bare names are global objects, so presence
/// `Global\FlexNet-Controller` and lock `Global\FlexNet API Mutex`.
pub const GLOBAL_LEGACY: Profile = Profile {
    label: "global-legacy",
    prefix: "Global\\",
    presence: &["Global\\FlexNet-Controller"],
    lock: "Global\\FlexNet API Mutex",
    routes: "Global\\flexnet_routes",
    route_mutex: "Global\\FlexNet AX.25 Routes",
};

/// Session-local bare names (tray launcher / `start.bat` in this session; the 2000
/// client's names): presence `FlexNet-Controller` (hyphen, verified), lock
/// `FlexNet API Mutex`.
pub const LOCAL: Profile = Profile {
    label: "local",
    prefix: "",
    presence: &["FlexNet-Controller"],
    lock: "FlexNet API Mutex",
    routes: "flexnet_routes",
    route_mutex: "FlexNet AX.25 Routes",
};

/// Default probe order. Adjust here (or via `FLUX_FLXAPI_NAMESPACES`).
pub const DEFAULT_ORDER: [Profile; 3] = [NT, GLOBAL_LEGACY, LOCAL];

/// The profile order to try: `spec` is the `FLUX_FLXAPI_NAMESPACES` value
/// (`"local,global"`, …); unknown or empty → [`DEFAULT_ORDER`]. Duplicates are dropped.
pub fn profile_order(spec: Option<&str>) -> Vec<Profile> {
    let mut out: Vec<Profile> = Vec::new();
    if let Some(spec) = spec {
        for item in spec.split(',').map(|s| s.trim().to_ascii_lowercase()) {
            let ps: &[Profile] = match item.as_str() {
                "nt" => &[NT],
                "global-legacy" => &[GLOBAL_LEGACY],
                "global" => &[NT, GLOBAL_LEGACY],
                "local" | "legacy" | "session" => &[LOCAL],
                _ => continue,
            };
            for p in ps {
                if !out.contains(p) {
                    out.push(*p);
                }
            }
        }
    }
    if out.is_empty() {
        out.extend_from_slice(&DEFAULT_ORDER);
    }
    out
}

// --- pure mailbox helpers (host-testable) ------------------------------------------

fn rd(view: &[u8], off: usize) -> u32 {
    u32::from_le_bytes(view[off..off + 4].try_into().unwrap())
}
fn wr(view: &mut [u8], off: usize, v: u32) {
    view[off..off + 4].copy_from_slice(&v.to_le_bytes());
}

/// Is the server's region live (`dword[0] == 2`)?
pub fn is_ready(view: &[u8]) -> bool {
    rd(view, OFF_READY) == READY_MARKER
}

/// Write one request: data at +24, then clear the echo fields and stamp id + cmd
/// (cmd last — it is what the server dispatches on).
pub fn write_request(view: &mut [u8], id: u32, cmd: u8, req: &[u8]) {
    let n = req.len().min(DATA_MAX);
    view[REQ_OFF..REQ_OFF + n].copy_from_slice(&req[..n]);
    wr(view, OFF_ACK_ID, 0);
    wr(view, OFF_CMD_ECHO, 0);
    wr(view, OFF_STATUS, 0);
    wr(view, OFF_REQ_ID, id);
    wr(view, OFF_CMD, cmd as u32);
}

/// Is *our* reply complete? Server cleared `cmd` and echoed our id and command.
pub fn reply_complete(view: &[u8], id: u32, cmd: u8) -> bool {
    rd(view, OFF_CMD) == 0 && rd(view, OFF_ACK_ID) == id && rd(view, OFF_CMD_ECHO) == cmd as u32
}

/// Copy the reply out (on nonzero status) and return the status.
pub fn read_reply(view: &[u8], out: &mut [u8]) -> u32 {
    let st = rd(view, OFF_STATUS);
    if st != 0 {
        let m = out.len().min(DATA_MAX);
        out[..m].copy_from_slice(&view[REPLY_OFF..REPLY_OFF + m]);
    }
    st
}

/// Why a call did not complete.
#[derive(Debug, PartialEq, Eq)]
pub enum CallError {
    /// The server is gone (liveness object absent / region not ready): reconnect.
    Gone,
    /// The server is alive but did not answer in time (or the lock was not granted).
    Timeout,
}

/// The OS operations one [`transact`] needs. Windows implements it over the named
/// objects; tests implement it with a simulated server.
pub trait Link {
    /// Acquire the client-owned mailbox lock (`false` = not granted in time).
    fn lock(&mut self, ms: u32) -> bool;
    fn unlock(&mut self);
    /// Is the server's liveness object present?
    fn alive(&mut self) -> bool;
    /// Drop any pending signal on the Reply event.
    fn reset_reply(&mut self);
    /// Signal the Request event.
    fn signal_request(&mut self);
    /// Wait up to `ms` for the Reply event (`true` = signalled).
    fn wait_reply(&mut self, ms: u32) -> bool;
    /// The mailbox bytes.
    fn view(&mut self) -> &mut [u8];
}

/// One request/reply exchange (see the module docs). Returns the reply status
/// (nonzero = success; the reply bytes are in `out`).
pub fn transact(
    link: &mut dyn Link,
    id: u32,
    cmd: u8,
    req: &[u8],
    out: &mut [u8],
) -> Result<u32, CallError> {
    if !link.lock(CALL_TIMEOUT_MS) {
        return Err(CallError::Timeout);
    }
    let r = transact_locked(link, id, cmd, req, out);
    link.unlock();
    r
}

fn transact_locked(
    link: &mut dyn Link,
    id: u32,
    cmd: u8,
    req: &[u8],
    out: &mut [u8],
) -> Result<u32, CallError> {
    if !link.alive() || !is_ready(link.view()) {
        return Err(CallError::Gone);
    }
    link.reset_reply();
    write_request(link.view(), id, cmd, req);
    link.signal_request();
    let mut waited = 0u32;
    loop {
        let _signalled = link.wait_reply(SLICE_MS);
        // Decide on the mailbox content, not on the signal: a stray signal is not
        // our reply, and a missed signal must not lose a completed reply.
        if reply_complete(link.view(), id, cmd) {
            return Ok(read_reply(link.view(), out));
        }
        waited += SLICE_MS;
        if !link.alive() {
            return Err(CallError::Gone);
        }
        if waited >= CALL_TIMEOUT_MS {
            return Err(CallError::Timeout);
        }
    }
}

#[cfg(windows)]
mod imp {
    use super::*;
    use std::ffi::CString;
    use std::sync::{Mutex, OnceLock};
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::System::Memory::{
        MapViewOfFile, OpenFileMappingA, UnmapViewOfFile, MEMORY_MAPPED_VIEW_ADDRESS,
    };
    use windows_sys::Win32::System::Threading::{
        CreateMutexA, GetCurrentThreadId, OpenEventA, ReleaseMutex, ResetEvent, SetEvent,
        WaitForSingleObject,
    };
    use windows_sys::Win32::System::WindowsProgramming::OpenMutexA;

    const SYNCHRONIZE: u32 = 0x0010_0000;
    const EVENT_MODIFY_STATE: u32 = 0x0002;
    const FILE_MAP_WRITE: u32 = 0x0002;
    const WAIT_OBJECT_0: u32 = 0x0000_0000;
    const WAIT_ABANDONED: u32 = 0x0000_0080;

    fn cstr(s: &str) -> CString {
        CString::new(s).unwrap()
    }

    /// Live handles to one server's objects (one [`Profile`]).
    struct Conn {
        profile: Profile,
        /// Kept open for the connection's lifetime: a named object loses its *name*
        /// when its last handle closes (a mapped view alone does not keep the name),
        /// and a restarted server would then create a second, unrelated mailbox.
        map: HANDLE,
        view: *mut u8,
        request_evt: HANDLE,
        reply_evt: HANDLE,
        lock: HANDLE,
    }
    unsafe impl Send for Conn {}

    impl Drop for Conn {
        fn drop(&mut self) {
            unsafe {
                UnmapViewOfFile(MEMORY_MAPPED_VIEW_ADDRESS {
                    Value: self.view as *mut _,
                });
                CloseHandle(self.map);
                CloseHandle(self.request_evt);
                CloseHandle(self.reply_evt);
                CloseHandle(self.lock);
            }
        }
    }

    fn mutex_exists(name: &str) -> bool {
        let n = cstr(name);
        unsafe {
            let h = OpenMutexA(SYNCHRONIZE, 0, n.as_ptr() as *const u8);
            if h.is_null() {
                false
            } else {
                CloseHandle(h);
                true
            }
        }
    }

    /// Is this profile's server present (any of its presence mutexes opens)?
    fn profile_alive(p: &Profile) -> bool {
        p.presence.iter().any(|n| mutex_exists(n))
    }

    impl Link for Conn {
        fn lock(&mut self, ms: u32) -> bool {
            let w = unsafe { WaitForSingleObject(self.lock, ms) };
            w == WAIT_OBJECT_0 || w == WAIT_ABANDONED
        }
        fn unlock(&mut self) {
            unsafe { ReleaseMutex(self.lock) };
        }
        fn alive(&mut self) -> bool {
            profile_alive(&self.profile)
        }
        fn reset_reply(&mut self) {
            unsafe { ResetEvent(self.reply_evt) };
        }
        fn signal_request(&mut self) {
            unsafe { SetEvent(self.request_evt) };
        }
        fn wait_reply(&mut self, ms: u32) -> bool {
            unsafe { WaitForSingleObject(self.reply_evt, ms) == WAIT_OBJECT_0 }
        }
        fn view(&mut self) -> &mut [u8] {
            unsafe { std::slice::from_raw_parts_mut(self.view, MAILBOX_SIZE) }
        }
    }

    /// The mailbox lock: `CreateMutexA(profile.lock)` — create-or-open (the server
    /// pre-creates it, so a client in another session only opens).
    unsafe fn open_lock(profile: &Profile) -> HANDLE {
        let n = cstr(profile.lock);
        CreateMutexA(std::ptr::null(), 0, n.as_ptr() as *const u8)
    }

    /// Open one profile's objects; `None` if its server is not present.
    unsafe fn open(profile: Profile) -> Option<Conn> {
        if !profile_alive(&profile) {
            return None;
        }
        let n_ram = cstr(&profile.name("FlexNet API RAM"));
        let map = OpenFileMappingA(FILE_MAP_WRITE, 0, n_ram.as_ptr() as *const u8);
        if map.is_null() {
            return None;
        }
        let view = MapViewOfFile(map, FILE_MAP_WRITE, 0, 0, MAILBOX_SIZE);
        if view.Value.is_null() {
            CloseHandle(map);
            return None;
        }
        let n_req = cstr(&profile.name("FlexNet API Request"));
        let n_rep = cstr(&profile.name("FlexNet API Reply"));
        let request_evt = OpenEventA(EVENT_MODIFY_STATE, 0, n_req.as_ptr() as *const u8);
        // Reply needs MODIFY_STATE too: we ResetEvent() it before each request.
        let reply_evt = OpenEventA(
            SYNCHRONIZE | EVENT_MODIFY_STATE,
            0,
            n_rep.as_ptr() as *const u8,
        );
        let lock = open_lock(&profile);
        if request_evt.is_null() || reply_evt.is_null() || lock.is_null() {
            UnmapViewOfFile(view);
            for h in [map, request_evt, reply_evt, lock] {
                if !h.is_null() {
                    CloseHandle(h);
                }
            }
            return None;
        }
        Some(Conn {
            profile,
            map,
            view: view.Value as *mut u8,
            request_evt,
            reply_evt,
            lock,
        })
    }

    /// Set once the app has called `ax_init`: a fresh connection (e.g. to a
    /// restarted station) then replays `ax_init` first, because the new server
    /// instance knows nothing about this client (FluxNet's server only reports its
    /// ports after a client's `ax_init`).
    static SESSION: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

    /// Mark the app session as initialised (called by the `ax_init` export).
    pub fn mark_session() {
        SESSION.store(true, std::sync::atomic::Ordering::SeqCst);
    }

    static CONN: OnceLock<Mutex<Option<Conn>>> = OnceLock::new();
    fn slot() -> &'static Mutex<Option<Conn>> {
        CONN.get_or_init(|| Mutex::new(None))
    }

    /// Set while "no server" has been logged, so the (frequently polled) probe logs
    /// the absence once per outage instead of once per API call.
    static ABSENT_LOGGED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

    /// Bumped on every successful (re)connect, so state tied to one server
    /// instance (the `axr_*` route view) knows when to reopen.
    static GENERATION: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

    fn open_any() -> Option<Conn> {
        use std::sync::atomic::Ordering::SeqCst;
        let spec = std::env::var("FLUX_FLXAPI_NAMESPACES").ok();
        for p in profile_order(spec.as_deref()) {
            if let Some(c) = unsafe { open(p) } {
                ABSENT_LOGGED.store(false, SeqCst);
                GENERATION.fetch_add(1, SeqCst);
                crate::log::line(&format!("mailbox: connected via {} profile", p.label));
                return Some(c);
            }
        }
        if !ABSENT_LOGGED.swap(true, SeqCst) {
            crate::log::line("mailbox: no FlexNet server found (no profile alive)");
        }
        None
    }

    /// Ensure a connection exists (opening one if needed). `true` = connected.
    pub fn ensure_connected() -> bool {
        let mut g = slot().lock().unwrap_or_else(|e| e.into_inner());
        if g.is_none() {
            *g = open_any();
        }
        g.is_some()
    }

    /// One mailbox call; returns the reply status (0 = failure). Reconnects once if
    /// the server went away (station restart).
    pub fn call(cmd: u8, req: &[u8], out: &mut [u8]) -> u32 {
        call_answered(cmd, req, out).unwrap_or(0)
    }

    /// One mailbox call. `Some(status)` once the server has answered (echoed our
    /// request), whatever the status; `None` if no server answered (none found,
    /// timeout, gone). Void handlers leave the status untouched, as the original
    /// kernels do, so for a void export "answered" is the only meaningful result.
    pub fn call_answered(cmd: u8, req: &[u8], out: &mut [u8]) -> Option<u32> {
        let mut g = slot().lock().unwrap_or_else(|e| e.into_inner());
        let id = unsafe { GetCurrentThreadId() };
        for attempt in 0..2 {
            if g.is_none() {
                *g = open_any();
                if let Some(conn) = g.as_mut() {
                    if cmd != AX_INIT && SESSION.load(std::sync::atomic::Ordering::SeqCst) {
                        let mut o = [0u8; 1];
                        let r = transact(conn, id, AX_INIT, &[], &mut o);
                        crate::log::line(&format!(
                            "mailbox: replayed ax_init on reconnect -> {r:?}"
                        ));
                    }
                }
            }
            let conn = g.as_mut()?;
            match transact(conn, id, cmd, req, out) {
                Ok(status) => {
                    census(cmd, status);
                    return Some(status);
                }
                Err(CallError::Gone) => {
                    crate::log::line(&format!(
                        "mailbox: cmd {cmd:#04x}: server gone (attempt {attempt}); reconnecting"
                    ));
                    *g = None; // drop the stale handles; next loop reopens
                }
                Err(CallError::Timeout) => {
                    // Alive but no answer: drop the connection anyway, so the next
                    // call re-probes the namespaces and reopens (covers a server
                    // instance we are not actually sharing a mailbox with).
                    crate::log::line(&format!(
                        "mailbox: cmd {cmd:#04x}: timeout; dropping connection"
                    ));
                    *g = None;
                    return None;
                }
            }
        }
        None
    }

    /// Opcode census for the debug log: the first answered call of each command,
    /// and the first status-0 ("not handled / failed") reply of each, are logged
    /// once per process. That shows which opcodes an app really uses, including
    /// polled or silent ones (`get_tic`, `l2_ack_monitor`), and which ones the
    /// server refuses, without flooding the log.
    fn census(cmd: u8, status: u32) {
        use std::sync::atomic::{AtomicU8, Ordering::Relaxed};
        static SEEN: [AtomicU8; 256] = [const { AtomicU8::new(0) }; 256];
        if !crate::log::enabled() {
            return;
        }
        let bit = if status == 0 { 2 } else { 1 };
        if SEEN[cmd as usize].fetch_or(bit, Relaxed) & bit == 0 {
            crate::log::line(&format!(
                "mailbox: cmd {cmd:#04x} {} (status {status})",
                if status == 0 {
                    "first status-0 reply"
                } else {
                    "first answered"
                }
            ));
        }
    }

    /// The label of the connected profile, if any (for diagnostics).
    pub fn connected_profile() -> Option<&'static str> {
        let g = slot().lock().unwrap_or_else(|e| e.into_inner());
        g.as_ref().map(|c| c.profile.label)
    }

    /// The connected profile and the connection generation (see [`GENERATION`]).
    pub fn connection() -> Option<(Profile, u64)> {
        let g = slot().lock().unwrap_or_else(|e| e.into_inner());
        g.as_ref().map(|c| {
            (
                c.profile,
                GENERATION.load(std::sync::atomic::Ordering::SeqCst),
            )
        })
    }
}

#[cfg(windows)]
pub use imp::{call, call_answered, connected_profile, connection, ensure_connected, mark_session};

// Off-Windows the DLL is never actually loaded, but keeping the surface lets the
// crate build and unit-test on any host.
#[cfg(not(windows))]
pub fn ensure_connected() -> bool {
    #[cfg(test)]
    {
        test_server::installed()
    }
    #[cfg(not(test))]
    {
        false
    }
}
#[cfg(not(windows))]
pub fn call(cmd: u8, req: &[u8], out: &mut [u8]) -> u32 {
    call_answered(cmd, req, out).unwrap_or(0)
}
#[cfg(not(windows))]
pub fn call_answered(cmd: u8, req: &[u8], out: &mut [u8]) -> Option<u32> {
    #[cfg(test)]
    if let Some(r) = test_server::call(cmd, req, out) {
        return r;
    }
    let _ = (cmd, req, out);
    None
}

/// Test-only scripted server for host builds. With one installed, every export's
/// mailbox call goes through the **real** [`transact`] (request encoding, echo
/// check, reply copy) against a simulated 1224-byte mailbox that keeps its bytes
/// between calls, like the real region. The script answers per command:
/// `Some((status, reply))` writes the reply bytes and the status; `None` acts like
/// a "no case" opcode, which echoes but leaves the status and the reply area alone.
#[cfg(all(test, not(windows)))]
pub mod test_server {
    use super::*;
    use std::cell::RefCell;

    pub type Script = Box<dyn FnMut(u8, &[u8]) -> Option<(u32, Vec<u8>)>>;

    struct State {
        script: Script,
        mb: Vec<u8>,
        log: Vec<(u8, Vec<u8>)>,
    }
    thread_local! {
        static S: RefCell<Option<State>> = const { RefCell::new(None) };
    }

    /// Install a script for this thread (replacing any previous one).
    pub fn install(script: Script) {
        let mut mb = vec![0u8; MAILBOX_SIZE];
        wr(&mut mb, OFF_READY, READY_MARKER);
        S.with(|s| {
            *s.borrow_mut() = Some(State {
                script,
                mb,
                log: Vec::new(),
            })
        });
    }
    pub fn uninstall() {
        S.with(|s| *s.borrow_mut() = None);
    }
    pub fn installed() -> bool {
        S.with(|s| s.borrow().is_some())
    }
    /// The `(cmd, request bytes as passed by the export)` of every call since the
    /// last `take_log`.
    pub fn take_log() -> Vec<(u8, Vec<u8>)> {
        S.with(|s| {
            s.borrow_mut()
                .as_mut()
                .map(|st| std::mem::take(&mut st.log))
                .unwrap_or_default()
        })
    }

    struct ScriptLink<'a> {
        st: &'a mut State,
        signalled: bool,
    }
    impl Link for ScriptLink<'_> {
        fn lock(&mut self, _ms: u32) -> bool {
            true
        }
        fn unlock(&mut self) {}
        fn alive(&mut self) -> bool {
            true
        }
        fn reset_reply(&mut self) {
            self.signalled = false;
        }
        fn signal_request(&mut self) {
            let mb = &mut self.st.mb;
            let id = rd(mb, OFF_REQ_ID);
            let cmd = rd(mb, OFF_CMD) as u8;
            let req = mb[REQ_OFF..REQ_OFF + DATA_MAX].to_vec();
            if let Some((status, data)) = (self.st.script)(cmd, &req) {
                let n = data.len().min(DATA_MAX);
                mb[REPLY_OFF..REPLY_OFF + n].copy_from_slice(&data[..n]);
                wr(mb, OFF_STATUS, status);
            }
            wr(mb, OFF_ACK_ID, id);
            wr(mb, OFF_CMD_ECHO, cmd as u32);
            wr(mb, OFF_CMD, 0);
            self.signalled = true;
        }
        fn wait_reply(&mut self, _ms: u32) -> bool {
            std::mem::take(&mut self.signalled)
        }
        fn view(&mut self) -> &mut [u8] {
            &mut self.st.mb
        }
    }

    /// `None` = no script installed; `Some(None)` = installed but no answer.
    pub fn call(cmd: u8, req: &[u8], out: &mut [u8]) -> Option<Option<u32>> {
        S.with(|s| {
            let mut g = s.borrow_mut();
            let st = g.as_mut()?;
            st.log.push((cmd, req.to_vec()));
            let mut link = ScriptLink {
                st,
                signalled: false,
            };
            Some(transact(&mut link, 1, cmd, req, out).ok())
        })
    }
}
#[cfg(not(windows))]
pub fn connected_profile() -> Option<&'static str> {
    None
}
#[cfg(not(windows))]
pub fn mark_session() {}

#[cfg(test)]
mod tests {
    use super::*;

    /// A simulated server behind the [`Link`] trait.
    struct Sim {
        mb: Vec<u8>,
        alive: bool,
        locked: bool,
        reply_signalled: bool,
        /// Server answers the pending request after this many wait slices (None = never).
        answer_after: Option<u32>,
        slices: u32,
        /// Reply bytes + status the server will write.
        reply: (u32, Vec<u8>),
        /// Inject: die after this many slices.
        die_after: Option<u32>,
        resets: u32,
    }

    impl Sim {
        fn new() -> Self {
            let mut mb = vec![0u8; MAILBOX_SIZE];
            wr(&mut mb, OFF_READY, READY_MARKER);
            Sim {
                mb,
                alive: true,
                locked: false,
                reply_signalled: false,
                answer_after: Some(1),
                slices: 0,
                reply: (1, b"OK".to_vec()),
                die_after: None,
                resets: 0,
            }
        }
        fn server_complete(&mut self) {
            let id = rd(&self.mb, OFF_REQ_ID);
            let cmd = rd(&self.mb, OFF_CMD);
            let (st, data) = self.reply.clone();
            self.mb[REPLY_OFF..REPLY_OFF + data.len()].copy_from_slice(&data);
            wr(&mut self.mb, OFF_ACK_ID, id);
            wr(&mut self.mb, OFF_CMD_ECHO, cmd);
            wr(&mut self.mb, OFF_STATUS, st);
            wr(&mut self.mb, OFF_CMD, 0);
            self.reply_signalled = true;
        }
    }

    impl Link for Sim {
        fn lock(&mut self, _ms: u32) -> bool {
            assert!(!self.locked);
            self.locked = true;
            true
        }
        fn unlock(&mut self) {
            assert!(self.locked);
            self.locked = false;
        }
        fn alive(&mut self) -> bool {
            self.alive
        }
        fn reset_reply(&mut self) {
            self.resets += 1;
            self.reply_signalled = false;
        }
        fn signal_request(&mut self) {}
        fn wait_reply(&mut self, _ms: u32) -> bool {
            self.slices += 1;
            if let Some(d) = self.die_after {
                if self.slices >= d {
                    self.alive = false;
                }
            }
            if self.answer_after == Some(self.slices) && self.alive {
                self.server_complete();
            }
            std::mem::take(&mut self.reply_signalled)
        }
        fn view(&mut self) -> &mut [u8] {
            &mut self.mb
        }
    }

    #[test]
    fn normal_call_returns_status_and_reply() {
        let mut s = Sim::new();
        let mut out = [0u8; 2];
        assert_eq!(transact(&mut s, 42, 0x03, &[], &mut out), Ok(1));
        assert_eq!(&out, b"OK");
        assert!(!s.locked, "lock released");
        assert_eq!(s.resets, 1, "stale signals dropped before the request");
    }

    #[test]
    fn stray_reply_signal_is_not_taken_as_our_reply() {
        // F3: a left-over Reply signal + the previous (completed) header in the
        // mailbox must not complete the new call. The server answers 3 slices later.
        let mut s = Sim::new();
        s.reply_signalled = true; // stray signal from an earlier, abandoned call
        wr(&mut s.mb, OFF_ACK_ID, 7); // stale header of someone else's call
        wr(&mut s.mb, OFF_CMD_ECHO, 0x36);
        wr(&mut s.mb, OFF_STATUS, 1);
        s.answer_after = Some(3);
        let mut out = [0u8; 1];
        assert_eq!(transact(&mut s, 42, 0x36, &[], &mut out), Ok(1));
        assert!(s.slices >= 3, "kept waiting for our own reply");
    }

    #[test]
    fn stray_signal_after_reset_is_ignored_until_real_reply() {
        // A signal arriving mid-wait without a completed header (cmd still set).
        struct Spurious(Sim);
        impl Link for Spurious {
            fn lock(&mut self, ms: u32) -> bool {
                self.0.lock(ms)
            }
            fn unlock(&mut self) {
                self.0.unlock()
            }
            fn alive(&mut self) -> bool {
                self.0.alive()
            }
            fn reset_reply(&mut self) {
                self.0.reset_reply()
            }
            fn signal_request(&mut self) {}
            fn wait_reply(&mut self, ms: u32) -> bool {
                let real = self.0.wait_reply(ms);
                real || self.0.slices == 1 // spurious wake-up on slice 1
            }
            fn view(&mut self) -> &mut [u8] {
                self.0.view()
            }
        }
        let mut s = Spurious(Sim::new());
        s.0.answer_after = Some(4);
        let mut out = [0u8; 2];
        assert_eq!(transact(&mut s, 9, 0x1E, &[0], &mut out), Ok(1));
        assert_eq!(s.0.slices, 4);
    }

    #[test]
    fn mismatched_ack_id_keeps_waiting() {
        let mut mb = vec![0u8; MAILBOX_SIZE];
        write_request(&mut mb, 5, 0x0B, &[1, 0]);
        wr(&mut mb, OFF_CMD, 0);
        wr(&mut mb, OFF_ACK_ID, 6); // someone else's id
        wr(&mut mb, OFF_CMD_ECHO, 0x0B);
        assert!(!reply_complete(&mb, 5, 0x0B));
        wr(&mut mb, OFF_ACK_ID, 5);
        assert!(reply_complete(&mb, 5, 0x0B));
        wr(&mut mb, OFF_CMD_ECHO, 0x0C);
        assert!(!reply_complete(&mb, 5, 0x0B), "cmd echo must match");
    }

    #[test]
    fn dead_server_is_reported_gone_fast() {
        let mut s = Sim::new();
        s.answer_after = None;
        s.die_after = Some(2);
        let mut out = [0u8; 1];
        assert_eq!(
            transact(&mut s, 1, 0x03, &[], &mut out),
            Err(CallError::Gone)
        );
        assert!(s.slices <= 2, "no full timeout when the server died");
        assert!(!s.locked);
    }

    #[test]
    fn absent_server_or_not_ready_is_gone() {
        let mut s = Sim::new();
        s.alive = false;
        assert_eq!(
            transact(&mut s, 1, 0x03, &[], &mut []),
            Err(CallError::Gone)
        );
        let mut s = Sim::new();
        wr(&mut s.mb, OFF_READY, 0);
        assert_eq!(
            transact(&mut s, 1, 0x03, &[], &mut []),
            Err(CallError::Gone)
        );
    }

    #[test]
    fn alive_but_silent_server_times_out() {
        let mut s = Sim::new();
        s.answer_after = None;
        assert_eq!(
            transact(&mut s, 1, 0x03, &[], &mut []),
            Err(CallError::Timeout)
        );
        assert_eq!(s.slices, CALL_TIMEOUT_MS / SLICE_MS);
    }

    #[test]
    fn failed_status_leaves_out_untouched() {
        let mut s = Sim::new();
        s.reply = (0, b"XX".to_vec());
        let mut out = [9u8; 2];
        assert_eq!(transact(&mut s, 1, 0x27, &[], &mut out), Ok(0));
        assert_eq!(out, [9, 9]);
    }

    #[test]
    fn request_layout() {
        let mut mb = vec![0u8; MAILBOX_SIZE];
        wr(&mut mb, OFF_ACK_ID, 77);
        write_request(&mut mb, 0x1234, 0x19, &[5, 0x10, 0x00]);
        assert_eq!(rd(&mb, OFF_REQ_ID), 0x1234);
        assert_eq!(rd(&mb, OFF_CMD), 0x19);
        assert_eq!(rd(&mb, OFF_ACK_ID), 0, "echo fields cleared");
        assert_eq!(&mb[REQ_OFF..REQ_OFF + 3], &[5, 0x10, 0x00]);
    }

    #[test]
    fn profile_order_default_and_overrides() {
        let all = vec![NT, GLOBAL_LEGACY, LOCAL];
        assert_eq!(profile_order(None), all);
        assert_eq!(profile_order(Some("")), all);
        assert_eq!(
            profile_order(Some("local,global")),
            vec![LOCAL, NT, GLOBAL_LEGACY]
        );
        assert_eq!(profile_order(Some(" Legacy ")), vec![LOCAL]);
        assert_eq!(profile_order(Some("nt,nt,bogus")), vec![NT]);
        assert_eq!(profile_order(Some("global-legacy")), vec![GLOBAL_LEGACY]);
    }

    /// The names must match the server's `sidecar/flux_flexapi/src/names.rs`.
    #[test]
    fn profile_names_match_the_server_contract() {
        assert_eq!(NT.presence, &["Global\\FlexNet Kernel"]);
        assert_eq!(NT.lock, "Global\\FlexNet API Lock", "2002 client's lock");
        assert_eq!(NT.name("FlexNet API RAM"), "Global\\FlexNet API RAM");
        assert_eq!(GLOBAL_LEGACY.presence, &["Global\\FlexNet-Controller"]);
        assert_eq!(GLOBAL_LEGACY.lock, "Global\\FlexNet API Mutex");
        assert_eq!(LOCAL.presence, &["FlexNet-Controller"], "hyphen, verified");
        assert_eq!(LOCAL.lock, "FlexNet API Mutex");
        assert_eq!(LOCAL.name("FlexNet API RAM"), "FlexNet API RAM");
        // Route section and mutex (names.rs route_section / the route mutex).
        assert_eq!(NT.routes, "Global\\FlexNet AX25 routes", "2002 client");
        assert_eq!(GLOBAL_LEGACY.routes, "Global\\flexnet_routes");
        assert_eq!(LOCAL.routes, "flexnet_routes", "2000 client");
        assert_eq!(LOCAL.route_mutex, "FlexNet AX.25 Routes");
        assert_eq!(NT.route_mutex, "Global\\FlexNet AX.25 Routes");
        for p in DEFAULT_ORDER {
            assert!(p.lock.starts_with(p.prefix), "{}: one prefix", p.label);
            assert!(p.presence.iter().all(|n| n.starts_with(p.prefix)));
            assert!(p.routes.starts_with(p.prefix) && p.route_mutex.starts_with(p.prefix));
        }
    }
}
