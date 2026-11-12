//! Clean-room `Flxapi32.dll` — the FlexNet **client** API DLL.
//!
//! FlexNet client apps (Paxon, flextalk, FLEXCTL) `LoadLibrary` this DLL and
//! `GetProcAddress` a set of `__cdecl` exports, which reach the kernel over the
//! `FlexNet API RAM` shared-memory mailbox. FluxNet's `flux_flexapi` sidecar is the
//! **server** end; this DLL is the matching **client** — so an app loads *this* and
//! reaches the FluxNet core with **no proprietary FlexNet code on the machine**.
//! See [`mailbox`] for the transport and README.md for the loader/registry contract.
//!
//! Built 32-bit (`i686-pc-windows-msvc`) — it is loaded into 32-bit client processes.
//!
//! ## What each export does
//! Every export reproduces the **2000-build wrapper** byte for byte on the NT
//! (shared-memory) path: the same command number, request layout and size, reply
//! size, and the same local post-processing (pointer fix-ups, caches), compatible
//! with the original exports' observable behaviour. Pure local helpers live in
//! [`codec`] (unit-tested).
//!
//! The `axr_*` route family works on the shared route region locally, as the
//! original does (see [`axr`]). FluxNet's server publishes that region. The
//! original's side effects are reproduced: `build_frame`'s `frame_update_route`,
//! and `l2_get_sabm`/`l2_get_ui`'s `axr_store_route`.
//! Win9x-only calls (`drvsegs`, `device_vector`, `nodpl`) return 0 as the original
//! does on NT.

#![allow(non_snake_case)]
// FFI: every export is called from C with caller-owned pointers; marking them
// `unsafe extern` would not change the ABI or the contract, so allow the lint.
#![allow(clippy::not_unsafe_ptr_arg_deref)]
// Several exports must keep a C-shaped signature (8 vararg slots, u16 params).
#![allow(clippy::too_many_arguments)]

mod axr;
mod codec;
mod log;
mod mailbox;
// Host-only: drives the exports through mailbox::test_server.
#[cfg(all(test, not(windows)))]
mod vectors_test;

use codec::{desc, FRAME_LEN};
use std::cell::UnsafeCell;

/// Log one line when the debug log is on (formatting is skipped otherwise).
macro_rules! trace {
    ($($t:tt)*) => {
        if log::enabled() {
            log::line(&format!($($t)*));
        }
    };
}

/// Log a polled value only when it differs from the last one logged for `key`
/// (Paxon polls `ch_active`, `l2_stat`, `l2_get_sabm`, … many times a second).
fn trace_changed(key: String, value: u32, line: impl FnOnce() -> String) {
    if !log::enabled() {
        return;
    }
    use std::collections::HashMap;
    use std::sync::{Mutex, OnceLock};
    static LAST: OnceLock<Mutex<HashMap<String, u32>>> = OnceLock::new();
    let mut m = LAST
        .get_or_init(|| Mutex::new(HashMap::new()))
        .lock()
        .unwrap_or_else(|e| e.into_inner());
    if m.insert(key, value) != Some(value) {
        log::line(&line());
    }
}

// --- buffers behind pointer-returning exports ----------------------------------------

/// Per-thread reply buffers. The original returns pointers into a per-thread block
/// that the caller consumes before the next call of the same kind.
struct Bufs {
    ver: [u8; 128],
    ident: [u8; 20],
    l1ver: [u8; 20],
    mh: [u8; 20],
    stat: [u8; 40],
    i: [u8; 320],
    f: [u8; FRAME_LEN],
    ui: [u8; 0x18C],
    cfg: [u8; 320],
    mc: [u8; 40],
}

thread_local! {
    static BUFS: UnsafeCell<Bufs> = const {
        UnsafeCell::new(Bufs {
            ver: [0; 128],
            ident: [0; 20],
            l1ver: [0; 20],
            mh: [0; 20],
            stat: [0; 40],
            i: [0; 320],
            f: [0; FRAME_LEN],
            ui: [0; 0x18C],
            cfg: [0; 320],
            mc: [0; 40],
        })
    };
}

/// Run `f` on this thread's buffers and return the pointer it yields.
fn with_bufs<R>(f: impl FnOnce(&mut Bufs) -> R) -> R {
    BUFS.with(|c| f(unsafe { &mut *c.get() }))
}

/// A process-wide static the original keeps in `.data` (monitor cache, param area).
struct SyncCell<T>(UnsafeCell<T>);
unsafe impl<T> Sync for SyncCell<T> {}

/// `l2_get_monitor` cache: one static record + a flag, as in the original (set by a
/// successful fetch, cleared by `l2_ack/clr_monitor`).
struct Monitor {
    cached: bool,
    rec: [u8; 0x196],
}
static MONITOR: SyncCell<Monitor> = SyncCell(UnsafeCell::new(Monitor {
    cached: false,
    rec: [0; 0x196],
}));
static PARAM_AREA: SyncCell<[u8; 512]> = SyncCell(UnsafeCell::new([0; 512]));

// --- helpers -----------------------------------------------------------------------------

/// One mailbox call; `true` = success (status nonzero, reply copied into `out`).
fn call(cmd: u8, req: &[u8], out: &mut [u8]) -> bool {
    mailbox::call(cmd, req, out) != 0
}

/// One mailbox call for a **void** export; `true` = the server answered. A void
/// handler leaves the status untouched (as the original kernels do), so the status
/// says nothing here and must not be logged as a failure.
fn call_void(cmd: u8, req: &[u8]) -> bool {
    mailbox::call_answered(cmd, req, &mut []).is_some()
}

/// Bytes of a NUL-terminated C string (without the NUL), bounded.
unsafe fn cbytes(p: *const u8, max: usize) -> Vec<u8> {
    let mut v = Vec::new();
    if p.is_null() {
        return v;
    }
    let mut i = 0;
    while i < max {
        let c = *p.add(i);
        if c == 0 {
            break;
        }
        v.push(c);
        i += 1;
    }
    v
}

/// Copy `n` bytes from a caller pointer (null → zeros).
unsafe fn read_n(p: *const u8, n: usize) -> Vec<u8> {
    if p.is_null() {
        return vec![0; n];
    }
    std::slice::from_raw_parts(p, n).to_vec()
}

fn u16le(b: &[u8]) -> u16 {
    u16::from_le_bytes([b[0], b[1]])
}

/// Format with `wvsprintfA` (as `l2_printf`/`flxdbg` do) from 8 cdecl vararg slots.
unsafe fn vformat(fmt: *const u8, args: &[usize; 8]) -> Vec<u8> {
    #[cfg(windows)]
    {
        let mut buf = [0u8; 1025];
        let n = windows_sys::Win32::UI::WindowsAndMessaging::wvsprintfA(
            buf.as_mut_ptr(),
            fmt,
            args.as_ptr() as *const _,
        );
        buf[..n.clamp(0, 1024) as usize].to_vec()
    }
    #[cfg(not(windows))]
    {
        let _ = args;
        cbytes(fmt, 1024)
    }
}

// ---- session -------------------------------------------------------------------------------

/// `char ax_init(void)` (cmd 0x36) — connect to the kernel; nonzero = present.
///
/// Deliberately **not** mirrored from the 2002 client: its `ax_init` does
/// `FindWindowA("FlexNet Control")` and, without that window, launches
/// `flexctl.exe` and waits 30 s. This shim
/// finds the server by its presence mutex in every profile instead (see
/// [`mailbox`]). `FindWindowA` only sees the caller's desktop, so it would fail
/// for a station in session 0 that the mutex probe reaches, and there is no
/// `flexctl.exe` to launch. FluxNet's server owns the window for the *original*
/// 2002 DLL's sake, not for this one.
#[no_mangle]
pub extern "C" fn ax_init() -> u32 {
    let r = if !mailbox::ensure_connected() {
        0
    } else {
        let mut out = [0u8; 1];
        if mailbox::call(0x36, &[], &mut out) != 0 {
            if out[0] != 0 {
                out[0] as u32
            } else {
                1
            }
        } else {
            0
        }
    };
    if r != 0 {
        mailbox::mark_session();
    }
    log::line(&format!(
        "ax_init() -> {r} (profile {})",
        mailbox::connected_profile().unwrap_or("none")
    ));
    r
}

/// `void ax_exit(void)` (cmd 0x01).
#[no_mangle]
pub extern "C" fn ax_exit() {
    let answered = call_void(0x01, &[]);
    trace!("ax_exit() answered={answered}");
}

/// `void appl_watchdog(u16)` (cmd 0x0E, `{u16}`).
#[no_mangle]
pub extern "C" fn appl_watchdog(v: u16) {
    let answered = call_void(0x0E, &v.to_le_bytes());
    trace!("appl_watchdog({v}) answered={answered}");
}

/// `char *l2_version(void)` (cmd 0x03) — the kernel version string Paxon shows as
/// "PC/FlexNet Kernel Version %s". Falls back to a static string if unanswered.
#[no_mangle]
pub extern "C" fn l2_version() -> *const u8 {
    let mut out = [0u8; 120];
    let bytes: Vec<u8> = if call(0x03, &[], &mut out) {
        let end = out.iter().position(|&b| b == 0).unwrap_or(out.len());
        out[..end].to_vec()
    } else {
        b"FluxNet".to_vec()
    };
    trace!("l2_version() -> \"{}\"", log::bytes(&bytes));
    with_bufs(|b| {
        let n = bytes.len().min(b.ver.len() - 1);
        b.ver[..n].copy_from_slice(&bytes[..n]);
        b.ver[n] = 0;
        b.ver.as_ptr()
    })
}

// ---- frames / connect ----------------------------------------------------------------------

/// `void build_frame(u8 *out96, char *call, char *path)` (cmd 0x14):
/// request = `call \0 path \0` in 256 bytes (own call, then "PEER [V|VIA] [port]
/// digis"); reply = the 96-byte FRAME descriptor, copied into `out96`.
#[no_mangle]
pub extern "C" fn build_frame(out: *mut u8, mycall: *const u8, path: *const u8) {
    let (a, b) = unsafe { (cbytes(mycall, 255), cbytes(path, 255)) };
    let req = codec::two_strings(&a, &b, 0x100);
    let mut d = [0u8; FRAME_LEN];
    let ok = call(0x14, &req, &mut d);
    if ok && !out.is_null() {
        unsafe { std::ptr::copy_nonoverlapping(d.as_ptr(), out, FRAME_LEN) };
    }
    // As the original: apply the route table to the descriptor,
    // whatever the call returned.
    frame_update_route(out);
    trace!(
        "build_frame(\"{}\", \"{}\") ok={ok} peer=\"{}\" own=\"{}\" port={} digis={}",
        log::bytes(&a),
        log::bytes(&b),
        log::bytes(&codec::strcall(&d[desc::PEER..desc::PEER + 7])),
        log::bytes(&codec::strcall(&d[desc::OWN..desc::OWN + 7])),
        d[desc::PORT],
        d[desc::DIGI_COUNT]
    );
}

/// `u16 l2_init_qso(FRAME*, u8 mode)` (cmd 0x16, `{desc[96]; u8 mode}` = 99 B).
#[no_mangle]
pub extern "C" fn l2_init_qso(d: *const u8, mode: u8) -> u16 {
    let mut req = unsafe { read_n(d, FRAME_LEN) };
    req.push(mode);
    let mut out = [0u8; 2];
    let q = if call(0x16, &req, &mut out) {
        u16le(&out)
    } else {
        0
    };
    trace!("l2_init_qso(mode={mode}) -> {q}");
    q
}

/// `u8 check_node(void)` (cmd 0x27) — node mode on? (0 for a plain station).
#[no_mangle]
pub extern "C" fn check_node() -> u8 {
    let mut out = [0u8; 1];
    let r = if call(0x27, &[], &mut out) { out[0] } else { 0 };
    trace!("check_node() -> {r}");
    r
}

/// `u16 l2_fconnect(FRAME*)`: refuse when node mode is on and the
/// port is not 0x10; else `l2_init_qso(desc, 1)` then `l2_bef(1, qso)` (the
/// original issues the `l2_bef` even for qso 0).
#[no_mangle]
pub extern "C" fn l2_fconnect(d: *const u8) -> u16 {
    if d.is_null() {
        return 0;
    }
    if check_node() != 0 && unsafe { *d.add(desc::PORT) } != 0x10 {
        trace!("l2_fconnect: refused (node mode, port != 0x10)");
        return 0;
    }
    let q = l2_init_qso(d, 1);
    l2_bef(1, q);
    trace!("l2_fconnect() -> {q}");
    q
}

/// `u16 l2_connect(char *call, char *path)`: `build_frame` into a
/// local descriptor, then `l2_fconnect`.
#[no_mangle]
pub extern "C" fn l2_connect(mycall: *const u8, path: *const u8) -> u16 {
    let mut d = [0u8; FRAME_LEN];
    build_frame(d.as_mut_ptr(), mycall, path);
    l2_fconnect(d.as_ptr())
}

/// `u16 l2_get_qnum(FRAME*)` (cmd 0x18, `{desc[96]}`) — existing QSO for a path.
#[no_mangle]
pub extern "C" fn l2_get_qnum(d: *const u8) -> u16 {
    let req = unsafe { read_n(d, FRAME_LEN) };
    let mut out = [0u8; 2];
    let q = if call(0x18, &req, &mut out) {
        u16le(&out)
    } else {
        0
    };
    trace!("l2_get_qnum() -> {q}");
    q
}

/// `void l2_bef(u8 func, u16 val)` (cmd 0x19, `{u8 func; u16 val}` in 16 B) — link
/// control (1 connect, 2 accept, 3 refuse/DM, 5 disconnect, …).
#[no_mangle]
pub extern "C" fn l2_bef(func: u8, val: u16) {
    let mut req = [0u8; 16];
    req[0] = func;
    req[1..3].copy_from_slice(&val.to_le_bytes());
    let answered = call_void(0x19, &req);
    trace!("l2_bef(func={func}, qso={val}) answered={answered}");
}

/// `void l2_resp_dm(FRAME*)` (cmd 0x1B, descriptor in a 512-byte request).
#[no_mangle]
pub extern "C" fn l2_resp_dm(d: *const u8) {
    let mut req = unsafe { read_n(d, FRAME_LEN) };
    req.resize(0x200, 0);
    let answered = call_void(0x1B, &req);
    trace!("l2_resp_dm() answered={answered}");
}

/// `u16 l2_check_path(char *src, char *dst)` (cmd 0x04): request
/// `src \0 dst \0` in 512 bytes; reply `u16`.
#[no_mangle]
pub extern "C" fn l2_check_path(src: *const u8, dst: *const u8) -> u16 {
    let (a, b) = unsafe { (cbytes(src, 255), cbytes(dst, 255)) };
    let req = codec::two_strings(&a, &b, 0x200);
    let mut out = [0u8; 2];
    let r = if call(0x04, &req, &mut out) {
        u16le(&out)
    } else {
        0
    };
    trace!(
        "l2_check_path(\"{}\", \"{}\") -> {r}",
        log::bytes(&a),
        log::bytes(&b)
    );
    r
}

// ---- sending -------------------------------------------------------------------------------

/// `u8 l2_ialloc(u16 qso, u16 len)` (cmd 0x08, `{u16 qso; u16 len}` in 16 B).
#[no_mangle]
pub extern "C" fn l2_ialloc(qso: u16, len: u16) -> u8 {
    let mut req = [0u8; 16];
    req[0..2].copy_from_slice(&qso.to_le_bytes());
    req[2..4].copy_from_slice(&len.to_le_bytes());
    let mut out = [0u8; 1];
    let r = if call(0x08, &req, &mut out) {
        out[0]
    } else {
        0
    };
    trace!("l2_ialloc(qso={qso}, len={len}) -> {r}");
    r
}

/// `void l2_send_frame(u16 qso, void *rec)` (cmd 0x17): request
/// `{u16 qso; 259 bytes of the caller's record}` in a 1024-byte buffer.
#[no_mangle]
pub extern "C" fn l2_send_frame(qso: u16, rec: *const u8) {
    let mut req = qso.to_le_bytes().to_vec();
    req.extend_from_slice(&unsafe { read_n(rec, 259) });
    req.resize(0x400, 0);
    let answered = call_void(0x17, &req);
    trace!(
        "l2_send_frame(qso={qso}, rec[0..8]={}) answered={answered}",
        log::bytes(&req[2..10])
    );
}

/// `void l2_send_char(u16 qso, u8 ch)` (cmd 0x0A, `{u16 qso; u8 ch}` in 16 B).
#[no_mangle]
pub extern "C" fn l2_send_char(qso: u16, ch: u8) {
    let mut req = [0u8; 16];
    req[0..2].copy_from_slice(&qso.to_le_bytes());
    req[2] = ch;
    let answered = call_void(0x0A, &req);
    trace!("l2_send_char(qso={qso}, {ch:#04x}) answered={answered}");
}

/// `void l2_puts(u16 qso, char *str)` (cmd 0x09): request
/// `{u16 qso; str \0}`, `inlen = strlen + 3`.
#[no_mangle]
pub extern "C" fn l2_puts(qso: u16, s: *const u8) {
    let text = unsafe { cbytes(s, 0x3FD) };
    let mut req = qso.to_le_bytes().to_vec();
    req.extend_from_slice(&text);
    req.push(0);
    let answered = call_void(0x09, &req);
    trace!(
        "l2_puts(qso={qso}, \"{}\") answered={answered}",
        log::bytes(&text)
    );
}

/// `void l2_printf(u16 qso, char *fmt, …)`: `wvsprintfA` into 1024 B,
/// then `l2_puts`. The varargs are read as 8 cdecl stack slots (`wsprintf` has no
/// floating-point formats, so every argument is one machine word).
#[no_mangle]
pub extern "C" fn l2_printf(
    qso: u16,
    fmt: *const u8,
    a0: usize,
    a1: usize,
    a2: usize,
    a3: usize,
    a4: usize,
    a5: usize,
    a6: usize,
    a7: usize,
) {
    let mut text = unsafe { vformat(fmt, &[a0, a1, a2, a3, a4, a5, a6, a7]) };
    text.push(0);
    l2_puts(qso, text.as_ptr());
}

/// `void l2_set_pid(u16 qso, u8 pid)` (cmd 0x1C, `{u16 qso; u8 pid}` in 16 B).
#[no_mangle]
pub extern "C" fn l2_set_pid(qso: u16, pid: u8) {
    let mut req = [0u8; 16];
    req[0..2].copy_from_slice(&qso.to_le_bytes());
    req[2] = pid;
    let answered = call_void(0x1C, &req);
    trace!("l2_set_pid(qso={qso}, {pid:#04x}) answered={answered}");
}

/// `u8 l2_tx_frame(FRAME*)` (cmd 0x15): the descriptor with the
/// payload (pointer +0x20, length +0x1e, ≤ 600) inlined at +0x60; reply `u8 ok`.
#[no_mangle]
pub extern "C" fn l2_tx_frame(d: *const u8) -> u8 {
    if d.is_null() {
        return 0;
    }
    let head = unsafe { read_n(d, FRAME_LEN) };
    let len = u16le(&head[desc::LEN..]) as usize;
    let ptr = u32::from_le_bytes(head[desc::PTR..desc::PTR + 4].try_into().unwrap()) as usize;
    let payload = if len > 0 && len <= 600 && ptr != 0 {
        unsafe { read_n(ptr as *const u8, len) }
    } else {
        Vec::new()
    };
    let mut req = codec::tx_frame_request(&head, &payload);
    req.resize(0x400, 0);
    let mut out = [0u8; 1];
    let r = if call(0x15, &req, &mut out) {
        out[0]
    } else {
        0
    };
    trace!(
        "l2_tx_frame(port={} pid={:#04x} len={len}) -> {r}",
        head[desc::PORT],
        head[desc::PID]
    );
    r
}

/// `u8 l2_send_f(FRAME*)`: refused in node mode unless port 0x10,
/// else `l2_tx_frame`.
#[no_mangle]
pub extern "C" fn l2_send_f(d: *const u8) -> u8 {
    if d.is_null() {
        return 0;
    }
    if check_node() != 0 && unsafe { *d.add(desc::PORT) } != 0x10 {
        trace!("l2_send_f: refused (node mode, port != 0x10)");
        return 0;
    }
    l2_tx_frame(d)
}

/// `void l2_send_ui(char *call, char *path, u8 pid, u8 flag, u16 len, void *data)`:
/// `build_frame`, set the UI fields, `l2_send_f`.
#[no_mangle]
pub extern "C" fn l2_send_ui(
    mycall: *const u8,
    path: *const u8,
    pid: u8,
    flag: u8,
    len: u16,
    data: *const u8,
) {
    let mut d = [0u8; FRAME_LEN];
    build_frame(d.as_mut_ptr(), mycall, path);
    codec::set_ui_fields(&mut d, pid, flag, len, data as usize as u32);
    let r = l2_send_f(d.as_ptr());
    trace!("l2_send_ui(pid={pid:#04x}, flag={flag}, len={len}) -> {r}");
}

// ---- receiving -------------------------------------------------------------------------------

/// `void *l2_get_i(u16 qso)` (cmd 0x0B, `{u16}` → 320-byte record `{u16 len; u8 PID;
/// info@3}`), or NULL.
#[no_mangle]
pub extern "C" fn l2_get_i(qso: u16) -> *const u8 {
    let mut out = [0u8; 320];
    let ok = call(0x0B, &qso.to_le_bytes(), &mut out);
    let len = u16le(&out);
    // Defensive (not in the original): a "success" with an empty record would make
    // a draining loop (`while (p = l2_get_i(q)) …`, as Paxon does) spin forever, so
    // treat it as "nothing queued". (FluxNet's server answered status 1 on an empty
    // queue.)
    let ok = ok && len != 0;
    trace_changed(format!("l2_get_i/{qso}"), ok as u32, || {
        format!(
            "l2_get_i(qso={qso}) -> {}",
            if ok { "record" } else { "NULL" }
        )
    });
    if ok {
        trace!(
            "l2_get_i(qso={qso}) len={len} pid={:#04x} info=\"{}\"",
            out[2],
            log::bytes(&out[3..3 + (len as usize).min(96)])
        );
    }
    if !ok {
        return std::ptr::null();
    }
    with_bufs(|b| {
        b.i = out;
        b.i.as_ptr()
    })
}

/// `void *l2_get_f(u16 qso)` (cmd 0x0C → 96-byte descriptor; the copy's +0x1e/+0x20
/// are zeroed, as in the original), or NULL.
#[no_mangle]
pub extern "C" fn l2_get_f(qso: u16) -> *const u8 {
    let mut out = [0u8; FRAME_LEN];
    let ok = call(0x0C, &qso.to_le_bytes(), &mut out);
    trace!(
        "l2_get_f(qso={qso}) ok={ok} peer=\"{}\" own=\"{}\"",
        log::bytes(&codec::strcall(&out[desc::PEER..desc::PEER + 7])),
        log::bytes(&codec::strcall(&out[desc::OWN..desc::OWN + 7]))
    );
    if !ok {
        return std::ptr::null();
    }
    out[desc::LEN..desc::LEN + 2].fill(0);
    out[desc::PTR..desc::PTR + 4].fill(0);
    with_bufs(|b| {
        b.f = out;
        b.f.as_ptr()
    })
}

/// `u16 l2_get_sabm(char *call)` (cmd 0x05, `call \0` → `u16 qso`, 0 = none) — poll
/// for an incoming connect. (The original then learns the reverse route via
/// `l2_get_f` + `axr_store_route`; the route part is not implemented.)
#[no_mangle]
pub extern "C" fn l2_get_sabm(mycall: *const u8) -> u16 {
    let mut req = unsafe { cbytes(mycall, 255) };
    req.push(0);
    let mut out = [0u8; 2];
    let q = if call(0x05, &req, &mut out) {
        u16le(&out)
    } else {
        0
    };
    // As the original: on a hit, learn the caller's path from the
    // QSO's descriptor (`axr_store_route(l2_get_f(qso), 0, learned, 0)`).
    if q != 0 {
        axr_store_route(l2_get_f(q), 0, axr::LEARNED, 0);
    }
    trace_changed(
        format!("l2_get_sabm/{}", log::bytes(&req)),
        q as u32,
        || {
            format!(
                "l2_get_sabm(\"{}\") -> {q}",
                log::bytes(&req[..req.len() - 1])
            )
        },
    );
    q
}

/// `void *l2_get_ui(char *call)` (cmd 0x07): reply 396 bytes = FRAME
/// descriptor + payload at +0x60; when +0x1e is nonzero the copy's +0x20 is pointed
/// at that payload. NULL when nothing is queued.
#[no_mangle]
pub extern "C" fn l2_get_ui(mycall: *const u8) -> *const u8 {
    let mut req = unsafe { cbytes(mycall, 255) };
    req.push(0);
    let mut out = [0u8; 0x18C];
    if !call(0x07, &req, &mut out) {
        return std::ptr::null();
    }
    let p = with_bufs(|b| {
        b.ui = out;
        let base = b.ui.as_mut_ptr();
        if u16le(&b.ui[desc::LEN..]) != 0 {
            let payload = unsafe { base.add(FRAME_LEN) } as usize as u32;
            b.ui[desc::PTR..desc::PTR + 4].copy_from_slice(&payload.to_le_bytes());
        }
        base as *const u8
    });
    // As the original: learn the sender's path from the record
    // (`axr_store_route(rec, 1, learned, 0)`).
    axr_store_route(p, 1, axr::LEARNED, 0);
    trace!(
        "l2_get_ui(\"{}\") len={} peer=\"{}\"",
        log::bytes(&req[..req.len() - 1]),
        u16le(&out[desc::LEN..]),
        log::bytes(&codec::strcall(&out[desc::PEER..desc::PEER + 7]))
    );
    p
}

// ---- status / channels -----------------------------------------------------------------------

/// `u16 l2_stat(u8 func, u16 val)` (cmd 0x1A, `{u8 func; u16 val}` in 16 B).
/// `func 0` = link state of QSO `val` (2 connecting, 5..7 connected, | 0x40 data).
#[no_mangle]
pub extern "C" fn l2_stat(func: u8, val: u16) -> u16 {
    let mut req = [0u8; 16];
    req[0] = func;
    req[1..3].copy_from_slice(&val.to_le_bytes());
    let mut out = [0u8; 2];
    let r = if call(0x1A, &req, &mut out) {
        u16le(&out)
    } else {
        0
    };
    trace_changed(format!("l2_stat/{func}/{val}"), r as u32, || {
        format!("l2_stat(func={func}, {val}) -> {r:#06x}")
    });
    r
}

macro_rules! chan_u8 {
    ($name:ident, $cmd:expr) => {
        #[doc = concat!("`u8 ", stringify!($name), "(u8 chan)` (cmd ", stringify!($cmd), ", `{u8 chan}`).")]
        #[no_mangle]
        pub extern "C" fn $name(chan: u8) -> u8 {
            let mut out = [0u8; 1];
            let r = if call($cmd, &[chan], &mut out) { out[0] } else { 0 };
            trace_changed(format!(concat!(stringify!($name), "/{}"), chan), r as u32, || {
                format!(concat!(stringify!($name), "({}) -> {}"), chan, r)
            });
            r
        }
    };
}
chan_u8!(ch_state, 0x1D);
chan_u8!(ch_active, 0x1E);
chan_u8!(get_txdelay, 0x24);
chan_u8!(l1_zch, 0x2A);
chan_u8!(chused, 0x3C);
chan_u8!(chhcfg, 0x3D);
chan_u8!(dok, 0x3E);

macro_rules! chan_u16 {
    ($name:ident, $cmd:expr) => {
        #[doc = concat!("`u16 ", stringify!($name), "(u8 chan)` (cmd ", stringify!($cmd), ", `{u8 chan}`).")]
        #[no_mangle]
        pub extern "C" fn $name(chan: u8) -> u16 {
            let mut out = [0u8; 2];
            let r = if call($cmd, &[chan], &mut out) { u16le(&out) } else { 0 };
            trace!(concat!(stringify!($name), "({}) -> {}"), chan, r);
            r
        }
    };
}
chan_u16!(get_chbaud, 0x22);
chan_u16!(get_chmode, 0x23);
chan_u16!(l1_scale, 0x2C);

/// `void *get_ident(u8 chan)` (cmd 0x25 → ASCII ident, ≤ 20 B), or NULL.
#[no_mangle]
pub extern "C" fn get_ident(chan: u8) -> *const u8 {
    let mut out = [0u8; 20];
    let ok = call(0x25, &[chan], &mut out);
    trace!("get_ident({chan}) ok={ok} \"{}\"", log::bytes(&out));
    if !ok {
        return std::ptr::null();
    }
    with_bufs(|b| {
        b.ident = out;
        b.ident.as_ptr()
    })
}

/// `void *l1_version(u8 chan)` (cmd 0x2B → 20 B ASCII), or NULL.
#[no_mangle]
pub extern "C" fn l1_version(chan: u8) -> *const u8 {
    let mut out = [0u8; 20];
    let ok = call(0x2B, &[chan], &mut out);
    trace!("l1_version({chan}) ok={ok}");
    if !ok {
        return std::ptr::null();
    }
    with_bufs(|b| {
        b.l1ver = out;
        b.l1ver.as_ptr()
    })
}

/// `void *get_stat(u8 chan, u8 del)` (cmd 0x26, `{chan; del}` → 40-byte driver
/// statistics, `del` = reset after read), or NULL.
#[no_mangle]
pub extern "C" fn get_stat(chan: u8, del: u8) -> *const u8 {
    let mut out = [0u8; 40];
    let ok = call(0x26, &[chan, del], &mut out);
    trace!("get_stat({chan}, del={del}) ok={ok}");
    if !ok {
        return std::ptr::null();
    }
    with_bufs(|b| {
        b.stat = out;
        b.stat.as_ptr()
    })
}

/// `void *l2_report_mh(u8 n)` (cmd 0x2F → 20-byte mheard record), or NULL.
#[no_mangle]
pub extern "C" fn l2_report_mh(n: u8) -> *const u8 {
    let mut out = [0u8; 20];
    let ok = call(0x2F, &[n], &mut out);
    trace!("l2_report_mh({n}) ok={ok}");
    if !ok {
        return std::ptr::null();
    }
    with_bufs(|b| {
        b.mh = out;
        b.mh.as_ptr()
    })
}

/// `u16 get_tic(void)` (cmd 0x0D).
#[no_mangle]
pub extern "C" fn get_tic() -> u16 {
    let mut out = [0u8; 2];
    if call(0x0D, &[], &mut out) {
        u16le(&out)
    } else {
        0
    }
}

/// `int get_int_count(void)` (cmd 0x30, 4-byte reply).
#[no_mangle]
pub extern "C" fn get_int_count() -> u32 {
    let mut out = [0u8; 4];
    if call(0x30, &[], &mut out) {
        u32::from_le_bytes(out)
    } else {
        0
    }
}

/// `u8 l1_init(void)` (cmd 0x29).
#[no_mangle]
pub extern "C" fn l1_init() -> u8 {
    let mut out = [0u8; 1];
    let r = if call(0x29, &[], &mut out) { out[0] } else { 0 };
    trace!("l1_init() -> {r}");
    r
}

/// `void l1_sp(void)` (cmd 0x37, newer build).
#[no_mangle]
pub extern "C" fn l1_sp() {
    let answered = call_void(0x37, &[]);
    trace!("l1_sp() answered={answered}");
}

/// `u8 set_chmode(u8 chan, u16 mode, u16 baud)` (cmd 0x1F, `{chan@0; mode@1;
/// baud@3}`, inlen 6).
#[no_mangle]
pub extern "C" fn set_chmode(chan: u8, mode: u16, baud: u16) -> u8 {
    let mut req = [0u8; 6];
    req[0] = chan;
    req[1..3].copy_from_slice(&mode.to_le_bytes());
    req[3..5].copy_from_slice(&baud.to_le_bytes());
    let mut out = [0u8; 1];
    let r = if call(0x1F, &req, &mut out) {
        out[0]
    } else {
        0
    };
    trace!("set_chmode({chan}, mode={mode}, baud={baud}) -> {r}");
    r
}

/// `void set_txdelay(u8 chan, u8 txd)` (cmd 0x20, `{chan; txd}`, inlen 3).
#[no_mangle]
pub extern "C" fn set_txdelay(chan: u8, txd: u8) {
    let answered = call_void(0x20, &[chan, txd, 0]);
    trace!("set_txdelay({chan}, {txd}) answered={answered}");
}

/// `void calibrate(u8 chan, u8 minutes)` (cmd 0x21, `{chan; min}` in 16 B).
#[no_mangle]
pub extern "C" fn calibrate(chan: u8, minutes: u8) {
    let mut req = [0u8; 16];
    req[0] = chan;
    req[1] = minutes;
    let answered = call_void(0x21, &req);
    trace!("calibrate({chan}, {minutes}) answered={answered}");
}

/// `void l2_set_link(u16 a, u16 b)` (cmd 0x35, `{u16 a; u16 b}` in 16 B).
#[no_mangle]
pub extern "C" fn l2_set_link(a: u16, b: u16) {
    let mut req = [0u8; 16];
    req[0..2].copy_from_slice(&a.to_le_bytes());
    req[2..4].copy_from_slice(&b.to_le_bytes());
    let answered = call_void(0x35, &req);
    trace!("l2_set_link({a}, {b}) answered={answered}");
}

// ---- monitor (trace) ---------------------------------------------------------------------------

/// `u8 l2_set_monitor(void *cfg13)` (cmd 0x0F, 13-byte filter → `u8 ok`).
#[no_mangle]
pub extern "C" fn l2_set_monitor(cfg: *const u8) -> u8 {
    let req = unsafe { read_n(cfg, 13) };
    let mut out = [0u8; 1];
    let r = if call(0x0F, &req, &mut out) {
        out[0]
    } else {
        0
    };
    trace!("l2_set_monitor(cfg={}) -> {r}", log::bytes(&req));
    r
}

/// `u8 l2_chk_monitor(void)` (cmd 0x11 → `u8`, nonzero = a trace frame is queued).
#[no_mangle]
pub extern "C" fn l2_chk_monitor() -> u8 {
    let mut out = [0u8; 1];
    let r = if call(0x11, &[], &mut out) { out[0] } else { 0 };
    trace_changed("l2_chk_monitor".into(), r as u32, || {
        format!("l2_chk_monitor() -> {r}")
    });
    r
}

/// `void *l2_get_monitor(void)`: while a fetched record is not yet
/// acknowledged, return it again. Otherwise cmd 0x12 fetches a 406-byte record
/// (FRAME descriptor, digis, payload) into the static buffer; the length at 0x1e is
/// capped at 300 (else 0), the pointer at 0x20 is set to `rec + 0x28 + 7 * rec[0x0e]`,
/// and the record is marked cached. NULL when nothing is queued.
#[no_mangle]
pub extern "C" fn l2_get_monitor() -> *const u8 {
    let m = unsafe { &mut *MONITOR.0.get() };
    if m.cached {
        return m.rec.as_ptr();
    }
    let mut out = [0u8; 0x196];
    if !call(0x12, &[], &mut out) {
        return std::ptr::null();
    }
    // Defensive (not in the original): an all-zero header means "nothing queued" —
    // treat a status-1 empty record as NULL so a draining loop cannot spin.
    if out[..0x28].iter().all(|&b| b == 0) {
        return std::ptr::null();
    }
    m.rec = out;
    let mut len = u16le(&m.rec[desc::LEN..]);
    if len > 300 {
        len = 0;
        m.rec[desc::LEN..desc::LEN + 2].fill(0);
    }
    if len != 0 {
        let ndigi = m.rec[desc::DIGI_COUNT] as usize;
        let payload = unsafe { m.rec.as_ptr().add(desc::DIGIS + 7 * ndigi) } as usize as u32;
        m.rec[desc::PTR..desc::PTR + 4].copy_from_slice(&payload.to_le_bytes());
    }
    m.cached = true;
    trace!(
        "l2_get_monitor() port={} peer=\"{}\" own=\"{}\" len={len}",
        m.rec[desc::PORT],
        log::bytes(&codec::strcall(&m.rec[desc::PEER..desc::PEER + 7])),
        log::bytes(&codec::strcall(&m.rec[desc::OWN..desc::OWN + 7]))
    );
    m.rec.as_ptr()
}

/// `void l2_ack_monitor(void)` (cmd 0x13) — consume the cached record.
#[no_mangle]
pub extern "C" fn l2_ack_monitor() {
    let _ = call(0x13, &[], &mut []);
    unsafe { (*MONITOR.0.get()).cached = false };
}

/// `void l2_clr_monitor(void)` (cmd 0x10) — clear the cache flag, reset the monitor.
#[no_mangle]
pub extern "C" fn l2_clr_monitor() {
    unsafe { (*MONITOR.0.get()).cached = false };
    let answered = call_void(0x10, &[]);
    trace!("l2_clr_monitor() answered={answered}");
}

// ---- newer-build (NT) config exports ---------------------------------------------------------

/// `u16 cdrv(u8 chan, u8 x, u32 hwnd)` (cmd 0x3A; request layout partly a gap:
/// `{chan; x; u32 hwnd}`).
#[no_mangle]
pub extern "C" fn cdrv(chan: u8, x: u8, hwnd: u32) -> u16 {
    let mut req = vec![chan, x];
    req.extend_from_slice(&hwnd.to_le_bytes());
    let mut out = [0u8; 2];
    if call(0x3A, &req, &mut out) {
        u16le(&out)
    } else {
        0
    }
}

/// `void *cfg_info(u8 idx)` (cmd 0x3B → 320-byte config record), or NULL.
#[no_mangle]
pub extern "C" fn cfg_info(idx: u8) -> *const u8 {
    let mut out = [0u8; 320];
    if !call(0x3B, &[idx], &mut out) {
        return std::ptr::null();
    }
    with_bufs(|b| {
        b.cfg = out;
        b.cfg.as_ptr()
    })
}

/// `void *get_mc(void)` (cmd 0x38 → 40-byte record), or NULL.
#[no_mangle]
pub extern "C" fn get_mc() -> *const u8 {
    let mut out = [0u8; 40];
    if !call(0x38, &[], &mut out) {
        return std::ptr::null();
    }
    with_bufs(|b| {
        b.mc = out;
        b.mc.as_ptr()
    })
}

/// `void set_mc(void *call7)` (cmd 0x39, inlen 7).
#[no_mangle]
pub extern "C" fn set_mc(c: *const u8) {
    let req = unsafe { read_n(c, 7) };
    let _ = call(0x39, &req, &mut []);
}

/// `void set_nc(void *rec8)` (cmd 0x40, inlen 8) — node callsign register.
#[no_mangle]
pub extern "C" fn set_nc(r: *const u8) {
    let req = unsafe { read_n(r, 8) };
    let _ = call(0x40, &req, &mut []);
}

/// `char *glnstr(char *name)` — strip a leading `Global\` when connected to a
/// session-local server (the newer build's `glnstr`); else return `name` as is.
#[no_mangle]
pub extern "C" fn glnstr(name: *const u8) -> *const u8 {
    // Connected through a `Global\` profile (`nt` or `global-legacy`): keep the name.
    if name.is_null() || matches!(mailbox::connected_profile(), Some(l) if l != "local") {
        return name;
    }
    let s = unsafe { cbytes(name, 7) };
    if s == b"Global\\" {
        unsafe { name.add(7) }
    } else {
        name
    }
}

/// `void *ppa(void)` — pointer to the client's parameter area (zeroed here).
#[no_mangle]
pub extern "C" fn ppa() -> *const u8 {
    unsafe { (*PARAM_AREA.0.get()).as_ptr() }
}

// ---- pure local helpers ----------------------------------------------------------------------

/// `char build_call(u8 *out7, char *ascii)` — see [`codec::build_call`].
#[no_mangle]
pub extern "C" fn build_call(out: *mut u8, ascii: *const u8) -> u8 {
    let src = unsafe { cbytes(ascii, 64) };
    let (c, r) = codec::build_call(&src);
    if !out.is_null() {
        unsafe { std::ptr::copy_nonoverlapping(c.as_ptr(), out, 7) };
    }
    r
}

/// `char *strcall(char *out, u8 *in7)` — see [`codec::strcall`].
#[no_mangle]
pub extern "C" fn strcall(out: *mut u8, in7: *const u8) -> *mut u8 {
    if out.is_null() {
        return out;
    }
    let s = codec::strcall(&unsafe { read_n(in7, 7) });
    unsafe {
        std::ptr::copy_nonoverlapping(s.as_ptr(), out, s.len());
        *out.add(s.len()) = 0;
    }
    out
}

/// `char *strpath(char *out, FRAME*)` — see [`codec::strpath`] (queries
/// `check_node` like the original).
#[no_mangle]
pub extern "C" fn strpath(out: *mut u8, d: *const u8) -> *mut u8 {
    if out.is_null() {
        return out;
    }
    unsafe { *out = 0 };
    if d.is_null() {
        return out;
    }
    let node = check_node() != 0;
    let s = codec::strpath(&unsafe { read_n(d, FRAME_LEN) }, node);
    unsafe {
        std::ptr::copy_nonoverlapping(s.as_ptr(), out, s.len());
        *out.add(s.len()) = 0;
    }
    out
}

/// `u16 calc_crc_ccitt(char *buf, int len)` — CRC-16/X.25.
#[no_mangle]
pub extern "C" fn calc_crc_ccitt(buf: *const u8, len: i32) -> u16 {
    if len <= 0 {
        return 0x0000; // init 0xFFFF ^ 0xFFFF
    }
    codec::calc_crc(&unsafe { read_n(buf, len as usize) })
}

/// `void append_crc_ccitt(char *buf, int len)` — write the FCS little-endian at
/// `buf[len]`.
#[no_mangle]
pub extern "C" fn append_crc_ccitt(buf: *mut u8, len: i32) {
    if buf.is_null() {
        return;
    }
    let c = calc_crc_ccitt(buf, len);
    let at = len.max(0) as usize;
    unsafe {
        *buf.add(at) = c as u8;
        *buf.add(at + 1) = (c >> 8) as u8;
    }
}

/// `bool check_crc_ccitt(char *buf, int len)` — residue over data + FCS == 0xF0B8.
#[no_mangle]
pub extern "C" fn check_crc_ccitt(buf: *const u8, len: i32) -> u32 {
    if len <= 0 {
        return 0;
    }
    codec::check_crc(&unsafe { read_n(buf, len as usize) }) as u32
}

/// `bool chkf(HMODULE)` — the original's self-CRC integrity check; we are not the
/// original file, so report "intact".
#[no_mangle]
pub extern "C" fn chkf(_module: usize) -> u32 {
    1
}

/// `int dtexp(short)` — see [`codec::dtexp`].
#[no_mangle]
pub extern "C" fn dtexp(arg: i16) -> i32 {
    codec::dtexp(arg)
}

/// `int to_flat(u32 segoff)` — seg:off → flat (NT: no VxD base).
#[no_mangle]
pub extern "C" fn to_flat(segoff: u32) -> u32 {
    codec::to_flat(segoff)
}

/// `void flxdbg(int level, char *fmt, …)` — the original's debug trace; here it
/// goes to the debug log (when enabled).
#[no_mangle]
pub extern "C" fn flxdbg(
    level: i32,
    fmt: *const u8,
    a0: usize,
    a1: usize,
    a2: usize,
    a3: usize,
    a4: usize,
    a5: usize,
    a6: usize,
    a7: usize,
) {
    if log::enabled() {
        let text = unsafe { vformat(fmt, &[a0, a1, a2, a3, a4, a5, a6, a7]) };
        log::line(&format!("flxdbg[{level}]: {}", log::bytes(&text)));
    }
}

/// `void set_debug_mode(int level)` — the original starts a debug-window thread;
/// here it only notes the request in the debug log.
#[no_mangle]
pub extern "C" fn set_debug_mode(level: i32) {
    trace!("set_debug_mode({level})");
}

// ---- Win9x-only (NT returns 0, as the original) -----------------------------------------------

/// `int drvsegs(u8)` — 0 on NT.
#[no_mangle]
pub extern "C" fn drvsegs(_chan: u8) -> i32 {
    0
}

/// `int device_vector(u16, u16, u16)` — 0 on NT.
#[no_mangle]
pub extern "C" fn device_vector(_a: u16, _b: u16, _c: u16) -> i32 {
    0
}

static NODPL_REC: SyncCell<[u8; NODPL_LEN]> = SyncCell(UnsafeCell::new([0; NODPL_LEN]));
/// The node record `nodpl` hands out: descriptor + payload.
const NODPL_LEN: usize = 396;
/// `nodpl(0x5A2)`: service modules call it before `ax_init`; it only sets a
/// flag (the original 2002 client uses it to not launch FLEXCTL) and sends
/// nothing.
const NODPL_SERVICE: i16 = 0x5A2;
static NODPL_SERVICE_FLAG: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// `void *nodpl(short sel)` — the node module's record queue: asks the server
/// (opcode 0x2E, `{i16 sel}`) and returns the 396-byte record, or NULL when
/// there is none. `0x5A2` only sets the service flag.
#[no_mangle]
pub extern "C" fn nodpl(sel: i16) -> *const u8 {
    if sel == NODPL_SERVICE {
        NODPL_SERVICE_FLAG.store(true, std::sync::atomic::Ordering::Relaxed);
        return std::ptr::null();
    }
    let rec = unsafe { &mut *NODPL_REC.0.get() };
    if call(0x2E, &sel.to_le_bytes(), rec) {
        rec.as_ptr()
    } else {
        std::ptr::null()
    }
}

// ---- axr_* route table (client-side, on the shared route region) -------------------------

/// Read 96 descriptor bytes from a caller pointer.
fn frame96(p: *const u8) -> [u8; FRAME_LEN] {
    let mut d = [0u8; FRAME_LEN];
    if !p.is_null() {
        unsafe { std::ptr::copy_nonoverlapping(p, d.as_mut_ptr(), FRAME_LEN) };
    }
    d
}

/// `int axr_ver(void)` — the route-format version; GUIs abort unless 4.
#[no_mangle]
pub extern "C" fn axr_ver() -> u32 {
    axr::VERSION
}

/// `int axr_cnt(void)` — the route count (header `+8`), read unlocked.
#[no_mangle]
pub extern "C" fn axr_cnt() -> u32 {
    axr::with_unlocked(|r| axr::count(r)).unwrap_or(0)
}

/// `int axr_route_index(void *out49, int idx)` — copy record `idx`;
/// 1 if `idx < count`, else 0.
#[no_mangle]
pub extern "C" fn axr_route_index(out: *mut u8, idx: i32) -> u32 {
    axr::with_locked(|r| match axr::rec_at(r, idx) {
        Some(o) if !out.is_null() => {
            unsafe { std::ptr::copy_nonoverlapping(r[o..].as_ptr(), out, axr::REC_LEN) };
            1
        }
        Some(_) => 1,
        None => 0,
    })
    .unwrap_or(0)
}

/// `int axr_get_call(void *out49, u8 *call7, int fuzzy)` — look up a
/// destination (fuzzy = the SSID-fallback mode, which finds only exact matches in
/// this build; see [`axr`]); copy its record; 1/0.
#[no_mangle]
pub extern "C" fn axr_get_call(out: *mut u8, call: *const u8, fuzzy: i32) -> u32 {
    if call.is_null() {
        return 0;
    }
    let key = unsafe { read_n(call, 7) };
    axr::with_locked(|r| {
        let hit = if fuzzy != 0 {
            axr::find_fuzzy(r, &key)
        } else {
            axr::find_exact(r, &key)
        };
        match hit {
            Some(o) => {
                if !out.is_null() {
                    unsafe { std::ptr::copy_nonoverlapping(r[o..].as_ptr(), out, axr::REC_LEN) };
                }
                1
            }
            None => 0,
        }
    })
    .unwrap_or(0)
}

/// `int axr_build_route(FRAME *out, u8 *from7, void *rec49)` —
/// resolve the full digipeater path to `rec`'s destination into `out`; 0 if longer
/// than 8 digis (or no region), else 1.
#[no_mangle]
pub extern "C" fn axr_build_route(out: *mut u8, from: *const u8, rec: *const u8) -> u32 {
    if from.is_null() || rec.is_null() || out.is_null() {
        return 0;
    }
    let from7 = unsafe { read_n(from, 7) };
    let rec49 = unsafe { read_n(rec, axr::REC_LEN) };
    let node = check_node() != 0;
    let mut o = frame96(out);
    let r =
        axr::with_locked(|reg| axr::build_route(reg, &mut o, &from7, &rec49, node)).unwrap_or(0);
    unsafe { std::ptr::copy_nonoverlapping(o.as_ptr(), out, FRAME_LEN) };
    trace!("axr_build_route() -> {r} digis={}", o[desc::DIGI_COUNT]);
    r
}

/// `frame_update_route(FRAME *)` (not exported): apply the table to an
/// outgoing descriptor (run by `build_frame`).
fn frame_update_route(d: *mut u8) {
    if d.is_null() {
        return;
    }
    let mut fr = frame96(d);
    if let Some(r) = axr::with_locked(|reg| axr::frame_update(reg, &mut fr)) {
        unsafe { std::ptr::copy_nonoverlapping(fr.as_ptr(), d, FRAME_LEN) };
        trace!("frame_update_route() -> {r} digis={}", fr[desc::DIGI_COUNT]);
    }
}

/// `int axr_store_entry(u8 *dest7, u8 *nb7, u8 type, u8 hop)` —
/// add/update one edge. Argument 3 is the **type**, argument 4 the **hop** (from
/// the binary; see [`axr`]). Skipped when `dest[0] == 0`. The original's return
/// value is whatever `CloseHandle` left in `eax`; here 1 = stored, 0 = skipped.
#[no_mangle]
pub extern "C" fn axr_store_entry(dest: *const u8, nb: *const u8, typ: u8, hop: u8) -> u32 {
    if dest.is_null() || nb.is_null() || unsafe { *dest } == 0 {
        return 0;
    }
    let (d, n) = unsafe { (read_n(dest, 7), read_n(nb, 7)) };
    let now = axr::now();
    axr::with_locked(|r| axr::store_entry(r, &d, &n, typ, hop, now))
        .map(|_| 1)
        .unwrap_or(0)
}

/// `int axr_store_route(FRAME *f, int dir, u8 type, u8 hop)` — learn
/// a path from a descriptor (see [`axr::store_route`]). Return value as
/// [`axr_store_entry`].
#[no_mangle]
pub extern "C" fn axr_store_route(fr: *const u8, dir: u32, typ: u8, hop: u8) -> u32 {
    if fr.is_null() {
        return 0;
    }
    let d = frame96(fr);
    let now = axr::now();
    let r = axr::with_locked(|reg| {
        // check_node is a kernel call, made under the route mutex as in the original.
        let node = check_node() != 0;
        axr::store_route(reg, &d, dir, typ, hop, node, now)
    });
    trace!(
        "axr_store_route(dir={dir}, type={typ}, hop={hop}) done={}",
        r.is_some()
    );
    r.map(|_| 1).unwrap_or(0)
}

/// `int axr_kill_route(u8 *dest7)` — delete a destination and
/// re-point records that used it. Return value as [`axr_store_entry`].
#[no_mangle]
pub extern "C" fn axr_kill_route(dest: *const u8) -> u32 {
    if dest.is_null() {
        return 0;
    }
    let d = unsafe { read_n(dest, 7) };
    axr::with_locked(|r| axr::kill(r, &d))
        .map(|_| 1)
        .unwrap_or(0)
}

/// `void axr_set_thnd(u8 *call7, LONG handle)` — a GUI item handle at
/// record `+0x2c` (exact match).
#[no_mangle]
pub extern "C" fn axr_set_thnd(call: *const u8, handle: u32) -> u32 {
    if call.is_null() {
        return 0;
    }
    let c = unsafe { read_n(call, 7) };
    axr::with_locked(|r| axr::set_thnd(r, &c, handle))
        .map(|_| 1)
        .unwrap_or(0)
}

/// `axr_chk` state: the per-process words the original keeps between calls.
struct ChkState {
    init: bool,
    last_seen: u32,
    last_saved: u32,
    calls: u32,
    msg: u32,
}
static CHK: std::sync::Mutex<ChkState> = std::sync::Mutex::new(ChkState {
    init: false,
    last_seen: 0,
    last_saved: 0,
    calls: 0,
    msg: 0,
});

/// `void axr_chk(void)` — the change poller.
/// - First call: register the window message `FlexNet Route Change` and snapshot
///   the change counter.
/// - When the counter has moved: broadcast that message
///   (`SendMessageA(HWND_BROADCAST, msg, 0, 0)`), then clear every record's
///   `+0x0e` under the route mutex.
/// - Every 300 calls the original also saves the table to `AXR.FPR`. That save is
///   omitted here (FluxNet's server owns persistence); the bookkeeping is kept.
#[no_mangle]
pub extern "C" fn axr_chk() {
    let Some(cur) = axr::with_unlocked(|r| axr::change(r)) else {
        return;
    };
    let mut st = CHK.lock().unwrap_or_else(|e| e.into_inner());
    if !st.init {
        st.msg = axr::register_route_change();
        st.last_seen = cur;
        st.last_saved = cur;
        st.init = true;
    }
    if cur != st.last_seen {
        st.last_seen = cur;
        let msg = st.msg;
        // As the original: broadcast after OpenMutexA succeeded, before waiting on it.
        let done = axr::with_locked_after(|| axr::broadcast_route_change(msg), axr::clear_changed);
        trace!("axr_chk: change {cur} broadcast={}", done.is_some());
    }
    st.calls += 1;
    if st.calls >= 300 {
        st.calls = 0;
        if cur != st.last_saved {
            st.last_saved = cur; // (AXR.FPR save omitted)
        }
    }
}

#[cfg(all(test, not(windows)))]
mod void_call_tests {
    use super::*;
    use crate::mailbox::test_server;

    /// A void handler answers but leaves the status untouched (the server's
    /// previous status, here 0): the void export counts that as answered, while
    /// the status-based `call` reads it as a failure (the old `ok=false` log).
    #[test]
    fn void_handler_counts_as_answered() {
        test_server::install(Box::new(|_cmd, _req| None));
        assert!(call_void(0x19, &[4, 3, 0]));
        assert!(!call(0x19, &[4, 3, 0], &mut []));
        test_server::uninstall();
    }

    /// No server at all: not answered.
    #[test]
    fn no_server_is_not_answered() {
        test_server::uninstall();
        assert!(!call_void(0x19, &[4, 3, 0]));
        assert_eq!(mailbox::call_answered(0x19, &[4, 3, 0], &mut []), None);
    }
}
