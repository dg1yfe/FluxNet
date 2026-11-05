//! The command dispatcher: decode a mailbox request per its verified struct,
//! call the [`CoreClient`], and encode the reply. Pure and cross-platform, so it
//! is unit-tested on any host without Windows or a live core.
//!
//! Request/reply struct shapes are from the analysis repo's
//! `api-flxapi32-structs.md` and `api-conformance.md`, and from the 2002
//! kernel's `api_server_thread`. How a reply's `status` is set is described
//! at [`Reply`].

use crate::core::CoreClient;
use crate::protocol::{cmd, param, u16_at, FRAME_DESC_LEN, STATUS_FAIL, STATUS_OK};

/// An ASCIIZ prefix: the bytes up to and including the first NUL (all of
/// `rec` if it has none). What the original copies for string results.
fn asciiz(rec: &[u8]) -> Vec<u8> {
    let n = rec
        .iter()
        .position(|&b| b == 0)
        .map_or(rec.len(), |i| i + 1);
    rec[..n].to_vec()
}

/// Fixed sizes of the pointer-return records (outer size verified; inner layout
/// is a documented gap). `REC_IDENT_LEN` is what the client reads; the server
/// writes only the ASCIIZ part (`asciiz`).
pub const REC_GET_I_LEN: usize = 320;
pub const REC_IDENT_LEN: usize = 20;
pub const REC_MONITOR_LEN: usize = 406;
/// What the client reads for `l2_report_mh` (Flxapi32.dll `l2_report_mh`
/// @ `0x10003400`: `outlen 0x14`).
pub const REC_REPORT_MH_LEN: usize = 0x14;
/// What the client reads for `get_mc` (export table: `void*(void)` -> 40 B).
pub const REC_GET_MC_LEN: usize = 40;

/// A dispatched reply: the mailbox `status` dword plus the reply data-area bytes.
///
/// How the original kernel answers (2002 `api_server_thread`, 2000 FLEXCTL; the
/// analysis repo's `api-conformance.md` §5.5): every request gets the echo
/// fields and `cmd` cleared, but `status` is written only by the handlers that
/// return something.
/// * Scalar results: `status` = the value itself, and the same dword is the
///   reply's first 4 bytes ([`Reply::value`]); so a 0 result is status 0.
/// * Pointer results (records): status = the pointer, 0 = none
///   ([`Reply::ok`] / [`Reply::fail`]).
/// * Void handlers, and opcodes with **no case** at all, never touch `status`
///   or the reply area: the client sees the previous command's status and
///   reply bytes ([`Reply::keep`]). The shim does exactly that, rather than
///   inventing a status, so a client gets what it got from the original.
pub struct Reply {
    pub status: u32,
    pub data: Vec<u8>,
    /// Leave `status` (and the reply area) as the previous command left them.
    pub keep_status: bool,
}

impl Reply {
    /// A record: status 1 (the original's non-null pointer) and the bytes.
    fn ok(data: Vec<u8>) -> Self {
        Self {
            status: STATUS_OK,
            data,
            keep_status: false,
        }
    }
    /// No record / malformed request: status 0, and (as the kernel's cases do
    /// with `ram[0x9c] = ram[5]`) the zero status dword as the reply's first 4
    /// bytes (measured: `l2_get_f` of a missing QSO, vector `l2_get_f.none`).
    fn fail() -> Self {
        Self::value(STATUS_FAIL)
    }
    /// Status 0 with the reply area untouched: the cases that only copy when
    /// they have a pointer (2002 0x2e nodpl, 0x2f l2_report_mh).
    fn null() -> Self {
        Self {
            status: STATUS_FAIL,
            data: Vec::new(),
            keep_status: false,
        }
    }
    /// A scalar result as the kernel returns it: `status` = `v` and the reply's
    /// first dword = `v` (the client reads its 1, 2 or 4 bytes of it).
    fn value(v: u32) -> Self {
        Self {
            status: v,
            data: v.to_le_bytes().to_vec(),
            keep_status: false,
        }
    }
    /// A void handler or an opcode without a case: status and reply untouched.
    fn keep() -> Self {
        Self {
            status: 0,
            data: Vec::new(),
            keep_status: true,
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
    if reply.keep_status {
        mb.complete_keep_status();
    } else {
        mb.complete(reply.status);
    }
    true
}

/// Decode one command from its request bytes, drive the core, and produce the reply.
pub fn dispatch(command: u8, req: &[u8], core: &mut dyn CoreClient) -> Reply {
    match command {
        cmd::AX_INIT => Reply::value(core.ax_init() as u32),
        cmd::AX_EXIT => {
            core.ax_exit();
            Reply::keep()
        }
        // l2_version: () -> NUL-terminated kernel version string.
        // Status: the original puts its own kernel-space string pointer there
        // (measured 0x0040c040). FluxNet answers 1 (STATUS_OK) on purpose, and that
        // is fully compatible: on NT the client never dereferences the status. Its
        // mailbox helper (Flxapi32 2000 0x100027f0) copies the reply and returns 1
        // only when status != 0, and l2_version (0x10002a44) then returns a
        // pointer to that per-process copy (cmp eax,1 / adc / and esi), else NULL.
        // Disassembled 2026-11-05; the same holds for every pointer-result command
        // (get_ident 0x10003774). A real pointer value would be meaningless in
        // another process anyway. (Win9x clients read the status dword as a VxD
        // pointer, but FluxNet serves NT only.)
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
            Reply::value(core.init_qso(&req[..FRAME_DESC_LEN], req[FRAME_DESC_LEN]) as u32)
        }

        // l2_bef: {u8 func; u16 val}
        cmd::L2_BEF => {
            let func = req.first().copied().unwrap_or(0);
            core.bef(func, u16_at(req, 1).unwrap_or(0));
            Reply::keep()
        }

        // l2_ialloc: {u16 qso; u16 len} -> u8 ok
        cmd::L2_IALLOC => {
            let (qso, len) = (u16_at(req, 0).unwrap_or(0), u16_at(req, 2).unwrap_or(0));
            Reply::value(core.ialloc(qso, len) as u32)
        }

        // l2_send_frame: {u16 qso; rec: {u16 len; u8 PID; info[len]}} — the same
        // record as l2_get_i (Chekov, Paxon lab 2026-11-05: l2_ialloc(1,5) then
        // l2_send_frame(1, 05 00 F0 "HELP\r")). Forwarding the record raw sent
        // "05 00 F0 HELP" to the peer. A len beyond the request is clamped.
        cmd::L2_SEND_FRAME => {
            let qso = u16_at(req, 0).unwrap_or(0);
            let (Some(len), Some(&pid)) = (u16_at(req, 2), req.get(4)) else {
                return Reply::keep();
            };
            let info = req.get(5..).unwrap_or(&[]);
            let info = &info[..(len as usize).min(info.len())];
            // into the allocated buffer, dropped without one (bridge send_frame);
            // buffers are <= 300 bytes, so the 375-byte on-air limit holds
            core.send_frame(qso, pid, info);
            Reply::keep()
        }

        // l2_tx_frame: {FRAME desc[96]; u8 payload[] @0x60} -> u8 ok; the payload
        // length is the descriptor's +0x1e. Built per +0x13 type, +0x11/+0x14
        // C-bits, +0x15 P/F, +0x16/+0x17 N(R)/N(S) (bridge::on_air_frame).
        cmd::L2_TX_FRAME => {
            if req.len() < FRAME_DESC_LEN {
                return Reply::fail();
            }
            let len = u16_at(req, crate::bridge::desc::PAYLOAD_LEN).unwrap_or(0) as usize;
            let end = (FRAME_DESC_LEN + len).min(req.len());
            let payload = &req[FRAME_DESC_LEN..end];
            // the size limit is the builder's (bridge::on_air_frame)
            let ok = core.tx_frame(&req[..FRAME_DESC_LEN], payload);
            Reply::value(ok as u32)
        }

        // l2_puts: {u16 qso; char str[]}
        cmd::L2_PUTS => {
            let qso = u16_at(req, 0).unwrap_or(0);
            core.puts(qso, cstr_bytes(req.get(2..).unwrap_or(&[])));
            Reply::keep()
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

        // l2_get_f: {u16 qso} -> 96-byte FRAME descriptor; status = the QSO's
        // descriptor pointer, 0 for a QSO that does not exist (FUN_100056c0).
        cmd::L2_GET_F => match core.get_f(u16_at(req, 0).unwrap_or(0)) {
            Some(d) => Reply::ok(d.to_vec()),
            None => Reply::fail(),
        },

        // l2_get_qnum: {u8 desc[96]} -> u16 qso
        cmd::L2_GET_QNUM => {
            if req.len() < FRAME_DESC_LEN {
                return Reply::fail();
            }
            Reply::value(core.get_qnum(&req[..FRAME_DESC_LEN]) as u32)
        }

        // l2_get_sabm: char callsign -> u16 qso. The original's case 5 sets
        // status = the qso, so "none" is status 0 (the client then returns 0).
        cmd::L2_GET_SABM => Reply::value(core.get_sabm(cstr_bytes(req)) as u32),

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
            Reply::value(core.stat(func, u16_at(req, 1).unwrap_or(0)) as u32)
        }

        // ch_state / ch_active: {u8 chan} -> u8
        cmd::CH_STATE => Reply::value(core.ch_state(req.first().copied().unwrap_or(0)) as u32),
        cmd::CH_ACTIVE => Reply::value(core.ch_active(req.first().copied().unwrap_or(0)) as u32),

        // get_ident: {u8 chan} -> the ident as ASCIIZ, strlen + 1 bytes, like the
        // original (measured, oracle stage 1: "AXIP UDP\0" = 9 bytes, an unknown
        // channel "\0" = 1). The client copies 20 bytes whatever the server wrote
        // (Flxapi32 2000 get_ident 0x10003774, outlen 0x14); the rest of the reply
        // area keeps old contents, as with the original. Status 1, see L2_VERSION.
        cmd::GET_IDENT => Reply::ok(asciiz(&core.get_ident(req.first().copied().unwrap_or(0)))),

        // Channel parameters for the NT parameter window. Widths from the
        // client prototypes (api-flxapi32.md export table): get_chmode and
        // get_chbaud are u16, get_txdelay u8; the 2002 kernel's case 0x23 returns
        // the u16 mode word DAT_1000c680[chan].
        cmd::GET_CHMODE => {
            let chan = req.first().copied().unwrap_or(0);
            Reply::value(core.param_get(chan, param::CHMODE) as u32)
        }
        cmd::GET_TXDELAY => {
            let chan = req.first().copied().unwrap_or(0);
            Reply::value(core.param_get(chan, param::TXDELAY) as u8 as u32)
        }
        cmd::GET_CHBAUD => {
            let chan = req.first().copied().unwrap_or(0);
            Reply::value(core.param_get(chan, param::CHBAUD) as u32)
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
                Reply::value(1)
            }
            _ => Reply::value(0),
        },
        cmd::SET_TXDELAY => {
            let chan = req.first().copied().unwrap_or(0);
            core.param_set(
                chan,
                param::TXDELAY,
                req.get(1).copied().unwrap_or(0) as u16,
            );
            Reply::keep()
        }
        cmd::CALIBRATE => Reply::keep(),

        // l2_set_monitor: u8 cfg[13] (the caller's filter) -> u8 ok (1 = the
        // caller has a monitor slot)
        cmd::L2_SET_MONITOR => Reply::value(core.set_monitor(req) as u32),
        // l2_chk_monitor: () -> u8, 1 = the caller still has a monitor slot (not
        // "data waiting")
        cmd::L2_CHK_MONITOR => Reply::value(core.chk_monitor() as u32),
        // l2_get_monitor: () -> the caller's oldest trace record (FRAME header +
        // payload, bridge::trace_record) padded to the 406 bytes the client
        // reads, dequeued; status 0 with no data when nothing is queued.
        cmd::L2_GET_MONITOR => match core.get_monitor() {
            rec if rec.is_empty() => Reply::fail(),
            rec => Reply::ok(monitor_record(rec)),
        },
        cmd::L2_CLR_MONITOR => {
            core.clr_monitor();
            Reply::keep()
        }

        // l2_send_char: {u16 qso; u8 ch} -> one byte on the link (link PID)
        cmd::L2_SEND_CHAR => match (u16_at(req, 0), req.get(2)) {
            (Some(qso), Some(&ch)) => {
                core.send_char(qso, ch);
                Reply::keep()
            }
            _ => Reply::keep(),
        },

        // l2_set_pid: {u16 qso; u8 pid}
        cmd::L2_SET_PID => match (u16_at(req, 0), req.get(2)) {
            (Some(qso), Some(&pid)) => {
                core.set_pid(qso, pid);
                Reply::keep()
            }
            _ => Reply::keep(),
        },

        // l2_resp_dm: FRAME desc[96] (in a 512-byte buffer) -> DM to it
        cmd::L2_RESP_DM => {
            if req.len() >= FRAME_DESC_LEN {
                core.resp_dm(&req[..FRAME_DESC_LEN]);
            }
            Reply::keep()
        }

        // get_tic: () -> u16
        cmd::GET_TIC => Reply::value(core.get_tic() as u32),

        // appl_watchdog ({u16}) and l2_ack_monitor (()): neither kernel has a
        // case for them (flexnet.dll 2002 api_server_thread jumps from case 0x0d
        // to 0x0f and from 0x12 to 0x14; FLEXCTL 2000's table sends 0x13 to the
        // default). So: no side effects, status untouched (see Reply). The
        // client ignores the status of these void calls; l2_get_monitor (0x12)
        // already dequeues, and l2_ack_monitor clears the client's own cache.
        cmd::APPL_WATCHDOG | cmd::L2_ACK_MONITOR => Reply::keep(),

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

        // chused: {u8 chan} -> u8. 2002 semantics (the 2000 kernel has no case):
        // flexnet.dll FUN_100012d0 returns 1 iff chan < 16 and a driver is bound
        // to it (its entry in the table at 0x1000a7c0 is not the "no driver"
        // stub 0x10001200), or chan == 15 (the built-in loop channel, always 1).
        // FluxNet's core answers "has an ident", i.e. a configured port; it has
        // no loop channel 15, so chused(15) is 0 here (disassembled 2026-11-05).
        cmd::CHUSED => Reply::value(core.chused(req.first().copied().unwrap_or(0)) as u32),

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
            None => Reply::null(),
        },

        // check_node: status 0, no data = "no node module" (FLEXCTL: status =
        // node_flag). Explicit on purpose: status 1 would put every client into
        // node mode, where l2_fconnect refuses unless desc[0x10] == 0x10.
        cmd::CHECK_NODE => Reply::value(0),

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
                Reply::keep()
            }
            None => Reply::keep(),
        },

        // l2_set_link (0x35): {u16 a; u16 b} -> none. Cross-connect two QSOs
        // (2002 FUN_10005020: QSO a +0x13 = b, QSO b +0x13 = a, each if valid).
        cmd::L2_SET_LINK => match (u16_at(req, 0), u16_at(req, 2)) {
            (Some(a), Some(b)) => {
                core.set_link(a, b);
                Reply::keep()
            }
            _ => Reply::keep(),
        },

        // l1_init (0x29): () -> u8. The 2002 kernel re-initialises every channel
        // driver (FUN_10008350) and returns the OR of their ch_active bytes.
        // FluxNet's channels are run by the station, so this only reports the
        // OR of ch_active over channels 0..16 (the re-init is not done).
        cmd::L1_INIT => Reply::value((0..=16u8).fold(0, |a, c| a | core.ch_active(c)) as u32),

        // Status 0 on purpose:
        // * 0x02 version: both kernels answer status 0 on the NT path (NT
        //   clients must not use it; api-flxapi32-structs.md server §1).
        // * 0x2e nodpl: the node module's frame queue; FluxNet reports node mode
        //   off (check_node = 0), so there is never a node frame.
        cmd::VERSION => Reply::fail(),
        cmd::NODPL => Reply::null(),

        // The channel-driver queries of the 2002 FLEXCTL. In the kernel each
        // channel 0..14 is a loaded driver DLL (`flexnet_driver`), 15 the local
        // LOOP/SHELL plane, 16 APPL; FluxNet's ports are no FlexNet drivers.
        // * l1_zch (0x2a): DAT_1000a9b8[chan], which the driver loader sets to 1
        //   for the extra channels of a multi-channel driver (FUN_10001600). Each
        //   FluxNet port stands alone: 0.
        cmd::L1_ZCH => Reply::value(0),
        // * dok (0x3e): DAT_1000a7a8[chan] = "the driver's init (cmd 6) succeeded"
        //   (FUN_10001600). For FluxNet: the port is served (= chused).
        cmd::DOK => Reply::value(core.chused(req.first().copied().unwrap_or(0)) as u32),
        // * chhcfg (0x3d, FUN_10001300): 2 for channel 15; else the driver's
        //   probe (cmd 1) if the channel has a driver with a config-info string,
        //   else 0. FluxNet ports have no driver config: 0.
        cmd::CHHCFG => Reply::value(if req.first() == Some(&15) { 2 } else { 0 }),
        // * cdrv (0x3a, FUN_100013a0): open the driver's config dialog / reload
        //   its params. Returns 0 when chhcfg is 0, as it is here.
        cmd::CDRV => Reply::value(0),
        // * cfg_info (0x3b, FUN_10001230): the driver's config-info string
        //   (driver cmd 5); for channel 15 the "mc" call (get_mc) as text if one
        //   is set. The case writes reply[0] = 0 first and never writes status.
        //   FluxNet ports have no driver string: an empty one.
        cmd::CFG_INFO => {
            let mc = core.mc_call();
            let mut text = Vec::new();
            if req.first() == Some(&15) && mc[0] != 0 {
                text = crate::callsign::decode(&mc).into_bytes();
            }
            text.push(0);
            Reply {
                data: text,
                ..Reply::keep()
            }
        }

        // l1_scale (0x2c): the driver's timing scale (driver cmd 0x0d, halved in
        // mode bit 0x80; FUN_10008410). Its unit is not known: status 0.
        cmd::L1_SCALE => Reply::fail(),

        // Everything else is an opcode with no case in the 2002 kernel (04 l2_check_path,
        // 06, 0e, 13, 28 drvsegs, 2d, 30-34, 3f, > 0x40) or a case that writes no
        // status (37 l1_sp, 40 set_nc: node mode is off, nothing to store): the
        // original leaves status and the reply area as the previous command left
        // them, and so does the shim (see Reply).
        _ => Reply::keep(),
    }
}

/// Pad a trace record (`bridge::trace_record`: FRAME descriptor + payload) to the
/// fixed 406-byte reply the client reads.
fn monitor_record(rec: Vec<u8>) -> Vec<u8> {
    let mut out = vec![0u8; REC_MONITOR_LEN];
    let n = rec.len().min(REC_MONITOR_LEN);
    out[..n].copy_from_slice(&rec[..n]);
    out
}

/// Build the `l2_get_i` record from one received I-frame:
/// `{u16 len@0; u8 PID@2; u8 info[len]@3}` plus one slack byte (0): the
/// server copies exactly `len + 4` bytes (measured: 39 bytes for 35 info bytes,
/// the last one 0; analysis vector `measured.l2_get_i_prompt`) and leaves the
/// rest of the reply area alone. The client reads up to 320 bytes, so at most
/// 320 - 4 info bytes fit. None -> a 4-byte all-zero record.
pub(crate) fn i_record(frame: Option<(u8, Vec<u8>)>) -> Vec<u8> {
    let (pid, info) = frame.unwrap_or((0, Vec::new()));
    let n = info.len().min(REC_GET_I_LEN - 4);
    let mut rec = Vec::with_capacity(n + 4);
    rec.extend_from_slice(&(n as u16).to_le_bytes());
    rec.push(pid);
    rec.extend_from_slice(&info[..n]);
    rec.push(0);
    rec
}

/// Split a request at its first NUL: (the string, the bytes after the NUL).
fn split_cstr(b: &[u8]) -> (&[u8], &[u8]) {
    match b.iter().position(|&c| c == 0) {
        Some(i) => (&b[..i], &b[i + 1..]),
        None => (b, &[]),
    }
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
        assert_eq!(
            (r.status, r.data),
            (1, vec![1, 0, 0, 0]),
            "status = the result"
        );
        assert!(core.initialized);
    }

    #[test]
    fn connect_flow_init_qso_then_bef() {
        let mut core = MockCore::default();
        // l2_fconnect => l2_init_qso(desc,mode=1) + l2_bef(func=1)
        let mut req = vec![0u8; FRAME_DESC_LEN];
        req.push(1); // mode
        let r = dispatch(cmd::L2_INIT_QSO, &req, &mut core);
        assert_eq!(
            (r.status, &r.data[..2]),
            (1, &[1u8, 0][..]),
            "first QSO number"
        );
        let r2 = dispatch(cmd::L2_BEF, &[1, 0, 0], &mut core);
        assert!(r2.keep_status, "void: no status written");
    }

    #[test]
    fn send_frame_reaches_core() {
        let mut core = MockCore::default();
        // Paxon's request: qso 1, record {len 5, PID F0, "HELP\r"}
        let r = dispatch(cmd::L2_SEND_FRAME, b"\x01\x00\x05\x00\xF0HELP\r", &mut core);
        assert!(r.keep_status);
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
    fn empty_queues_answer_status_0_and_a_zero_dword() {
        let mut core = MockCore::default(); // nothing queued
        for (c, req) in [
            (cmd::L2_GET_I, &[1u8, 0][..]),
            (cmd::L2_GET_MONITOR, &[][..]),
        ] {
            let r = dispatch(c, req, &mut core);
            assert_eq!((r.status, r.data), (STATUS_FAIL, vec![0; 4]), "cmd {c:#x}");
        }
    }

    #[test]
    fn get_ident_writes_strlen_plus_one() {
        let mut core = MockCore::default();
        // MockCore has no idents: the empty string, 1 byte (measured get_ident(1)).
        let r = dispatch(cmd::GET_IDENT, &[0], &mut core);
        assert_eq!((r.status, r.data), (STATUS_OK, vec![0]));
        assert_eq!(asciiz(b"AXIP UDP\0\0\0\0"), b"AXIP UDP\0");
        // No NUL in the record: all of it (the cores always leave one).
        assert_eq!(asciiz(&[b'A'; REC_IDENT_LEN]).len(), REC_IDENT_LEN);
    }

    #[test]
    fn i_record_encodes_len_and_info() {
        let rec = i_record(Some((0xCF, b"hi".to_vec())));
        assert_eq!(
            rec, b"\x02\x00\xCFhi\x00",
            "len, PID, info + slack: len + 4 bytes"
        );
        assert_eq!(i_record(None), vec![0; 4], "no frame → len 0");
    }

    #[test]
    fn monitor_record_pads_to_406_and_empty_is_status_0() {
        let rec = monitor_record(vec![1, 2, 3]);
        assert_eq!(rec.len(), REC_MONITOR_LEN);
        assert_eq!(&rec[..4], &[1, 2, 3, 0]);
        let mut core = MockCore::default();
        let r = dispatch(cmd::L2_GET_MONITOR, &[], &mut core);
        assert_eq!(
            (r.status, r.data),
            (STATUS_FAIL, vec![0; 4]),
            "nothing queued"
        );
    }

    #[test]
    fn chk_monitor_reports_availability() {
        let mut core = MockCore::default();
        assert_eq!(dispatch(cmd::L2_CHK_MONITOR, &[], &mut core).status, 0);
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
        // l2_send_char {u16 qso; u8 ch}: void, status untouched
        assert!(dispatch(cmd::L2_SEND_CHAR, &[3, 0, b'x'], &mut core).keep_status);
        assert_eq!(
            core.sent,
            vec![(3u16, vec![0, b'x'])],
            "pid 0 = link PID, one byte"
        );
        dispatch(cmd::L2_SEND_CHAR, &[3, 0], &mut core);
        assert_eq!(core.sent.len(), 1, "short request: nothing sent");
        // get_tic: status = the tick (+ the same dword); appl_watchdog /
        // l2_ack_monitor: no case in either kernel -> status untouched
        assert_eq!(dispatch(cmd::GET_TIC, &[], &mut core).data.len(), 4);
        for c in [cmd::APPL_WATCHDOG, cmd::L2_ACK_MONITOR] {
            let r = dispatch(c, &[0, 0], &mut core);
            assert!(r.keep_status && r.data.is_empty(), "cmd {c:#x}");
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
        // malformed set_pid / resp_dm: void, status untouched, nothing done
        assert!(dispatch(cmd::L2_SET_PID, &[1], &mut core).keep_status);
        assert!(dispatch(cmd::L2_RESP_DM, &[0; 10], &mut core).keep_status);
    }

    #[test]
    fn void_and_no_case_opcodes_leave_the_previous_status() {
        use crate::mailbox::{MailboxView, MAILBOX_SIZE};
        let mut core = MockCore::default();
        let mut buf = vec![0u8; MAILBOX_SIZE];
        let mut call = |buf: &mut Vec<u8>, c: u8, req: &[u8]| {
            {
                let mut mb = MailboxView::new(buf);
                mb.set_req_pid(7);
                mb.set_cmd(c as u32);
                buf[24..24 + req.len()].copy_from_slice(req);
            }
            assert!(serve_request(buf, &mut core));
            let mb = MailboxView::new(buf);
            assert_eq!((mb.ack_pid(), mb.cmd_echo(), mb.cmd()), (7, c as u32, 0));
            (mb.status(), buf[624..628].to_vec())
        };
        // a scalar: status = the value, the reply dword too
        assert_eq!(call(&mut buf, cmd::AX_INIT, &[]), (1, vec![1, 0, 0, 0]));
        // void (l2_bef) and no case (l2_check_path 0x04, 0x06, 0x30): the status
        // and reply bytes are the previous command's
        for (c, req) in [
            (cmd::L2_BEF, &[7u8, 1, 0][..]),
            (0x04, b"A\0B\0"),
            (0x06, &[]),
            (0x30, &[]),
        ] {
            assert_eq!(call(&mut buf, c, req), (1, vec![1, 0, 0, 0]), "cmd {c:#x}");
        }
        // a status-0 result, then a void command: still 0
        assert_eq!(call(&mut buf, cmd::CHECK_NODE, &[]).0, 0);
        assert_eq!(call(&mut buf, cmd::L2_PUTS, &[1, 0, b'x', 0]).0, 0);
    }

    #[test]
    fn version_nodpl_answer_status_0_drvsegs_has_no_case() {
        let mut core = MockCore::default();
        // version: status 0 and its dword; nodpl: status 0, reply untouched
        for (c, len) in [(cmd::VERSION, 4), (cmd::NODPL, 0)] {
            let r = dispatch(c, &[0, 0], &mut core);
            assert_eq!(
                (r.status, r.data.len(), r.keep_status),
                (STATUS_FAIL, len, false),
                "cmd {c:#x}"
            );
        }
        assert!(dispatch(cmd::DRVSEGS, &[0], &mut core).keep_status);
    }

    #[test]
    fn check_node_reports_no_node_explicitly() {
        // status 0 and no data, as FLEXCTL with node_flag == 0. Status 1 would
        // put every client into node mode.
        let mut core = MockCore::default();
        let r = dispatch(cmd::CHECK_NODE, &[], &mut core);
        assert_eq!((r.status, r.data), (STATUS_FAIL, vec![0; 4]));
    }

    #[test]
    fn malformed_init_qso_fails() {
        let mut core = MockCore::default();
        let r = dispatch(cmd::L2_INIT_QSO, &[0, 0, 0], &mut core); // too short
        assert_eq!(r.status, STATUS_FAIL);
    }
}
