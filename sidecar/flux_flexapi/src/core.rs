//! The bridge from FlexNet API calls to the FluxNet core.
//!
//! [`CoreClient`] is the operations the command dispatcher needs. The real
//! implementation (a client talking to the FluxNet Elixir core over a local
//! socket) is future work; [`MockCore`] provides an in-process stand-in used by
//! the unit tests and by a `--dry-run` of the binary, so the whole gateway
//! (mailbox codec + dispatcher) is exercisable without Windows or a live core.

use crate::protocol::FRAME_DESC_LEN;

/// Operations the FlexNet command dispatcher maps onto. One method per verified
/// gateway command in the connected-mode terminal subset; connect/send *wrappers*
/// (`l2_connect`, `l2_send_ui`, …) are client-side in `Flxapi32.dll` and decompose
/// into these before they ever cross the mailbox, so they are not methods here.
/// FluxNet's version as users see it (`YY-MM-NN[-pre]`), from the umbrella's
/// `VERSION` file, the one place a release sets it.
pub fn version() -> &'static str {
    include_str!("../../../VERSION").trim()
}

pub trait CoreClient {
    fn ax_init(&mut self) -> u8;
    fn ax_exit(&mut self);
    /// Kernel version string clients show as "PC/FlexNet Kernel Version %s".
    /// NUL-terminated; a default (all cores share it) so it needs no per-impl code.
    fn l2_version(&self) -> Vec<u8> {
        format!("FluxNet {}\0", crate::core::version()).into_bytes()
    }
    /// Build a 96-byte FRAME descriptor from a `"<call> <digis…>"` path string.
    /// `build_frame`: own call `s1` and path `s2` (the two request strings).
    fn build_frame(&mut self, own: &[u8], path: &[u8]) -> [u8; FRAME_DESC_LEN];
    /// Open a connected-mode QSO for `desc`; returns the QSO number (0 = fail).
    fn init_qso(&mut self, desc: &[u8], mode: u8) -> u16;
    /// "Begin/execute frame" — the connect trigger (`func` 1 from `l2_fconnect`).
    fn bef(&mut self, func: u8, val: u16);
    fn ialloc(&mut self, qso: u16, len: u16) -> bool;
    /// Send a fully-built frame via a QSO.
    /// `l2_send_frame`: one I-frame on `qso` with this PID (decoded from the
    /// `{u16 len; u8 PID; info}` record).
    fn send_frame(&mut self, qso: u16, pid: u8, info: &[u8]);
    /// Transmit a FRAME descriptor + payload (the `l2_tx_frame` path).
    fn tx_frame(&mut self, desc: &[u8], payload: &[u8]) -> bool;
    fn puts(&mut self, qso: u16, s: &[u8]);
    /// `l2_send_char`: one byte into the QSO's TX buffer.
    fn send_char(&mut self, qso: u16, ch: u8) {
        self.send_frame(qso, 0, &[ch]);
    }
    /// Poll one received I-frame record for a QSO (320-byte record, or None).
    /// The next received I-frame of `qso`: `(PID, info)`.
    fn get_i(&mut self, qso: u16) -> Option<(u8, Vec<u8>)>;
    /// The QSO's FRAME descriptor, None if there is no such QSO.
    fn get_f(&mut self, qso: u16) -> Option<[u8; FRAME_DESC_LEN]>;
    fn get_qnum(&mut self, desc: &[u8]) -> u16;
    fn check_path(&mut self, spec: &str) -> u16;
    /// Poll for an incoming connect (SABM) to `call`; returns QSO number or 0.
    fn get_sabm(&mut self, call: &[u8]) -> u16;
    /// `l2_get_ui` (0x07): listen for UI frames to `call` (the request's ASCII
    /// callsign) and return the next one as its reply record, or None.
    fn get_ui(&mut self, _call: &[u8]) -> Option<Vec<u8>> {
        None
    }
    /// The `req_pid` of the request about to be dispatched (the kernel keys
    /// per-client state, like the monitor slots, by it).
    fn set_caller(&mut self, _pid: u32) {}
    /// `l2_report_mh` (0x2F): the next newly heard station on `port`, as its
    /// 7-byte internal call, or None.
    fn report_mh(&mut self, _port: u8) -> Option<[u8; 7]> {
        None
    }
    /// `get_mc` / `set_mc`: the kernel's 7-byte "mc" call register.
    fn mc_call(&mut self) -> [u8; 7] {
        [0; 7]
    }
    fn set_mc_call(&mut self, _call: [u8; 7]) {}
    /// `l2_set_link(a, b)`: cross-connect QSOs a and b.
    fn set_link(&mut self, _a: u16, _b: u16) {}
    /// Housekeeping before each request (the original kernel's once-a-second
    /// slot timers); a no-op by default.
    fn tick(&mut self) {}
    fn stat(&mut self, func: u8, val: u16) -> u16;
    fn ch_state(&mut self, chan: u8) -> u8;
    /// `l2_set_pid`: the PID for `qso`'s following I-frames.
    fn set_pid(&mut self, _qso: u16, _pid: u8) {}
    /// `l2_resp_dm`: send a DM to the descriptor's address.
    fn resp_dm(&mut self, _desc: &[u8]) {}
    /// `get_tic`: a free-running u16 tick.
    fn get_tic(&mut self) -> u16 {
        0
    }
    /// `chused`: is channel `chan` in use (configured)?
    fn chused(&mut self, _chan: u8) -> u8 {
        0
    }
    /// `l1_version` (0x2b): the channel driver's version text (ASCII, no NUL;
    /// the client reads at most 19 chars): FluxNet's version.
    fn l1_version(&mut self, _chan: u8) -> Vec<u8> {
        crate::core::version().as_bytes().to_vec()
    }
    /// `l1_sp` (0x37): signal the kernel's Device State event.
    fn l1_sp(&mut self) {}
    /// `get_stat`: the channel's 10 u32 counters; `reset` zeroes them first.
    fn get_stat(&mut self, _chan: u8, _reset: bool) -> [u32; 10] {
        [0; 10]
    }
    fn ch_active(&mut self, chan: u8) -> u8;
    fn get_ident(&mut self, chan: u8) -> [u8; 20];
    /// Read a per-channel parameter (`param::CHMODE`/`TXDELAY`/`CHBAUD`).
    fn param_get(&mut self, chan: u8, kind: u8) -> u16;
    /// Set a per-channel parameter.
    fn param_set(&mut self, chan: u8, kind: u8, value: u16);
    fn set_monitor(&mut self, cfg: &[u8]) -> bool;
    /// Is a monitored (trace) frame queued for reading? (`l2_chk_monitor`)
    fn chk_monitor(&mut self) -> bool;
    fn get_monitor(&mut self) -> Vec<u8>;
    fn clr_monitor(&mut self);
}

/// In-process stand-in for the FluxNet core. Tracks just enough state to make the
/// gateway's request/reply flow observable in tests; it does **not** move real
/// AX.25 traffic.
#[derive(Default)]
pub struct MockCore {
    pub initialized: bool,
    next_qso: u16,
    pub sent: Vec<(u16, Vec<u8>)>,
    pub monitor_on: bool,
}

impl CoreClient for MockCore {
    fn ax_init(&mut self) -> u8 {
        self.initialized = true;
        1
    }
    fn ax_exit(&mut self) {
        self.initialized = false;
    }
    fn build_frame(&mut self, _own: &[u8], _path: &[u8]) -> [u8; FRAME_DESC_LEN] {
        [0u8; FRAME_DESC_LEN]
    }
    fn init_qso(&mut self, _desc: &[u8], _mode: u8) -> u16 {
        self.next_qso += 1;
        self.next_qso
    }
    fn bef(&mut self, _func: u8, _val: u16) {}
    fn ialloc(&mut self, _qso: u16, _len: u16) -> bool {
        true
    }
    fn send_frame(&mut self, qso: u16, pid: u8, info: &[u8]) {
        self.sent.push((qso, [&[pid], info].concat()));
    }
    fn tx_frame(&mut self, _desc: &[u8], payload: &[u8]) -> bool {
        self.sent.push((0, payload.to_vec()));
        true
    }
    fn puts(&mut self, qso: u16, s: &[u8]) {
        self.sent.push((qso, s.to_vec()));
    }
    fn get_i(&mut self, _qso: u16) -> Option<(u8, Vec<u8>)> {
        None
    }
    fn get_f(&mut self, _qso: u16) -> Option<[u8; FRAME_DESC_LEN]> {
        Some([0u8; FRAME_DESC_LEN])
    }
    fn get_qnum(&mut self, _desc: &[u8]) -> u16 {
        0
    }
    fn check_path(&mut self, _spec: &str) -> u16 {
        1
    }
    fn get_sabm(&mut self, _call: &[u8]) -> u16 {
        0
    }
    fn stat(&mut self, _func: u8, _val: u16) -> u16 {
        0
    }
    fn ch_state(&mut self, _chan: u8) -> u8 {
        0
    }
    fn ch_active(&mut self, _chan: u8) -> u8 {
        0
    }
    fn get_ident(&mut self, _chan: u8) -> [u8; 20] {
        [0u8; 20]
    }
    fn param_get(&mut self, _chan: u8, _kind: u8) -> u16 {
        0
    }
    fn param_set(&mut self, _chan: u8, _kind: u8, _value: u16) {}
    fn set_monitor(&mut self, _cfg: &[u8]) -> bool {
        self.monitor_on = true;
        true
    }
    fn chk_monitor(&mut self) -> bool {
        false
    }
    fn get_monitor(&mut self) -> Vec<u8> {
        Vec::new()
    }
    fn clr_monitor(&mut self) {
        self.monitor_on = false;
    }
}
