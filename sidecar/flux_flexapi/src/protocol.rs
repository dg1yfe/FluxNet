//! FlexNet API command numbers and the request/reply struct shapes.
//!
//! `cmd` (mailbox dword[3]) is both the Win9x IOCTL code and the NT request
//! opcode. The full 47-entry table is verified in the analysis project's
//! `gateway-ipc.md`; the per-command request/reply data-area layouts (the
//! `structs` below) are from `api-flxapi32-structs.md`.

/// Command opcodes. Only the connected-mode terminal subset is enumerated;
/// every other verified opcode is reachable through [`name`] for logging and is
/// answered with `E_UNSUPPORTED` until implemented.
pub mod cmd {
    pub const AX_EXIT: u8 = 0x01;
    pub const L2_VERSION: u8 = 0x03;
    pub const L2_CHECK_PATH: u8 = 0x04;
    pub const L2_GET_SABM: u8 = 0x05;
    pub const L2_GET_UI: u8 = 0x07;
    pub const L2_IALLOC: u8 = 0x08;
    pub const L2_SEND_CHAR: u8 = 0x0A;
    pub const GET_TIC: u8 = 0x0D;
    pub const APPL_WATCHDOG: u8 = 0x0E;
    pub const L2_ACK_MONITOR: u8 = 0x13;
    pub const L2_RESP_DM: u8 = 0x1B;
    pub const L2_SET_PID: u8 = 0x1C;
    pub const GET_STAT: u8 = 0x26;
    pub const L1_VERSION: u8 = 0x2B;
    pub const L2_REPORT_MH: u8 = 0x2F;
    pub const CHUSED: u8 = 0x3C;
    pub const L2_PUTS: u8 = 0x09;
    pub const L2_GET_I: u8 = 0x0B;
    pub const L2_GET_F: u8 = 0x0C;
    pub const L2_SET_MONITOR: u8 = 0x0F;
    pub const L2_CLR_MONITOR: u8 = 0x10;
    pub const L2_CHK_MONITOR: u8 = 0x11;
    pub const L2_GET_MONITOR: u8 = 0x12;
    pub const BUILD_FRAME: u8 = 0x14;
    pub const L2_TX_FRAME: u8 = 0x15;
    pub const L2_INIT_QSO: u8 = 0x16;
    pub const L2_SEND_FRAME: u8 = 0x17;
    pub const L2_GET_QNUM: u8 = 0x18;
    pub const CHECK_NODE: u8 = 0x27;
    pub const L2_BEF: u8 = 0x19;
    pub const L2_STAT: u8 = 0x1A;
    pub const SET_CHMODE: u8 = 0x1F;
    pub const SET_TXDELAY: u8 = 0x20;
    pub const CALIBRATE: u8 = 0x21;
    pub const GET_CHBAUD: u8 = 0x22;
    pub const GET_CHMODE: u8 = 0x23;
    pub const GET_TXDELAY: u8 = 0x24;
    pub const CH_STATE: u8 = 0x1D;
    pub const CH_ACTIVE: u8 = 0x1E;
    pub const GET_IDENT: u8 = 0x25;
    pub const AX_INIT: u8 = 0x36;
    pub const VERSION: u8 = 0x02;
    pub const DRVSEGS: u8 = 0x28;
    pub const L1_INIT: u8 = 0x29;
    pub const NODPL: u8 = 0x2E;
    pub const L2_SET_LINK: u8 = 0x35;
    pub const GET_MC: u8 = 0x38;
    pub const L1_ZCH: u8 = 0x2A;
    pub const L1_SCALE: u8 = 0x2C;
    pub const CDRV: u8 = 0x3A;
    pub const CFG_INFO: u8 = 0x3B;
    pub const CHHCFG: u8 = 0x3D;
    pub const DOK: u8 = 0x3E;
    pub const SET_MC: u8 = 0x39;
}

/// Per-channel parameter kinds (index into the sidecar's param mirror). The
/// exact FlexNet reply widths for these commands are a documented RE gap; the
/// dispatcher serves best-effort widths, to confirm on Windows.
pub mod param {
    pub const CHMODE: u8 = 0;
    pub const TXDELAY: u8 = 1;
    pub const CHBAUD: u8 = 2;
}

/// Reply status codes written to the mailbox `status` dword. **Nonzero = success**
/// per the `flexnet_call` contract; zero would read as failure to the client, so
/// errors are reported by leaving `status = 0`.
pub const STATUS_OK: u32 = 1;
pub const STATUS_FAIL: u32 = 0;

/// Size of the FRAME descriptor the kernel builds from a path string
/// (`build_frame`) and passes to `l2_init_qso` / `l2_tx_frame`. Internal field
/// layout is only partially mapped (a documented RE gap).
pub const FRAME_DESC_LEN: usize = 96;

/// Human-readable name for any verified command number (for logs/traces).
/// Source: the 47-entry table in `gateway-ipc.md`.
pub fn name(cmd: u8) -> &'static str {
    match cmd {
        0x01 => "ax_exit",
        0x02 => "version",
        0x03 => "l2_version",
        0x04 => "l2_check_path",
        0x05 => "l2_get_sabm",
        0x07 => "l2_get_ui",
        0x08 => "l2_ialloc",
        0x09 => "l2_puts",
        0x0A => "l2_send_char",
        0x0B => "l2_get_i",
        0x0C => "l2_get_f",
        0x0D => "get_tic",
        0x0E => "appl_watchdog",
        0x0F => "l2_set_monitor",
        0x10 => "l2_clr_monitor",
        0x11 => "l2_chk_monitor",
        0x12 => "l2_get_monitor",
        0x13 => "l2_ack_monitor",
        0x14 => "build_frame",
        0x15 => "l2_tx_frame",
        0x16 => "l2_init_qso",
        0x17 => "l2_send_frame",
        0x18 => "l2_get_qnum",
        0x19 => "l2_bef",
        0x1A => "l2_stat",
        0x1B => "l2_resp_dm",
        0x1C => "l2_set_pid",
        0x1D => "ch_state",
        0x1E => "ch_active",
        0x1F => "set_chmode",
        0x20 => "set_txdelay",
        0x21 => "calibrate",
        0x22 => "get_chbaud",
        0x23 => "get_chmode",
        0x24 => "get_txdelay",
        0x25 => "get_ident",
        0x26 => "get_stat",
        0x27 => "check_node",
        0x28 => "drvsegs",
        0x29 => "l1_init",
        0x2A => "l1_zch",
        0x2B => "l1_version",
        0x2C => "l1_scale",
        0x2D => "nogpa",
        0x2E => "nodpl",
        0x2F => "l2_report_mh",
        0x30 => "get_int_count",
        0x33 => "device_vector",
        0x35 => "l2_set_link",
        0x36 => "ax_init",
        0x37 => "l1_sp",
        0x38 => "get_mc",
        0x39 => "set_mc",
        0x3A => "cdrv",
        0x3B => "cfg_info",
        0x3C => "chused",
        0x3D => "chhcfg",
        0x3E => "dok",
        0x40 => "set_nc",
        _ => "unknown",
    }
}

/// Read a little-endian u16 from the front of a request slice, if present.
pub fn u16_at(data: &[u8], off: usize) -> Option<u16> {
    data.get(off..off + 2)
        .map(|b| u16::from_le_bytes([b[0], b[1]]))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn command_names_match_table() {
        assert_eq!(name(cmd::AX_INIT), "ax_init");
        assert_eq!(name(cmd::L2_INIT_QSO), "l2_init_qso");
        assert_eq!(name(cmd::CH_STATE), "ch_state");
        assert_eq!(name(0x99), "unknown");
    }

    #[test]
    fn u16_le_decode() {
        assert_eq!(u16_at(&[0x34, 0x12, 0xff], 0), Some(0x1234));
        assert_eq!(u16_at(&[0x00], 0), None);
    }
}
