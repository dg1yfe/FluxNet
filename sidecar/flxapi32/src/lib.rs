//! Clean-room `Flxapi32.dll` — the FlexNet **client** API DLL.
//!
//! FlexNet client apps (Paxon, flextalk, FLEXCTL) do not talk to the kernel
//! directly: they `LoadLibrary` **`flxapi32.dll`** and `GetProcAddress` a set of
//! `__cdecl` exports, which reach the kernel over a named shared-memory mailbox
//! (`FlexNet API RAM`) plus a handful of event/mutex objects. FluxNet's
//! `flux_flexapi` sidecar already implements the **server** end of that protocol;
//! this DLL is the matching **client** end — so a client app loads *this* DLL and
//! reaches the FluxNet core with **no proprietary FlexNet code on the machine**.
//!
//! ## How clients find us (verified from Paxon's `GeraetFlexnetU.pas`)
//! Paxon reads `HKLM\Software\FlexNet` value **`Home`** (REG_SZ), then
//! `LoadLibraryExA("<Home>\flxapi32.dll")`, then `GetProcAddress`es 40 of the 85
//! exports by name. So the installer writes `Home = <FluxNet dir>` and drops this
//! DLL there. (Ordinals are not matched — every known client, incl. Paxon, binds
//! by name; a `.def` can pin ordinals later if a by-ordinal client turns up.)
//!
//! ## Status: milestone 1 — surface only
//! Every one of the 85 original exports is present as a `__cdecl` stub returning 0
//! (NULL / false / 0). That resolves "DLL nicht gefunden" and lets any client load
//! us and bind every symbol. The 40 Paxon actually calls get real mailbox-backed
//! bodies next; the stub return is ABI-safe under cdecl (the caller cleans the
//! stack) regardless of a call's real arity, so partially-implemented is safe.

#![allow(non_snake_case)]

use std::ffi::c_int;

/// Windows entry point. `DLL_PROCESS_ATTACH` etc. — nothing to set up yet.
#[no_mangle]
pub extern "system" fn DllMain(_hinst: usize, _reason: u32, _reserved: usize) -> c_int {
    1 // TRUE
}

/// Define a batch of exported `__cdecl` symbols as stubs that return 0.
///
/// `extern "C"` is the C ABI, which on `i686-pc-windows-msvc` **is** `__cdecl`
/// (caller-cleanup), exactly what the Delphi/`GetProcAddress` clients expect. An
/// argument-less stub is ABI-safe for any real arity because the caller pops the
/// args, so these can stand in until each function gets its real mailbox body.
macro_rules! flx_stub_exports {
    ($($name:ident),* $(,)?) => {
        $(
            #[no_mangle]
            pub extern "C" fn $name() -> usize { 0 }
        )*
    };
}

// The full 85-export surface of the original Flxapi32.dll (names verified from the
// PE export table). Alphabetical; ordinals intentionally not pinned (see module doc).
flx_stub_exports!(
    append_crc_ccitt, appl_watchdog, ax_exit, ax_init, axr_build_route, axr_chk,
    axr_cnt, axr_get_call, axr_kill_route, axr_route_index, axr_set_thnd,
    axr_store_entry, axr_store_route, axr_ver, build_call, build_frame,
    calc_crc_ccitt, calibrate, cdrv, cfg_info, ch_active, ch_state, check_crc_ccitt,
    check_node, chhcfg, chkf, chused, device_vector, dok, drvsegs, dtexp, flxdbg,
    get_chbaud, get_chmode, get_ident, get_int_count, get_mc, get_stat, get_tic,
    get_txdelay, glnstr, l1_init, l1_scale, l1_sp, l1_version, l1_zch,
    l2_ack_monitor, l2_bef, l2_check_path, l2_chk_monitor, l2_clr_monitor,
    l2_connect, l2_fconnect, l2_get_f, l2_get_i, l2_get_monitor, l2_get_qnum,
    l2_get_sabm, l2_get_ui, l2_ialloc, l2_init_qso, l2_printf, l2_puts,
    l2_report_mh, l2_resp_dm, l2_send_char, l2_send_f, l2_send_frame, l2_send_ui,
    l2_set_link, l2_set_monitor, l2_set_pid, l2_stat, l2_tx_frame, l2_version,
    nodpl, ppa, set_chmode, set_debug_mode, set_mc, set_nc, set_txdelay, strcall,
    strpath, to_flat,
);
