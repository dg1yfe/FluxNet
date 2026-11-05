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
//! ## Status: milestone 2a — the kernel-loaded path
//! All 85 exports are present. **Real, mailbox-backed** now: `ax_init`/`ax_exit`,
//! `l2_version`, and the channel/status readouts (`ch_state`/`ch_active`/`get_ident`/
//! `get_chbaud`/`get_chmode`/`get_txdelay`/`l2_stat`/`l2_check_path`/`l2_bef`) — enough
//! for a client to see the kernel and its channels. The connect/send/receive/monitor
//! set is wired next (2b); those remain `__cdecl` stubs returning 0 (ABI-safe under
//! caller-cleanup regardless of arity).

#![allow(non_snake_case)]
// FFI: every export is called from C with caller-owned pointers; marking them
// `unsafe extern` would not change the ABI or the contract, so allow the lint.
#![allow(clippy::not_unsafe_ptr_arg_deref)]

mod log;
mod mailbox;

use std::cell::UnsafeCell;

// Per-thread buffers behind the pointer-returning exports. FlexNet's own DLL hands
// back a pointer into a reused buffer that the caller consumes before the next call;
// a thread-local matches that lifetime without cross-thread races.
thread_local! {
    static VER_BUF: UnsafeCell<[u8; 128]> = const { UnsafeCell::new([0u8; 128]) };
    static IDENT_BUF: UnsafeCell<[u8; 32]> = const { UnsafeCell::new([0u8; 32]) };
}

/// Copy `data` (NUL-terminated) into a thread-local and return a pointer to it.
fn ret_cstr(cell: &UnsafeCell<[u8; 128]>, data: &[u8]) -> *const u8 {
    unsafe {
        let buf = &mut *cell.get();
        let n = data.len().min(buf.len() - 1);
        buf[..n].copy_from_slice(&data[..n]);
        buf[n] = 0;
        buf.as_ptr()
    }
}

/// Read a NUL-terminated C string from a caller pointer into an owned buffer
/// (including the terminator), bounded to the mailbox request window.
unsafe fn cstr_arg(p: *const u8) -> Vec<u8> {
    if p.is_null() {
        return vec![0];
    }
    let mut v = Vec::new();
    let mut i = 0usize;
    loop {
        let c = *p.add(i);
        v.push(c);
        if c == 0 || i >= mailbox::DATA_MAX {
            if c != 0 {
                v.push(0);
            }
            break;
        }
        i += 1;
    }
    v
}

// ---- session -----------------------------------------------------------------

/// `char ax_init(void)` — connect to the kernel; nonzero = a kernel is present.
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

/// `void ax_exit(void)`.
#[no_mangle]
pub extern "C" fn ax_exit() {
    let st = mailbox::call(0x01, &[], &mut []);
    log::line(&format!("ax_exit() status={st}"));
}

/// `char *l2_version(void)` — the kernel version string Paxon shows as
/// "PC/FlexNet Kernel Version %s". Falls back to a static string if unanswered.
#[no_mangle]
pub extern "C" fn l2_version() -> *const u8 {
    let mut out = [0u8; 120];
    let bytes: Vec<u8> = if mailbox::call(0x03, &[], &mut out) != 0 {
        let end = out.iter().position(|&b| b == 0).unwrap_or(out.len());
        out[..end].to_vec()
    } else {
        b"FluxNet".to_vec()
    };
    log::line(&format!("l2_version() -> \"{}\"", log::bytes(&bytes)));
    VER_BUF.with(|c| ret_cstr(c, &bytes))
}

// ---- channel / status readouts ----------------------------------------------

macro_rules! scalar_call {
    ($name:ident, $cmd:expr, $reqfn:expr, $width:expr) => {
        #[no_mangle]
        pub extern "C" fn $name(chan: u8) -> u32 {
            let req = $reqfn(chan);
            let mut out = [0u8; 4];
            let r = if mailbox::call($cmd, &req, &mut out[..$width]) != 0 {
                let mut v = [0u8; 4];
                v[..$width].copy_from_slice(&out[..$width]);
                u32::from_le_bytes(v)
            } else {
                0
            };
            log::line(&format!(concat!(stringify!($name), "({}) -> {}"), chan, r));
            r
        }
    };
}

scalar_call!(ch_state, 0x1D, |c| [c], 1);
scalar_call!(ch_active, 0x1E, |c| [c], 1);
scalar_call!(get_chmode, 0x23, |c| [c], 1);
scalar_call!(get_txdelay, 0x24, |c| [c], 1);
scalar_call!(get_chbaud, 0x22, |c| [c], 2);

/// `void *get_ident(u8 chan)` — 20-byte identity record.
#[no_mangle]
pub extern "C" fn get_ident(chan: u8) -> *const u8 {
    let mut out = [0u8; 20];
    let _ = mailbox::call(0x25, &[chan], &mut out);
    IDENT_BUF.with(|c| unsafe {
        let buf = &mut *c.get();
        buf[..20].copy_from_slice(&out);
        buf.as_ptr()
    })
}

/// `u16 l2_stat(u8 func, u16 val)`.
#[no_mangle]
pub extern "C" fn l2_stat(func: u8, val: u16) -> u32 {
    let mut req = [0u8; 3];
    req[0] = func;
    req[1..3].copy_from_slice(&val.to_le_bytes());
    let mut out = [0u8; 2];
    if mailbox::call(0x1A, &req, &mut out) != 0 {
        u16::from_le_bytes(out) as u32
    } else {
        0
    }
}

/// `u16 l2_check_path(char *path)` — routability of a `"<src> <dst>"` path.
#[no_mangle]
pub extern "C" fn l2_check_path(path: *const u8) -> u32 {
    let req = unsafe { cstr_arg(path) };
    let mut out = [0u8; 2];
    if mailbox::call(0x04, &req, &mut out) != 0 {
        u16::from_le_bytes(out) as u32
    } else {
        0
    }
}

/// `void l2_bef(u8 func, u16 val)` — L2 control action (accept/refuse/ack/etc.).
#[no_mangle]
pub extern "C" fn l2_bef(func: u8, val: u16) {
    let mut req = [0u8; 3];
    req[0] = func;
    req[1..3].copy_from_slice(&val.to_le_bytes());
    let _ = mailbox::call(0x19, &req, &mut []);
}

// ---- the remaining exports (present as stubs until milestone 2b) -------------

/// Define `__cdecl` stub exports returning 0 — ABI-safe under caller-cleanup for
/// any real arity; each gets a real mailbox body as milestone 2b lands it.
macro_rules! flx_stub_exports {
    ($($name:ident),* $(,)?) => {
        $(
            #[no_mangle]
            pub extern "C" fn $name() -> usize { 0 }
        )*
    };
}

flx_stub_exports!(
    append_crc_ccitt,
    appl_watchdog,
    axr_build_route,
    axr_chk,
    axr_cnt,
    axr_get_call,
    axr_kill_route,
    axr_route_index,
    axr_set_thnd,
    axr_store_entry,
    axr_store_route,
    axr_ver,
    build_call,
    build_frame,
    calc_crc_ccitt,
    calibrate,
    cdrv,
    cfg_info,
    check_crc_ccitt,
    check_node,
    chhcfg,
    chkf,
    chused,
    device_vector,
    dok,
    drvsegs,
    dtexp,
    flxdbg,
    get_int_count,
    get_mc,
    get_stat,
    get_tic,
    glnstr,
    l1_init,
    l1_scale,
    l1_sp,
    l1_version,
    l1_zch,
    l2_ack_monitor,
    l2_chk_monitor,
    l2_clr_monitor,
    l2_connect,
    l2_fconnect,
    l2_get_f,
    l2_get_i,
    l2_get_monitor,
    l2_get_qnum,
    l2_get_sabm,
    l2_get_ui,
    l2_ialloc,
    l2_init_qso,
    l2_printf,
    l2_puts,
    l2_report_mh,
    l2_resp_dm,
    l2_send_char,
    l2_send_f,
    l2_send_frame,
    l2_send_ui,
    l2_set_link,
    l2_set_monitor,
    l2_set_pid,
    l2_tx_frame,
    nodpl,
    ppa,
    set_chmode,
    set_debug_mode,
    set_mc,
    set_nc,
    set_txdelay,
    strcall,
    strpath,
    to_flat,
);
