//! [`BridgedCore`] — a [`CoreClient`] backed by a **local state mirror** that the
//! FluxNet core keeps fresh with async pushes. Only *actions* (connect, send,
//! disconnect, monitor on/off) cross to the core; every *read/poll*
//! (`l2_get_i`, `ch_state`, `l2_get_monitor`, …) is answered from the mirror at
//! memory speed, so a client hammering the API (as it could against the original
//! shared-memory kernel) never turns into a storm of pipe round-trips.
//!
//! ## Bridge wire protocol (sidecar ⇄ core)
//!
//! Framed `[u32 len BE][body]` (big-endian length = Erlang `packet: 4`). Two
//! one-way message families — nothing blocks:
//!
//! * **Actions** (sidecar → core), first byte a tag: `INIT`, `CONNECT`
//!   `{qso:u16, path}`, `SEND {qso:u16, data}`, `SEND_UI {path\0, pid, data}`,
//!   `DISCONNECT {qso:u16}`, `MONITOR_SET {on:u8}`. QSO numbers are assigned by
//!   the sidecar, so even `connect` needs no reply.
//! * **Pushes** (core → sidecar), first byte a tag: `RX {qso:u16, data}`,
//!   `LINK_STATE {qso:u16, state:u8}`, `CH_STATE {chan:u8, state:u8}`,
//!   `MONITOR {data}`. The reader thread folds these into the mirror.

use std::collections::{HashMap, VecDeque};
use std::io::{Read, Write};
use std::sync::{Arc, Mutex};

use crate::callsign;
use crate::core::CoreClient;
use crate::protocol::FRAME_DESC_LEN;

/// Action tags (sidecar → core).
pub mod action {
    pub const INIT: u8 = 0x01;
    pub const CONNECT: u8 = 0x10;
    pub const SEND: u8 = 0x11;
    pub const SEND_UI: u8 = 0x12;
    pub const DISCONNECT: u8 = 0x14;
    pub const MONITOR_SET: u8 = 0x17;
}

/// Push tags (core → sidecar).
pub mod push {
    pub const RX: u8 = 0x80;
    pub const LINK_STATE: u8 = 0x81;
    pub const CH_STATE: u8 = 0x82;
    pub const MONITOR: u8 = 0x83;
}

const DEFAULT_PID: u8 = 0xF0;

/// Field offsets in the 96-byte FRAME descriptor (verified in `data-formats.md` /
/// the FLEXCTL RE). `PEER` holds the target/remote callsign (flextalk-verified as
/// the field it reads with `strcall(l2_get_f(qso))`); digis are `DIGIS + i*7`.
pub(crate) mod desc {
    pub const PEER: usize = 0x00; // target/remote callsign (7-byte internal form)
    pub const DIGI_COUNT: usize = 0x0E;
    pub const PAYLOAD_LEN: usize = 0x1E; // u16, set by the app for l2_tx_frame
    pub const DIGIS: usize = 0x28; // up to 8, stride 7
    pub const MAX_DIGIS: usize = 8;
    // (+0x10 port/mode = 0x10 when a node is present; left 0 for a plain station.)
}

/// The sidecar's local mirror of core state. Reads are served from here.
#[derive(Default)]
pub struct State {
    next_qso: u16,
    rx: HashMap<u16, VecDeque<u8>>,
    link_state: HashMap<u16, u8>,
    ch_state: HashMap<u8, u8>,
    monitor: VecDeque<Vec<u8>>,
}

impl State {
    fn alloc_qso(&mut self) -> u16 {
        self.next_qso += 1;
        self.next_qso
    }
    fn reset(&mut self) {
        *self = State::default();
    }
    fn push_rx(&mut self, qso: u16, data: &[u8]) {
        self.rx.entry(qso).or_default().extend(data.iter().copied());
    }
    fn drain_rx(&mut self, qso: u16) -> Option<Vec<u8>> {
        match self.rx.get_mut(&qso) {
            Some(q) if !q.is_empty() => Some(q.drain(..).collect()),
            _ => None,
        }
    }
    fn set_link_state(&mut self, qso: u16, st: u8) {
        self.link_state.insert(qso, st);
    }
    fn set_ch_state(&mut self, chan: u8, st: u8) {
        self.ch_state.insert(chan, st);
    }
    fn ch_state(&self, chan: u8) -> u8 {
        self.ch_state.get(&chan).copied().unwrap_or(0)
    }
    /// FlexNet `l2_stat(func=0)` link status: the link-state byte OR'd with `0x40`
    /// when an I-frame is queued for reading (verified from FLEXCTL.EXE). `0` =
    /// disconnected; the exact connecting/connected codes are a documented gap
    /// (the core pushes `1` for connected for now).
    fn link_stat(&self, qso: u16) -> u16 {
        let base = *self.link_state.get(&qso).unwrap_or(&0) as u16;
        let has_rx = self.rx.get(&qso).is_some_and(|q| !q.is_empty());
        if has_rx {
            base | 0x40
        } else {
            base
        }
    }
    fn push_monitor(&mut self, data: &[u8]) {
        self.monitor.push_back(data.to_vec());
    }
    fn drain_monitor(&mut self) -> Vec<u8> {
        self.monitor.pop_front().unwrap_or_default()
    }
    fn has_monitor(&self) -> bool {
        !self.monitor.is_empty()
    }
}

pub type SharedState = Arc<Mutex<State>>;

/// Where actions are written. Abstracted so the production sink (stdout) and the
/// test sink (a captured `Vec`) share the dispatcher.
pub trait ActionOut: Send + Sync {
    fn emit(&self, body: &[u8]);
}

/// Frames actions `[u32 len BE][body]` to a writer (production: the Port stdout).
pub struct WriterActions<W: Write + Send>(Mutex<W>);

impl<W: Write + Send> WriterActions<W> {
    pub fn new(w: W) -> Self {
        Self(Mutex::new(w))
    }
}

impl<W: Write + Send> ActionOut for WriterActions<W> {
    fn emit(&self, body: &[u8]) {
        let mut w = self.0.lock().unwrap();
        let _ = w.write_all(&(body.len() as u32).to_be_bytes());
        let _ = w.write_all(body);
        let _ = w.flush();
    }
}

/// Read core→sidecar pushes from `r` (production: the Port stdin) and fold each
/// into the mirror. `on_monitor` is called after each `MONITOR` push is folded in
/// (on Windows it signals `Global\FlexNet Trace Data` so flxtrace wakes); pass a
/// no-op elsewhere. Runs on its own thread; returns when the stream closes.
pub fn run_reader<R: Read>(mut r: R, state: SharedState, on_monitor: impl Fn()) {
    let mut len = [0u8; 4];
    while r.read_exact(&mut len).is_ok() {
        let mut body = vec![0u8; u32::from_be_bytes(len) as usize];
        if r.read_exact(&mut body).is_err() {
            break;
        }
        if apply_push(&body, &state) {
            on_monitor();
        }
    }
}

/// Fold one push into the mirror; returns `true` if it was a `MONITOR` push.
fn apply_push(body: &[u8], state: &SharedState) -> bool {
    let Some((&tag, rest)) = body.split_first() else {
        return false;
    };
    let mut st = state.lock().unwrap();
    match tag {
        push::RX if rest.len() >= 2 => st.push_rx(u16_le(rest), &rest[2..]),
        push::LINK_STATE if rest.len() >= 3 => st.set_link_state(u16_le(rest), rest[2]),
        push::CH_STATE if rest.len() >= 2 => st.set_ch_state(rest[0], rest[1]),
        push::MONITOR => {
            st.push_monitor(rest);
            return true;
        }
        _ => {}
    }
    false
}

/// A [`CoreClient`] that reads from the mirror and emits actions to the core.
pub struct BridgedCore {
    actions: Arc<dyn ActionOut>,
    state: SharedState,
}

impl BridgedCore {
    pub fn new(actions: Arc<dyn ActionOut>, state: SharedState) -> Self {
        Self { actions, state }
    }
    fn emit(&self, tag: u8, rest: &[u8]) {
        let mut b = Vec::with_capacity(1 + rest.len());
        b.push(tag);
        b.extend_from_slice(rest);
        self.actions.emit(&b);
    }
    fn lock(&self) -> std::sync::MutexGuard<'_, State> {
        self.state.lock().unwrap()
    }
}

impl CoreClient for BridgedCore {
    fn ax_init(&mut self) -> u8 {
        self.lock().reset();
        self.emit(action::INIT, &[]);
        1
    }

    fn ax_exit(&mut self) {}

    fn build_frame(&mut self, path: &str) -> [u8; FRAME_DESC_LEN] {
        build_descriptor(path)
    }

    fn init_qso(&mut self, desc: &[u8], _mode: u8) -> u16 {
        let path = decode_path(desc);
        let qso = self.lock().alloc_qso();
        let mut rest = qso.to_le_bytes().to_vec();
        rest.extend_from_slice(path.as_bytes());
        self.emit(action::CONNECT, &rest);
        qso
    }

    fn bef(&mut self, _func: u8, _val: u16) {}

    fn ialloc(&mut self, _qso: u16, _len: u16) -> bool {
        true
    }

    fn send_frame(&mut self, qso: u16, frame: &[u8]) {
        let mut r = qso.to_le_bytes().to_vec();
        r.extend_from_slice(frame);
        self.emit(action::SEND, &r);
    }

    fn tx_frame(&mut self, desc: &[u8], payload: &[u8]) -> bool {
        // The payload length lives at desc[+0x1e] and is applied dispatcher-side;
        // here we address the frame from the descriptor's path. UI PID extraction
        // from the descriptor is a small residual (defaults to no-L3).
        let path = decode_path(desc);
        let mut r = path.as_bytes().to_vec();
        r.push(0);
        r.push(DEFAULT_PID);
        r.extend_from_slice(payload);
        self.emit(action::SEND_UI, &r);
        true
    }

    fn puts(&mut self, qso: u16, s: &[u8]) {
        self.send_frame(qso, s);
    }

    fn get_i(&mut self, qso: u16) -> Option<Vec<u8>> {
        self.lock().drain_rx(qso)
    }

    fn get_f(&mut self, _qso: u16) -> [u8; FRAME_DESC_LEN] {
        [0u8; FRAME_DESC_LEN]
    }

    fn get_qnum(&mut self, _desc: &[u8]) -> u16 {
        0
    }

    fn check_path(&mut self, _spec: &str) -> u16 {
        1
    }

    fn get_sabm(&mut self, _call: &str) -> u16 {
        0
    }

    fn stat(&mut self, func: u8, val: u16) -> u16 {
        // func 0 = link status for QSO `val` (verified: QSO[6] | 0x40-if-data).
        if func == 0 {
            self.lock().link_stat(val)
        } else {
            0
        }
    }

    fn ch_state(&mut self, chan: u8) -> u8 {
        self.lock().ch_state(chan)
    }

    fn ch_active(&mut self, chan: u8) -> u8 {
        (self.lock().ch_state(chan) != 0) as u8
    }

    fn get_ident(&mut self, _chan: u8) -> [u8; 20] {
        [0u8; 20]
    }

    fn set_monitor(&mut self, _cfg: &[u8]) -> bool {
        self.emit(action::MONITOR_SET, &[1]);
        true
    }

    fn chk_monitor(&mut self) -> bool {
        self.lock().has_monitor()
    }

    fn get_monitor(&mut self) -> Vec<u8> {
        self.lock().drain_monitor()
    }

    fn clr_monitor(&mut self) {
        self.emit(action::MONITOR_SET, &[0]);
    }
}

// --- helpers -----------------------------------------------------------------
fn u16_le(v: &[u8]) -> u16 {
    u16::from_le_bytes([v[0], v[1]])
}

/// Build a real FlexNet FRAME descriptor from a `"TARGET DIGI1 DIGI2"` path:
/// the target callsign (internal 7-byte form) at `PEER`, up to 8 digis at
/// `DIGIS` (stride 7), the digi count at `DIGI_COUNT`. Port/mode left 0 (plain
/// station). The remaining fields are set by the app / kernel as needed.
fn build_descriptor(path: &str) -> [u8; FRAME_DESC_LEN] {
    let mut d = [0u8; FRAME_DESC_LEN];
    let mut parts = path.split_whitespace();

    if let Some(target) = parts.next() {
        d[desc::PEER..desc::PEER + callsign::CALL_LEN].copy_from_slice(&callsign::encode(target));
    }

    let mut count = 0u8;
    for digi in parts.take(desc::MAX_DIGIS) {
        let off = desc::DIGIS + count as usize * callsign::CALL_LEN;
        d[off..off + callsign::CALL_LEN].copy_from_slice(&callsign::encode(digi));
        count += 1;
    }
    d[desc::DIGI_COUNT] = count;
    d
}

/// Recover the `"TARGET DIGI1 …"` path string from a FRAME descriptor.
fn decode_path(d: &[u8]) -> String {
    let mut parts = Vec::new();
    if d.len() >= desc::PEER + callsign::CALL_LEN {
        parts.push(callsign::decode(
            &d[desc::PEER..desc::PEER + callsign::CALL_LEN],
        ));
    }
    let count = (d.get(desc::DIGI_COUNT).copied().unwrap_or(0) as usize).min(desc::MAX_DIGIS);
    for i in 0..count {
        let off = desc::DIGIS + i * callsign::CALL_LEN;
        if d.len() >= off + callsign::CALL_LEN {
            parts.push(callsign::decode(&d[off..off + callsign::CALL_LEN]));
        }
    }
    parts.join(" ")
}

/// Frame a push `[u32 len BE][body]` — used to build test streams and by the
/// core side's reference encoder.
pub fn frame(body: &[u8]) -> Vec<u8> {
    let mut v = (body.len() as u32).to_be_bytes().to_vec();
    v.extend_from_slice(body);
    v
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;
    use std::sync::Mutex as StdMutex;

    #[derive(Default, Clone)]
    struct VecActions(Arc<StdMutex<Vec<Vec<u8>>>>);
    impl ActionOut for VecActions {
        fn emit(&self, body: &[u8]) {
            self.0.lock().unwrap().push(body.to_vec());
        }
    }

    fn setup() -> (BridgedCore, VecActions, SharedState) {
        let actions = VecActions::default();
        let state: SharedState = Arc::new(Mutex::new(State::default()));
        let core = BridgedCore::new(Arc::new(actions.clone()), state.clone());
        (core, actions, state)
    }

    #[test]
    fn init_qso_assigns_qso_locally_and_emits_connect() {
        let (mut core, actions, _) = setup();
        let desc = build_descriptor("DB0ABC");
        assert_eq!(core.init_qso(&desc, 1), 1);
        assert_eq!(core.init_qso(&desc, 1), 2, "sidecar assigns QSO numbers");
        let sent = actions.0.lock().unwrap();
        assert_eq!(
            sent[0],
            [&[action::CONNECT, 1, 0], b"DB0ABC".as_ref()].concat()
        );
    }

    #[test]
    fn descriptor_round_trips_target_ssid_and_digis() {
        let d = build_descriptor("DB0PR-5 DIGI1 DIGI2");
        assert_eq!(
            &d[0x00..0x07],
            &callsign::encode("DB0PR-5"),
            "target at +0x00"
        );
        assert_eq!(d[0x0e], 2, "digi count at +0x0e");
        assert_eq!(
            &d[0x28..0x2f],
            &callsign::encode("DIGI1"),
            "first digi at +0x28"
        );
        assert_eq!(decode_path(&d), "DB0PR-5 DIGI1 DIGI2");
    }

    #[test]
    fn reads_are_served_from_the_mirror_without_actions() {
        let (mut core, actions, state) = setup();
        // core pushes: RX for qso 5, and channel 0 state = 3
        apply_push(&[push::RX, 5, 0, b'h', b'i'], &state);
        apply_push(&[push::CH_STATE, 0, 3], &state);
        assert_eq!(core.get_i(5), Some(b"hi".to_vec()));
        assert_eq!(core.get_i(5), None, "drained");
        assert_eq!(core.ch_state(0), 3);
        assert_eq!(core.ch_active(0), 1);
        // none of those reads emitted an action across the pipe
        assert!(actions.0.lock().unwrap().is_empty());
    }

    #[test]
    fn reader_folds_framed_pushes_into_state() {
        let (mut core, _actions, state) = setup();
        let mut stream = frame(&[push::RX, 7, 0, b'a']);
        stream.extend(frame(&[push::RX, 7, 0, b'b']));
        stream.extend(frame(&[push::LINK_STATE, 7, 0, 1]));
        run_reader(Cursor::new(stream), state, || {});
        assert_eq!(core.get_i(7), Some(b"ab".to_vec()));
    }

    #[test]
    fn monitor_push_notifies_and_buffers() {
        use std::cell::Cell;
        use std::rc::Rc;
        let (mut core, _actions, state) = setup();
        let count = Rc::new(Cell::new(0));
        let stream = frame(&[push::MONITOR, b'f', b'r']);

        let c = count.clone();
        run_reader(Cursor::new(stream), state.clone(), move || {
            c.set(c.get() + 1)
        });

        assert_eq!(
            count.get(),
            1,
            "the notifier fired once for the monitor frame"
        );
        assert!(core.chk_monitor());
        assert_eq!(core.get_monitor(), b"fr".to_vec());
        assert!(!core.chk_monitor(), "drained");
    }

    #[test]
    fn send_frame_emits_action_with_qso() {
        let (mut core, actions, _) = setup();
        core.send_frame(9, b"data");
        let sent = actions.0.lock().unwrap();
        assert_eq!(sent[0], [&[action::SEND, 9, 0], b"data".as_ref()].concat());
    }
}
