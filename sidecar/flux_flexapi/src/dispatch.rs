//! The command dispatcher: decode a mailbox request per its verified struct,
//! call the [`CoreClient`], and encode the reply. Pure and cross-platform, so it
//! is unit-tested on any host without Windows or a live core.
//!
//! Request/reply struct shapes are from `api-flxapi32-structs.md`. Commands whose
//! *record* internals are not yet mapped (`l2_get_i` 320 B, `get_ident` 20 B,
//! `l2_get_monitor` 406 B, the 96-B FRAME descriptor) return a correctly-sized
//! record so the client's read path works; filling those records with real data
//! is tracked as the next step (needs the record-layout RE).

use crate::core::CoreClient;
use crate::protocol::{cmd, param, u16_at, FRAME_DESC_LEN, STATUS_FAIL, STATUS_OK};

/// Fixed sizes of the pointer-return records (outer size verified; inner layout
/// is a documented gap).
pub const REC_GET_I_LEN: usize = 320;
pub const REC_IDENT_LEN: usize = 20;
pub const REC_MONITOR_LEN: usize = 406;
/// What the client reads for `l2_report_mh` (Flxapi32.dll `l2_report_mh`
/// @ `0x10003400`: `outlen 0x14`).
pub const REC_REPORT_MH_LEN: usize = 0x14;
/// What the client reads for `get_mc` (export table: `void*(void)` -> 40 B).
pub const REC_GET_MC_LEN: usize = 40;

/// A dispatched reply: the mailbox `status` dword plus the reply data-area bytes.
pub struct Reply {
    pub status: u32,
    pub data: Vec<u8>,
}

impl Reply {
    fn ok(data: Vec<u8>) -> Self {
        Self {
            status: STATUS_OK,
            data,
        }
    }
    fn ok_empty() -> Self {
        Self {
            status: STATUS_OK,
            data: Vec::new(),
        }
    }
    /// Unsupported/malformed request: status 0 reads as failure to the client.
    fn fail() -> Self {
        Self {
            status: STATUS_FAIL,
            data: Vec::new(),
        }
    }
}

/// One server step on the mailbox after the Request event fired. Returns `true`
/// if a reply was written and the Reply event must be signalled.
///
/// Like FLEXCTL's `api_ipc_init` loop (analysis repo `api-flxapi32-structs.md`
/// §1, verified): `while (cmd == 0) keep waiting`, so a Request signal with no
/// command pending (a stray or late signal) is ignored; it gets **no** reply and
/// no Reply signal. Otherwise dispatch, write the reply at +624, echo
/// `ack_pid`/`cmd_echo`, set `status` and clear `cmd`.
pub fn serve_request(mailbox: &mut [u8], core: &mut dyn CoreClient) -> bool {
    let mut mb = crate::mailbox::MailboxView::new(mailbox);
    let cmd = mb.cmd();
    if cmd == 0 {
        return false;
    }
    let request = mb.request_data().to_vec();
    core.set_caller(mb.req_pid());
    core.tick();
    let reply = dispatch((cmd & 0xFF) as u8, &request, core);
    mb.write_reply(&reply.data);
    mb.complete(reply.status);
    true
}

/// Decode one command from its request bytes, drive the core, and produce the reply.
pub fn dispatch(command: u8, req: &[u8], core: &mut dyn CoreClient) -> Reply {
    match command {
        cmd::AX_INIT => Reply::ok(vec![core.ax_init()]),
        cmd::AX_EXIT => {
            core.ax_exit();
            Reply::ok_empty()
        }
        // l2_version: () -> NUL-terminated kernel version string.
        cmd::L2_VERSION => Reply::ok(core.l2_version()),

        // build_frame: TWO NUL-terminated strings, own call then
        // "PEER [V|VIA] [port] digis" -> FRAME desc[96], status 1 (FLEXCTL reads
        // s2 at s1 + strlen(s1) + 1; "Connect path" §2). Reading only the first
        // string put the own call at +0x00, and Paxon then skipped every SSID
        // as "my own call": "Keine freie SSID verfügbar" (test report F2).
        cmd::BUILD_FRAME => {
            let (own, rest) = split_cstr(req);
            let (path, _) = split_cstr(rest);
            Reply::ok(core.build_frame(own, path).to_vec())
        }

        // l2_init_qso: {u8 desc[96]; u8 mode} -> u16 qso
        cmd::L2_INIT_QSO => {
            if req.len() < FRAME_DESC_LEN + 1 {
                return Reply::fail();
            }
            let qso = core.init_qso(&req[..FRAME_DESC_LEN], req[FRAME_DESC_LEN]);
            Reply::ok(qso.to_le_bytes().to_vec())
        }

        // l2_bef: {u8 func; u16 val}
        cmd::L2_BEF => {
            let func = req.first().copied().unwrap_or(0);
            core.bef(func, u16_at(req, 1).unwrap_or(0));
            Reply::ok_empty()
        }

        // l2_ialloc: {u16 qso; u16 len} -> u8 ok
        cmd::L2_IALLOC => {
            let (qso, len) = (u16_at(req, 0).unwrap_or(0), u16_at(req, 2).unwrap_or(0));
            Reply::ok(vec![core.ialloc(qso, len) as u8])
        }

        // l2_send_frame: {u16 qso; rec: {u16 len; u8 PID; info[len]}} — the same
        // record as l2_get_i (Chekov, Paxon lab 2026-11-05: l2_ialloc(1,5) then
        // l2_send_frame(1, 05 00 F0 "HELP\r")). Forwarding the record raw sent
        // "05 00 F0 HELP" to the peer. A len beyond the request is clamped.
        cmd::L2_SEND_FRAME => {
            let qso = u16_at(req, 0).unwrap_or(0);
            let (Some(len), Some(&pid)) = (u16_at(req, 2), req.get(4)) else {
                return Reply::fail();
            };
            let info = req.get(5..).unwrap_or(&[]);
            let info = &info[..(len as usize).min(info.len())];
            let digis = core.get_f(qso)[crate::bridge::desc::DIGI_COUNT];
            if fits_on_air(digis, info.len()) {
                core.send_frame(qso, pid, info);
            }
            Reply::ok_empty()
        }

        // l2_tx_frame: {FRAME desc[96]; u8 payload[]} -> u8 ok
        // The payload length is carried in the descriptor at +0x1e (verified).
        cmd::L2_TX_FRAME => {
            if req.len() < FRAME_DESC_LEN {
                return Reply::fail();
            }
            let len = u16_at(req, crate::bridge::desc::PAYLOAD_LEN).unwrap_or(0) as usize;
            let end = (FRAME_DESC_LEN + len).min(req.len());
            let payload = &req[FRAME_DESC_LEN..end];
            let ok = fits_on_air(req[crate::bridge::desc::DIGI_COUNT], payload.len())
                && core.tx_frame(&req[..FRAME_DESC_LEN], payload);
            Reply::ok(vec![ok as u8])
        }

        // l2_puts: {u16 qso; char str[]}
        cmd::L2_PUTS => {
            let qso = u16_at(req, 0).unwrap_or(0);
            core.puts(qso, req.get(2..).unwrap_or(&[]));
            Reply::ok_empty()
        }

        // l2_get_i: {u16 qso} -> 320-byte record {u16 len; u8 PID; u8 info[]}
        // Nothing queued -> status 0 and no data (the client copies nothing and
        // returns NULL); a status-1 empty record would be read as a frame.
        cmd::L2_GET_I => {
            let qso = u16_at(req, 0).unwrap_or(0);
            match core.get_i(qso) {
                Some(frame) => Reply::ok(i_record(Some(frame))),
                None => Reply::fail(),
            }
        }

        // l2_get_f: {u16 qso} -> 96-byte FRAME descriptor
        cmd::L2_GET_F => {
            let qso = u16_at(req, 0).unwrap_or(0);
            Reply::ok(core.get_f(qso).to_vec())
        }

        // l2_get_qnum: {u8 desc[96]} -> u16 qso
        cmd::L2_GET_QNUM => {
            if req.len() < FRAME_DESC_LEN {
                return Reply::fail();
            }
            Reply::ok(core.get_qnum(&req[..FRAME_DESC_LEN]).to_le_bytes().to_vec())
        }

        // l2_check_path: char "<src> <dst>"[512] -> u16
        cmd::L2_CHECK_PATH => Reply::ok(core.check_path(&cstr(req)).to_le_bytes().to_vec()),

        // l2_get_sabm: char callsign -> u16 qso. The original's case 5 sets
        // status = the qso, so "none" is status 0 (the client then returns 0).
        cmd::L2_GET_SABM => match core.get_sabm(cstr_bytes(req)) {
            0 => Reply::fail(),
            qso => Reply::ok(qso.to_le_bytes().to_vec()),
        },

        // l2_get_ui: char callsign -> 396-byte record {RX FRAME desc; payload @0x60}
        // (bridge::ui_record), or status 0 and no data when none is queued (the
        // original's case 7 sets status = the record pointer, 0 = none).
        cmd::L2_GET_UI => match core.get_ui(cstr_bytes(req)) {
            Some(rec) => Reply::ok(rec),
            None => Reply::fail(),
        },

        // l2_stat: {u8 func; u16 val} -> u16
        cmd::L2_STAT => {
            let func = req.first().copied().unwrap_or(0);
            let r = core.stat(func, u16_at(req, 1).unwrap_or(0));
            Reply::ok(r.to_le_bytes().to_vec())
        }

        // ch_state / ch_active: {u8 chan} -> u8
        cmd::CH_STATE => Reply::ok(vec![core.ch_state(req.first().copied().unwrap_or(0))]),
        cmd::CH_ACTIVE => Reply::ok(vec![core.ch_active(req.first().copied().unwrap_or(0))]),

        // get_ident: {u8 chan} -> 20-byte record
        cmd::GET_IDENT => Reply::ok(core.get_ident(req.first().copied().unwrap_or(0)).to_vec()),

        // Channel parameters for the NT parameter window. Widths from the
        // client prototypes (api-flxapi32.md export table): get_chmode and
        // get_chbaud are u16, get_txdelay u8; the 2002 kernel's case 0x23 returns
        // the u16 mode word DAT_1000c680[chan].
        cmd::GET_CHMODE => {
            let chan = req.first().copied().unwrap_or(0);
            Reply::ok(core.param_get(chan, param::CHMODE).to_le_bytes().to_vec())
        }
        cmd::GET_TXDELAY => {
            let chan = req.first().copied().unwrap_or(0);
            Reply::ok(vec![core.param_get(chan, param::TXDELAY) as u8])
        }
        cmd::GET_CHBAUD => {
            let chan = req.first().copied().unwrap_or(0);
            Reply::ok(core.param_get(chan, param::CHBAUD).to_le_bytes().to_vec())
        }
        // set_chmode: {u8 chan; u16 mode@1; u16 baud@3} -> u8 (2002 case 0x1f:
        // FUN_10003f90(chan, mode, baud) stores the mode word, hands both to the
        // channel driver and returns its byte; chan >= 16 -> 0). FluxNet has no
        // driver to apply them to; it keeps them for get_chmode / get_chbaud and
        // answers 1 (_TODO: verify_ what a driver returns).
        cmd::SET_CHMODE => match (req.first().copied(), u16_at(req, 1), u16_at(req, 3)) {
            (Some(chan), Some(mode), Some(baud)) if chan < 0x10 => {
                core.param_set(chan, param::CHMODE, mode);
                core.param_set(chan, param::CHBAUD, baud);
                Reply::ok(vec![1])
            }
            _ => Reply::fail(),
        },
        cmd::SET_TXDELAY => {
            let chan = req.first().copied().unwrap_or(0);
            core.param_set(
                chan,
                param::TXDELAY,
                req.get(1).copied().unwrap_or(0) as u16,
            );
            Reply::ok_empty()
        }
        cmd::CALIBRATE => Reply::ok_empty(),

        // l2_set_monitor: u8 cfg[13] (the caller's filter) -> u8 ok (1 = the
        // caller has a monitor slot)
        cmd::L2_SET_MONITOR => Reply::ok(vec![core.set_monitor(req) as u8]),
        // l2_chk_monitor: () -> u8, 1 = the caller still has a monitor slot (not
        // "data waiting")
        cmd::L2_CHK_MONITOR => Reply::ok(vec![core.chk_monitor() as u8]),
        // l2_get_monitor: () -> the caller's oldest trace record (FRAME header +
        // payload, bridge::trace_record) padded to the 406 bytes the client
        // reads, dequeued; status 0 with no data when nothing is queued.
        cmd::L2_GET_MONITOR => match core.get_monitor() {
            rec if rec.is_empty() => Reply::fail(),
            rec => Reply::ok(monitor_record(rec)),
        },
        cmd::L2_CLR_MONITOR => {
            core.clr_monitor();
            Reply::ok_empty()
        }

        // l2_send_char: {u16 qso; u8 ch} -> one byte on the link (link PID)
        cmd::L2_SEND_CHAR => match (u16_at(req, 0), req.get(2)) {
            (Some(qso), Some(&ch)) => {
                core.send_frame(qso, 0, &[ch]);
                Reply::ok_empty()
            }
            _ => Reply::fail(),
        },

        // l2_set_pid: {u16 qso; u8 pid}
        cmd::L2_SET_PID => match (u16_at(req, 0), req.get(2)) {
            (Some(qso), Some(&pid)) => {
                core.set_pid(qso, pid);
                Reply::ok_empty()
            }
            _ => Reply::fail(),
        },

        // l2_resp_dm: FRAME desc[96] (in a 512-byte buffer) -> DM to it
        cmd::L2_RESP_DM => {
            if req.len() < FRAME_DESC_LEN {
                return Reply::fail();
            }
            core.resp_dm(&req[..FRAME_DESC_LEN]);
            Reply::ok_empty()
        }

        // get_tic: () -> u16
        cmd::GET_TIC => Reply::ok(core.get_tic().to_le_bytes().to_vec()),

        // appl_watchdog ({u16}) and l2_ack_monitor (()): neither kernel has a
        // case for them (flexnet.dll 2002 api_server_thread jumps from case 0x0d
        // to 0x0f and from 0x12 to 0x14; FLEXCTL 2000's table sends 0x13 to the
        // default). So: no side effects, status 0. The client ignores the status
        // of these void calls; l2_get_monitor (0x12) already dequeues, and the
        // client's own record cache is what l2_ack_monitor clears.
        cmd::APPL_WATCHDOG | cmd::L2_ACK_MONITOR => Reply::fail(),

        // get_stat: {u8 chan; u8 del} -> 40 bytes = the channel driver's 10 x u32
        // statistics (driver cmd 0x0B; field meanings are per driver, not known).
        // FluxNet keeps no such driver counters yet: all zero (_TODO: real counters).
        cmd::GET_STAT => Reply::ok(vec![0u8; 40]),

        // l1_version: {u8 chan} -> ASCIIZ (the client reads <= 20 B). The channel
        // driver's version string in the original; FluxNet's own version here.
        cmd::L1_VERSION => {
            let mut v = format!("FluxNet {}", env!("CARGO_PKG_VERSION")).into_bytes();
            v.truncate(19);
            v.push(0);
            Reply::ok(v)
        }

        // chused: {u8 chan} -> u8
        cmd::CHUSED => Reply::ok(vec![core.chused(req.first().copied().unwrap_or(0))]),

        // l2_report_mh: {u8 port} -> the next newly heard station's 7-byte
        // call. flexnet.dll's case 0x2f copies exactly 7 bytes (dword + u16 + u8)
        // from the entry FUN_100076f0 returns and sets status = its pointer (0 =
        // none); the client reads 0x14 bytes, so the rest is zero here.
        cmd::L2_REPORT_MH => match core.report_mh(req.first().copied().unwrap_or(0)) {
            Some(call) => {
                let mut rec = vec![0u8; REC_REPORT_MH_LEN];
                rec[..7].copy_from_slice(&call);
                Reply::ok(rec)
            }
            None => Reply::fail(),
        },

        // check_node: status 0, no data = "no node module" (FLEXCTL: status =
        // node_flag). Explicit on purpose: status 1 would put every client into
        // node mode, where l2_fconnect refuses unless desc[0x10] == 0x10.
        cmd::CHECK_NODE => Reply {
            status: STATUS_FAIL,
            data: Vec::new(),
        },

        // get_mc (0x38): () -> the 7-byte "mc" call; set_mc (0x39): {call[7]}.
        // 2002 kernel: case 0x38 copies DAT_1000c668 (dword + u16 + u8) to the
        // reply with status 1, case 0x39 stores the request's 7 bytes there. What
        // the call is used for (cfg_info of channel 15 shows it) is not traced.
        // The client reads 40 bytes; the rest is 0.
        cmd::GET_MC => {
            let mut rec = vec![0u8; REC_GET_MC_LEN];
            rec[..7].copy_from_slice(&core.mc_call());
            Reply::ok(rec)
        }
        cmd::SET_MC => match req.get(..7) {
            Some(call) => {
                core.set_mc_call(call.try_into().expect("7 bytes"));
                Reply::ok_empty()
            }
            None => Reply::fail(),
        },

        // l2_set_link (0x35): {u16 a; u16 b} -> none. Cross-connect two QSOs
        // (2002 FUN_10005020: QSO a +0x13 = b, QSO b +0x13 = a, each if valid).
        cmd::L2_SET_LINK => match (u16_at(req, 0), u16_at(req, 2)) {
            (Some(a), Some(b)) => {
                core.set_link(a, b);
                Reply::ok_empty()
            }
            _ => Reply::fail(),
        },

        // l1_init (0x29): () -> u8. The 2002 kernel re-initialises every channel
        // driver (FUN_10008350) and returns the OR of their ch_active bytes.
        // FluxNet's channels are run by the station, so this only reports the
        // OR of ch_active over channels 0..16 (the re-init is not done).
        cmd::L1_INIT => Reply::ok(vec![(0..=16u8).fold(0, |a, c| a | core.ch_active(c))]),

        // Status 0 on purpose:
        // * 0x02 version: both kernels answer status 0 on the NT path (NT
        //   clients must not use it; api-flxapi32-structs.md server §1).
        // * 0x2e nodpl: the node module's frame queue; FluxNet reports node mode
        //   off (check_node = 0), so there is never a node frame.
        // * 0x28 drvsegs: 0 on NT (export table).
        cmd::VERSION | cmd::NODPL | cmd::DRVSEGS => Reply::fail(),

        // Any other command: status 0 rather than a bogus success. The list of
        // opcodes without a handler, and why, is in the README ("Status").
        _ => Reply::fail(),
    }
}

/// The on-air builder's size limit (flexnet.dll `FUN_10007250`; analysis repo
/// `api-flxapi32-structs.md`, `0x15 l2_tx_frame` "Kernel limit"): a frame is
/// refused if `15 + 7·digis (+1 PID for I/UI) + len > 375`. Both callers here
/// send I or UI frames, so the PID byte counts. `digis` is capped at 8.
pub const MAX_ON_AIR: usize = 375;

fn fits_on_air(digis: u8, len: usize) -> bool {
    15 + 7 * (digis.min(8) as usize) + 1 + len <= MAX_ON_AIR
}

/// Pad a trace record (`bridge::trace_record`: FRAME descriptor + payload) to the
/// fixed 406-byte reply the client reads.
fn monitor_record(rec: Vec<u8>) -> Vec<u8> {
    let mut out = vec![0u8; REC_MONITOR_LEN];
    let n = rec.len().min(REC_MONITOR_LEN);
    out[..n].copy_from_slice(&rec[..n]);
    out
}

/// Build the `l2_get_i` 320-byte record from one received I-frame:
/// `{u16 len@0; u8 PID@2; u8 info[len]@3}`, zero-padded (None -> all zero = no
/// frame). Analysis repo `api-flxapi32-structs.md` §3 "l2_get_i" (resolved,
/// verified both sides: flexnet.dll's RX writer builds `{len; PID; info}`, and
/// Flextalk reads PID at +2 and info from +3). The server copies `len + 4`
/// bytes, the last being slack, so at most 320 - 4 info bytes fit.
pub(crate) fn i_record(frame: Option<(u8, Vec<u8>)>) -> Vec<u8> {
    let mut rec = vec![0u8; REC_GET_I_LEN];
    if let Some((pid, info)) = frame {
        let n = info.len().min(REC_GET_I_LEN - 4);
        rec[0..2].copy_from_slice(&(n as u16).to_le_bytes());
        rec[2] = pid;
        rec[3..3 + n].copy_from_slice(&info[..n]);
    }
    rec
}

/// Split a request at its first NUL: (the string, the bytes after the NUL).
fn split_cstr(b: &[u8]) -> (&[u8], &[u8]) {
    match b.iter().position(|&c| c == 0) {
        Some(i) => (&b[..i], &b[i + 1..]),
        None => (b, &[]),
    }
}

/// Extract a C string (up to the first NUL, else the whole slice) as UTF-8-lossy.
fn cstr(req: &[u8]) -> String {
    String::from_utf8_lossy(cstr_bytes(req)).into_owned()
}

/// The bytes of a C string: up to the first NUL, else the whole slice.
fn cstr_bytes(req: &[u8]) -> &[u8] {
    let end = req.iter().position(|&b| b == 0).unwrap_or(req.len());
    &req[..end]
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::core::MockCore;
    use crate::protocol::FRAME_DESC_LEN;

    #[test]
    fn ax_init_reports_ok_and_marks_core() {
        let mut core = MockCore::default();
        let r = dispatch(cmd::AX_INIT, &[], &mut core);
        assert_eq!(r.status, STATUS_OK);
        assert_eq!(r.data, vec![1]);
        assert!(core.initialized);
    }

    #[test]
    fn connect_flow_init_qso_then_bef() {
        let mut core = MockCore::default();
        // l2_fconnect => l2_init_qso(desc,mode=1) + l2_bef(func=1)
        let mut req = vec![0u8; FRAME_DESC_LEN];
        req.push(1); // mode
        let r = dispatch(cmd::L2_INIT_QSO, &req, &mut core);
        assert_eq!(r.status, STATUS_OK);
        assert_eq!(r.data, 1u16.to_le_bytes(), "first QSO number");
        let r2 = dispatch(cmd::L2_BEF, &[1, 0, 0], &mut core);
        assert_eq!(r2.status, STATUS_OK);
    }

    #[test]
    fn send_frame_reaches_core() {
        let mut core = MockCore::default();
        // Paxon's request: qso 1, record {len 5, PID F0, "HELP\r"}
        let r = dispatch(cmd::L2_SEND_FRAME, b"\x01\x00\x05\x00\xF0HELP\r", &mut core);
        assert_eq!(r.status, STATUS_OK);
        assert_eq!(
            core.sent,
            vec![(1u16, b"\xF0HELP\r".to_vec())],
            "PID + info only"
        );
        // len longer than the request: clamped; too short for a record: fail
        dispatch(cmd::L2_SEND_FRAME, b"\x02\x00\x09\x00\xCCab", &mut core);
        assert_eq!(core.sent[1], (2u16, b"\xCCab".to_vec()));
        assert_eq!(
            dispatch(cmd::L2_SEND_FRAME, b"\x02\x00\x01", &mut core).status,
            STATUS_FAIL
        );
    }

    #[test]
    fn empty_queues_answer_status_0_without_data() {
        let mut core = MockCore::default(); // nothing queued
        for (c, req) in [
            (cmd::L2_GET_I, &[1u8, 0][..]),
            (cmd::L2_GET_MONITOR, &[][..]),
        ] {
            let r = dispatch(c, req, &mut core);
            assert_eq!((r.status, r.data.len()), (STATUS_FAIL, 0), "cmd {c:#x}");
        }
    }

    #[test]
    fn pointer_records_are_fixed_size() {
        let mut core = MockCore::default();
        assert_eq!(
            dispatch(cmd::GET_IDENT, &[0], &mut core).data.len(),
            REC_IDENT_LEN
        );
    }

    #[test]
    fn i_record_encodes_len_and_info() {
        let rec = i_record(Some((0xCF, b"hi".to_vec())));
        assert_eq!(rec.len(), REC_GET_I_LEN);
        assert_eq!(&rec[0..2], &2u16.to_le_bytes(), "len at +0");
        assert_eq!(rec[2], 0xCF, "PID at +2");
        assert_eq!(&rec[3..5], b"hi", "info at +3");
        assert_eq!(rec[5], 0, "nothing after the info");
        assert_eq!(&i_record(None)[0..2], &[0, 0], "no frame → len 0");
    }

    #[test]
    fn monitor_record_pads_to_406_and_empty_is_status_0() {
        let rec = monitor_record(vec![1, 2, 3]);
        assert_eq!(rec.len(), REC_MONITOR_LEN);
        assert_eq!(&rec[..4], &[1, 2, 3, 0]);
        let mut core = MockCore::default();
        let r = dispatch(cmd::L2_GET_MONITOR, &[], &mut core);
        assert_eq!((r.status, r.data.len()), (STATUS_FAIL, 0), "nothing queued");
    }

    #[test]
    fn chk_monitor_reports_availability() {
        let mut core = MockCore::default();
        assert_eq!(dispatch(cmd::L2_CHK_MONITOR, &[], &mut core).data, vec![0]);
    }

    #[test]
    fn unsupported_command_fails() {
        let mut core = MockCore::default();
        let r = dispatch(0x2A /* an unimplemented command */, &[], &mut core);
        assert_eq!(r.status, STATUS_FAIL);
    }

    #[test]
    fn serve_request_ignores_a_request_signal_without_a_command() {
        use crate::mailbox::{MailboxView, MAILBOX_SIZE};
        let mut core = MockCore::default();
        let mut buf = vec![0u8; MAILBOX_SIZE];
        MailboxView::new(&mut buf).set_req_pid(42); // cmd stays 0
        let before = buf.clone();
        assert!(
            !serve_request(&mut buf, &mut core),
            "no reply, no Reply signal"
        );
        assert_eq!(buf, before, "mailbox untouched");
        assert!(!core.initialized);
    }

    #[test]
    fn serve_request_dispatches_echoes_and_clears_cmd() {
        use crate::mailbox::{MailboxView, MAILBOX_SIZE};
        let mut core = MockCore::default();
        let mut buf = vec![0u8; MAILBOX_SIZE];
        {
            let mut mb = MailboxView::new(&mut buf);
            mb.set_req_pid(42);
            mb.set_cmd(cmd::AX_INIT as u32);
        }
        assert!(serve_request(&mut buf, &mut core));
        let mb = MailboxView::new(&mut buf);
        assert_eq!(
            (mb.ack_pid(), mb.cmd_echo(), mb.status(), mb.cmd()),
            (42, 0x36, 1, 0)
        );
        assert!(core.initialized);
    }

    #[test]
    fn simple_opcodes_decode_their_requests() {
        let mut core = MockCore::default();
        // l2_send_char {u16 qso; u8 ch}
        assert_eq!(
            dispatch(cmd::L2_SEND_CHAR, &[3, 0, b'x'], &mut core).status,
            STATUS_OK
        );
        assert_eq!(
            core.sent,
            vec![(3u16, vec![0, b'x'])],
            "pid 0 = link PID, one byte"
        );
        assert_eq!(
            dispatch(cmd::L2_SEND_CHAR, &[3, 0], &mut core).status,
            STATUS_FAIL
        );
        // get_tic u16; appl_watchdog / l2_ack_monitor: no case in either
        // kernel -> status 0, nothing done; get_stat 40 B
        assert_eq!(dispatch(cmd::GET_TIC, &[], &mut core).data.len(), 2);
        for c in [cmd::APPL_WATCHDOG, cmd::L2_ACK_MONITOR] {
            let r = dispatch(c, &[0, 0], &mut core);
            assert_eq!((r.status, r.data.len()), (STATUS_FAIL, 0));
        }
        assert_eq!(
            dispatch(cmd::GET_STAT, &[0, 0], &mut core).data,
            vec![0u8; 40]
        );
        // l1_version: ASCIIZ <= 20
        let v = dispatch(cmd::L1_VERSION, &[0], &mut core).data;
        assert!(v.starts_with(b"FluxNet ") && v.len() <= 20 && v.last() == Some(&0));
        // l2_report_mh: nothing heard -> status 0
        assert_eq!(
            dispatch(cmd::L2_REPORT_MH, &[0], &mut core).status,
            STATUS_FAIL
        );
        // malformed set_pid / resp_dm
        assert_eq!(
            dispatch(cmd::L2_SET_PID, &[1], &mut core).status,
            STATUS_FAIL
        );
        assert_eq!(
            dispatch(cmd::L2_RESP_DM, &[0; 10], &mut core).status,
            STATUS_FAIL
        );
    }

    #[test]
    fn frames_over_the_kernel_size_limit_are_refused() {
        // UI, no digis: 15 + 1 + 359 = 375 fits, 360 does not
        let mut req = vec![0u8; FRAME_DESC_LEN];
        for (len, ok) in [(359usize, 1u8), (360, 0)] {
            req.truncate(FRAME_DESC_LEN);
            req[0x1e..0x20].copy_from_slice(&(len as u16).to_le_bytes());
            req.extend(std::iter::repeat_n(b'x', len));
            let mut core = MockCore::default();
            let r = dispatch(cmd::L2_TX_FRAME, &req, &mut core);
            assert_eq!(r.data, vec![ok], "UI with {len} bytes");
            assert_eq!(core.sent.len(), ok as usize);
        }
        // two digis cost 14 bytes
        req.truncate(FRAME_DESC_LEN);
        req[0x0e] = 2;
        req[0x1e..0x20].copy_from_slice(&346u16.to_le_bytes());
        req.extend(std::iter::repeat_n(b'x', 346));
        assert_eq!(
            dispatch(cmd::L2_TX_FRAME, &req, &mut MockCore::default()).data,
            vec![0]
        );
        // l2_send_frame (I, the QSO's digis: none in the mock): 359 sent, 360 dropped
        let mut core = MockCore::default();
        for len in [359u16, 360] {
            let mut r = vec![1, 0];
            r.extend_from_slice(&len.to_le_bytes());
            r.push(0xF0);
            r.extend(std::iter::repeat_n(b'y', len as usize));
            assert_eq!(
                dispatch(cmd::L2_SEND_FRAME, &r, &mut core).status,
                STATUS_OK
            );
        }
        assert_eq!(core.sent.len(), 1);
        assert_eq!(core.sent[0].1.len(), 1 + 359);
    }

    #[test]
    fn version_nodpl_drvsegs_answer_status_0() {
        let mut core = MockCore::default();
        for c in [cmd::VERSION, cmd::NODPL, cmd::DRVSEGS] {
            let r = dispatch(c, &[0, 0], &mut core);
            assert_eq!((r.status, r.data.len()), (STATUS_FAIL, 0), "cmd {c:#x}");
        }
    }

    #[test]
    fn check_node_reports_no_node_explicitly() {
        // status 0 and no data, as FLEXCTL with node_flag == 0. Status 1 would
        // put every client into node mode.
        let mut core = MockCore::default();
        let r = dispatch(cmd::CHECK_NODE, &[], &mut core);
        assert_eq!((r.status, r.data.len()), (STATUS_FAIL, 0));
    }

    #[test]
    fn malformed_init_qso_fails() {
        let mut core = MockCore::default();
        let r = dispatch(cmd::L2_INIT_QSO, &[0, 0, 0], &mut core); // too short
        assert_eq!(r.status, STATUS_FAIL);
    }
}
